//
//  OutputDevices+Arbitration.swift
//  Quality
//

import Foundation
import CoreAudio
import SimplyCoreAudio
import OSLog
import WidgetKit
import MediaRemoteAdapter

extension OutputDevices {
    // MARK: - Multi-Player Arbitration & Stabilization

    func recordPlayerTrackInfo(_ trackInfo: TrackInfo, bundleIdentifier: String?, recordedAt: Date = Date()) {
        guard let bundleID = bundleIdentifier ?? trackInfo.payload.bundleIdentifier else { return }
        let record = PlayerTrackRecord(
            trackInfo: trackInfo,
            bundleIdentifier: bundleID,
            processID: trackInfo.payload.PID,
            recordedAt: recordedAt
        )
        processQueue.async { [weak self] in
            self?.latestPlayerRecords[bundleID] = record
        }
    }

    func handlePlayerPauseOrStop(_ trackInfo: TrackInfo, eventDate: Date?) {
        let newMediaTrack = MediaTrack(trackInfo: trackInfo)
        if consumesDACTrackEvent(newMediaTrack, player: Self.resolveBundleIdentifier(track: newMediaTrack),
                                 isPlaying: false) { return }
        // A pause/stop revokes every in-flight format write, including work
        // that belongs to a different player but is still queued on the
        // serial process queue.
        self.invalidatePendingFormatWrites(reason: "current player paused or stopped")

        let trackChanged = (self.currentTrack != newMediaTrack)

        let isAppleMusic = (trackInfo.payload.bundleIdentifier ?? self.currentTrack.flatMap { Self.resolveBundleIdentifier(track: $0) }) == PlayerProfile.appleMusic.bundleIdentifier
        if isAppleMusic {
            self.appleMusic.invalidatePlaybackStateCache()
            self.appleMusicSampleRateState = .notPlaying
            self.appleMusicSampleRateWaitStartedAt = nil
            self.appleMusicSampleRateQueryID &+= 1
            self.appleMusicResumeRetryWorkItem?.cancel()
            self.appleMusicResumeRetryWorkItem = nil
            self.appleMusicResumeCheckAttempts = 0
            self.appleMusicRecoveryWorkItem?.cancel()
            self.appleMusicRecoveryWorkItem = nil
            self.appleMusicRecoveryAttempts = 0
            let isConfirmed = self.hasConfirmedTrackFormat(for: newMediaTrack)
            if trackChanged || !isConfirmed {
                self.appleMusicLastKnownCurrentTrackSampleRate = nil
                self.appleMusicFormatEvidence = nil
                self.appleMusicDecoderFormatEvidence = nil
                self.appleMusicFallbackFormat = nil
                self.appleMusicFallbackAttemptedForTrack = false
                self.appleMusicAtmosProbeScheduledGeneration = nil
                self.appleMusicAtmosProbeCompletedGeneration = nil
                self.appleMusicAtmosProbeLastCompletedAt = nil
            }
        } else {
            self.formatProbeBudget.setPaused(true)
        }

        if trackChanged, let bundleID = trackInfo.payload.bundleIdentifier {
            let receivedAt = eventDate ?? Date()
            self.trackStartedAtByPlayer[bundleID] = receivedAt
            self.lastTrackChangeDatesByPlayer[bundleID] = receivedAt.addingTimeInterval(-0.5)
        }

        // Update widget metadata on pause if needed without triggering format switches
        self.previousTrack = self.currentTrack
        self.currentTrack = newMediaTrack
        let incomingSanitizedArtwork = RateSyncWidgetConfiguration.sanitizedArtworkDataBase64(trackInfo.payload.artworkDataBase64)
        let sharedTrack = RateSyncWidgetConfiguration.loadNowPlayingTrack()
        let widgetMetadataChanged = sharedTrack?.title != trackInfo.payload.title
            || sharedTrack?.artist != trackInfo.payload.artist
            || !(sharedTrack?.matchesArtwork(base64: incomingSanitizedArtwork) ?? (incomingSanitizedArtwork == nil))
        if widgetMetadataChanged {
            RateSyncWidgetConfiguration.saveNowPlayingTrack(
                title: trackInfo.payload.title,
                artist: trackInfo.payload.artist,
                artworkDataBase64: trackInfo.payload.artworkDataBase64,
                updatedAt: eventDate ?? Date()
            )
            reloadWidgetTimeline(reason: "now playing metadata updated on pause")
        }
    }

    func playerTrackInfoDidChange(_ trackInfo: TrackInfo, bundleIdentifier: String?, eventDate: Date?) {
        guard let bundleID = bundleIdentifier ?? trackInfo.payload.bundleIdentifier else { return }
        let receivedAt = eventDate ?? Date()
        let record = PlayerTrackRecord(
            trackInfo: trackInfo,
            bundleIdentifier: bundleID,
            processID: trackInfo.payload.PID,
            recordedAt: receivedAt
        )

        processQueue.async { [weak self] in
            guard let self else { return }

            let newMediaTrack = MediaTrack(trackInfo: trackInfo)
            if let op = self.dacSwitch, op.token.player != bundleID, trackInfo.payload.isPlaying == true {
                self.cancelDACSwitch()
            }
            if self.consumesDACTrackEvent(newMediaTrack, player: bundleID,
                                          isPlaying: trackInfo.payload.isPlaying) { return }
            let previousRecord = self.latestPlayerRecords[bundleID]
            let previousRecordTrack = previousRecord.map { MediaTrack(trackInfo: $0.trackInfo) }
            self.latestPlayerRecords[bundleID] = record

            let isSameSong = (previousRecordTrack == newMediaTrack)
                && (self.lastTrackChangeDatesByPlayer[bundleID] != nil)

            if !isSameSong {
                self.confirmedPlayerFormats.removeValue(forKey: bundleID)
                self.confirmedPlayerTrackIdentifiers.removeValue(forKey: bundleID)
                if bundleID == PlayerProfile.appleMusic.bundleIdentifier {
                    self.appleMusicRateBoundTrack = nil
                    self.appleMusicLastKnownCurrentTrackSampleRate = nil
                    self.appleMusicFormatEvidence = nil
                    self.appleMusicDecoderFormatEvidence = nil
                    self.appleMusicFallbackFormat = nil
                    self.appleMusicFallbackAttemptedForTrack = false
                    self.appleMusicMinimumLogDate = nil
                    self.appleMusicAtmosProbeScheduledGeneration = nil
                    self.appleMusicAtmosProbeCompletedGeneration = nil
                    self.appleMusicAtmosProbeLastCompletedAt = nil
                }
                self.trackStartedAtByPlayer[bundleID] = receivedAt
                self.lastTrackChangeDatesByPlayer[bundleID] = receivedAt.addingTimeInterval(-0.5)
            } else if self.trackStartedAtByPlayer[bundleID] == nil && trackInfo.payload.isPlaying != false {
                self.trackStartedAtByPlayer[bundleID] = receivedAt
                self.lastTrackChangeDatesByPlayer[bundleID] = receivedAt.addingTimeInterval(-0.5)
            }

            let controlledDevice = self.controlledOutputDevice
            guard let controlledDeviceID = controlledDevice?.id else { return }

            let processes = self.audioProcessMonitor.currentAudioProcesses()
            let activePlayers = MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(
                processes: processes,
                controlledDeviceID: controlledDeviceID
            )
            let shouldAccept = MultiPlayerArbitrationPolicy.shouldAcceptTrackEvent(
                forControlledDeviceID: controlledDeviceID,
                playerBundleIdentifier: bundleID,
                processes: processes
            )

            let isCurrentPlayer = (self.currentTrack.flatMap { Self.resolveBundleIdentifier(track: $0) } == bundleID)
            let isPauseOrStop = (trackInfo.payload.isPlaying == false)

            if isPauseOrStop {
                // Any pause or stop notification from a registered player immediately cancels pending stabilization
                self.arbitrationTracker.cancelStabilization(reason: "player \(bundleID) reported pause/stop")
                self.multiPlayerStabilizationWorkItem?.cancel()
                self.multiPlayerStabilizationWorkItem = nil

                self.resolvedPlaybackStatuses[bundleID] = .paused
                if self.arbitrationConfirmedSinglePlayer == bundleID {
                    self.arbitrationConfirmedSinglePlayer = nil
                }

                if bundleID == PlayerProfile.appleMusic.bundleIdentifier {
                    self.appleMusic.invalidatePlaybackStateCache()
                }

                if isCurrentPlayer {
                    RateSyncLog.switching.info("[Pause/Stop] current player \(bundleID, privacy: .public) paused/stopped (shouldAccept=\(shouldAccept)), invalidating in-flight track queries")
                    self.handlePlayerPauseOrStop(trackInfo, eventDate: receivedAt)
                } else {
                    self.invalidatePendingFormatWrites(reason: "player \(bundleID) paused or stopped")
                }
            } else if shouldAccept {
                let hasMultipleActivePlayers = activePlayers.count > 1
                let isMultiPlayerPendingOrActive = self.isMultiPlayerConflictActiveOnProcessQueue || self.arbitrationTracker.isStabilizationScheduled
                if !hasMultipleActivePlayers && !isMultiPlayerPendingOrActive {
                    self.handleTrackDidChange(trackInfo, eventDate: receivedAt)
                }
            } else {
                RateSyncLog.switching.info("[Takeover] \(bundleID, privacy: .public) is not outputting to controlled device \(controlledDeviceID), ignoring track change for controlled device")
            }

            self.evaluateMultiPlayerActivityInternal(
                controlledDeviceID: controlledDeviceID,
                processes: processes,
                activeOutputPlayers: activePlayers
            )
        }
    }

    func evaluateMultiPlayerActivity() {
        processQueue.async { [weak self] in
            guard let self else { return }
            let controlledDevice = self.controlledOutputDevice
            guard let controlledDeviceID = controlledDevice?.id else { return }

            let processes = self.audioProcessMonitor.currentAudioProcesses()
            let activeOutputPlayers = MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(
                processes: processes,
                controlledDeviceID: controlledDeviceID
            )

            self.evaluateMultiPlayerActivityInternal(
                controlledDeviceID: controlledDeviceID,
                processes: processes,
                activeOutputPlayers: activeOutputPlayers
            )
        }
    }

    func evaluateMultiPlayerActivityInternal(
        controlledDeviceID: AudioObjectID,
        processes: [AudioProcessSnapshot],
        activeOutputPlayers: Set<String>,
        requiresLiveEvidence: Bool = false,
        fromSteadyStatePolling: Bool = false
    ) {
        if let op = dacSwitch {
            if dacContextIsCurrent(op, processes: processes) { return }
            cancelDACSwitch()
        }
        // HAL can still report silence just after Music acknowledges play.
        // Preserve the generation (and its write/failure record) until output
        // returns. A pause event, takeover or changed device retains authority.
        if activeOutputPlayers.isEmpty, dacHistory.awaitingPlaybackEcho(
            track: currentTrack, generation: currentTrackGeneration, player: Self.resolveBundleIdentifier(track: currentTrack),
            deviceUID: self.controlledOutputDevice?.uid, now: Date()
        ) { return }
        let evaluatedAt = Date()
        let outputPIDs = PlaybackWriteAuthorityPolicy.activeOutputPIDs(in: processes, on: controlledDeviceID)
        let outputChanged = self.arbitrationEvaluatedDeviceID == controlledDeviceID
            && self.arbitrationEvaluatedOutputPIDs != outputPIDs
        // Increment query generation UPFRONT via tracker so any pending previous async query results are discarded!
        let queryGen = self.arbitrationTracker.beginQuery()

        // Track active player members; if member set changed, cancel old stabilization timer and bump version!
        let playersChanged = self.arbitrationTracker.updateActiveOutputPlayers(activeOutputPlayers)
        if playersChanged {
            self.multiPlayerStabilizationWorkItem?.cancel()
            self.multiPlayerStabilizationWorkItem = nil
        }

        if let current = self.currentTrack,
           let currentBundleID = Self.resolveBundleIdentifier(track: current),
           !activeOutputPlayers.contains(currentBundleID) {
            self.currentTrackGeneration &+= 1
            self.pendingCandidate = nil
        }

        if activeOutputPlayers.isEmpty {
            self.arbitrationTracker.handleEmptyProcesses()
            self.multiPlayerStabilizationWorkItem?.cancel()
            self.multiPlayerStabilizationWorkItem = nil
            self.isArbitrationPending = false
            self.arbitrationConfirmedSinglePlayer = nil
            self.arbitrationEvaluatedAt = nil
            self.resolvedPlaybackStatuses.removeAll()
            if self.isMultiPlayerConflictActiveOnProcessQueue {
                self.setMultiPlayerConflictActive(false)
            }
            return
        }

        self.isArbitrationPending = true
        if playersChanged {
            self.arbitrationConfirmedSinglePlayer = nil
        }

        // Map active PIDs for each player outputting to the controlled device
        var playerActivePIDs: [String: Set<pid_t>] = [:]
        var hasOtherAudioSource = false
        for proc in processes where proc.isRunningOutput && proc.outputDeviceIDs.contains(controlledDeviceID) {
            if let bID = proc.bundleIdentifier, activeOutputPlayers.contains(bID) {
                playerActivePIDs[bID, default: []].insert(proc.pid)
            } else {
                hasOtherAudioSource = true
            }
        }

        let group = DispatchGroup()
        var statuses: [String: PlayerPlaybackStatus] = [:]
        var resolvedIdentities: [String: PlayerTrackIdentity] = [:]
        let lock = NSLock()

        for player in activeOutputPlayers {
            group.enter()
            let latestRecord = self.latestPlayerRecords[player]
            let activePIDs = playerActivePIDs[player] ?? []
            self.playerPlaybackResolver.resolvePlaybackStatus(
                for: player,
                activeProcessIDs: activePIDs,
                latestRecord: latestRecord,
                hasOtherAudioSource: hasOtherAudioSource,
                requiresLiveEvidence: requiresLiveEvidence || (outputChanged && hasOtherAudioSource),
                onTrackIdentityResolved: { identity in
                    lock.lock()
                    resolvedIdentities[player] = identity
                    lock.unlock()
                }
            ) { status in
                lock.lock()
                statuses[player] = status
                lock.unlock()
                group.leave()
            }
        }

        group.notify(queue: self.processQueue) { [weak self] in
            guard let self else { return }
            guard self.dacSwitch == nil else { return }
            // A query begun before the internal pause can outlive the whole
            // transaction. Its result must not refresh playback authority.
            if let cutoff = self.dacArbitrationCutoff, queryGen < cutoff { return }
            // Stale query guard: must match the query generation recorded at start
            guard self.arbitrationTracker.isQueryResultValid(queryGen: queryGen) else {
                RateSyncLog.switching.info("[MultiPlayer] stale query result generation \(queryGen) vs current \(self.arbitrationTracker.queryGeneration), discarded")
                return
            }
            self.isArbitrationPending = false

            // Controlled device check: verify device has not changed during async query
            let currentDevice = self.controlledOutputDevice
            guard let currentDeviceID = currentDevice?.id, currentDeviceID == controlledDeviceID else {
                RateSyncLog.switching.info("[MultiPlayer] controlled device changed during arbitration, discarded")
                return
            }

            // Only a current query may update the status cache. A late result
            // from before a pause must not restore the old player's write
            // authority when a helper process causes another re-evaluation.
            let currentProcesses = self.audioProcessMonitor.currentAudioProcesses()
            guard PlaybackWriteAuthorityPolicy.activeOutputPIDs(in: currentProcesses, on: controlledDeviceID) == outputPIDs else {
                self.arbitrationEvaluatedAt = nil
                self.arbitrationConfirmedSinglePlayer = nil
                self.evaluateMultiPlayerActivity()
                return
            }
            var trackChangedFromDirectQuery = Set<String>()
            for (player, identity) in resolvedIdentities {
                guard statuses[player] == .playing,
                      let resolvedTitle = identity.title, !resolvedTitle.isEmpty,
                      let activePID = playerActivePIDs[player]?.sorted().first else {
                    continue
                }
                let existingRecord = self.latestPlayerRecords[player]
                let knownID = self.confirmedPlayerTrackIdentifiers[player] ?? existingRecord?.trackIdentifier
                if let existingRecord {
                    let expectedMetadata = PlayerTrackIdentity(
                        playerTrackID: knownID,
                        title: existingRecord.trackInfo.payload.title,
                        artist: existingRecord.trackInfo.payload.artist,
                        album: existingRecord.trackInfo.payload.album
                    )
                    let metadataChanged = !PlayerTrackIdentity.matches(
                        expected: expectedMetadata,
                        live: identity,
                        sampleRateMatchMode: .ignore
                    )
                    if metadataChanged {
                        let directTrackInfo = TrackInfo(payload: TrackInfo.Payload(
                            title: resolvedTitle,
                            artist: identity.artist,
                            album: identity.album,
                            isPlaying: true,
                            bundleIdentifier: player,
                            PID: activePID
                        ))
                        let newRecord = PlayerTrackRecord(
                            trackInfo: directTrackInfo,
                            bundleIdentifier: player,
                            processID: activePID,
                            recordedAt: evaluatedAt,
                            trackIdentifier: identity.playerTrackID
                        )
                        self.latestPlayerRecords[player] = newRecord
                        self.confirmedPlayerFormats.removeValue(forKey: player)
                        if let trackID = identity.playerTrackID {
                            self.confirmedPlayerTrackIdentifiers[player] = trackID
                        } else {
                            self.confirmedPlayerTrackIdentifiers.removeValue(forKey: player)
                        }
                        if player == PlayerProfile.appleMusic.bundleIdentifier {
                            self.appleMusicRateBoundTrack = nil
                            self.appleMusicLastKnownCurrentTrackSampleRate = nil
                            self.appleMusicFormatEvidence = nil
                            self.appleMusicDecoderFormatEvidence = nil
                            self.appleMusicFallbackFormat = nil
                            self.appleMusicFallbackAttemptedForTrack = false
                            self.appleMusicMinimumLogDate = (identity.playerTrackID != nil && identity.sampleRate == nil) ? evaluatedAt : nil
                            self.appleMusicAtmosProbeScheduledGeneration = nil
                            self.appleMusicAtmosProbeCompletedGeneration = nil
                            self.appleMusicAtmosProbeLastCompletedAt = nil
                            self.clearLogStatsCache()
                        }
                        self.trackStartedAtByPlayer[player] = evaluatedAt
                        self.lastTrackChangeDatesByPlayer[player] = evaluatedAt.addingTimeInterval(-0.5)
                        trackChangedFromDirectQuery.insert(player)
                    } else if let trackID = identity.playerTrackID,
                              knownID == nil,
                              self.pendingCandidate == nil,
                              self.pendingFormatWriteCheck == nil,
                              self.confirmedPlayerFormats[player] == nil {
                        if player == PlayerProfile.appleMusic.bundleIdentifier && identity.sampleRate == nil {
                            self.appleMusicFormatEvidence = nil
                            self.appleMusicDecoderFormatEvidence = nil
                            self.appleMusicFallbackFormat = nil
                            self.appleMusicFallbackAttemptedForTrack = false
                            self.appleMusicLastKnownCurrentTrackSampleRate = nil
                            self.appleMusicMinimumLogDate = evaluatedAt
                            self.clearLogStatsCache()
                        }
                        self.confirmedPlayerTrackIdentifiers[player] = trackID
                    }
                } else {
                    let directTrackInfo = TrackInfo(payload: TrackInfo.Payload(
                        title: resolvedTitle,
                        artist: identity.artist,
                        album: identity.album,
                        isPlaying: true,
                        bundleIdentifier: player,
                        PID: activePID
                    ))
                    let newRecord = PlayerTrackRecord(
                        trackInfo: directTrackInfo,
                        bundleIdentifier: player,
                        processID: activePID,
                        recordedAt: evaluatedAt,
                        trackIdentifier: identity.playerTrackID
                    )
                    self.latestPlayerRecords[player] = newRecord
                    if let trackID = identity.playerTrackID {
                        if player == PlayerProfile.appleMusic.bundleIdentifier && identity.sampleRate == nil {
                            self.appleMusicFormatEvidence = nil
                            self.appleMusicDecoderFormatEvidence = nil
                            self.appleMusicFallbackFormat = nil
                            self.appleMusicFallbackAttemptedForTrack = false
                            self.appleMusicLastKnownCurrentTrackSampleRate = nil
                            self.appleMusicMinimumLogDate = evaluatedAt
                            self.clearLogStatsCache()
                        }
                        self.confirmedPlayerTrackIdentifiers[player] = trackID
                    }
                    self.trackStartedAtByPlayer[player] = evaluatedAt
                    self.lastTrackChangeDatesByPlayer[player] = evaluatedAt.addingTimeInterval(-0.5)
                    trackChangedFromDirectQuery.insert(player)
                }
            }
            self.arbitrationEvaluatedAt = evaluatedAt
            self.arbitrationEvaluatedDeviceID = controlledDeviceID
            self.arbitrationEvaluatedOutputPIDs = outputPIDs
            self.resolvedPlaybackStatuses = statuses

            let supportedRates = currentDevice?.nominalSampleRates ?? []
            let action = MultiPlayerArbitrationPolicy.evaluate(
                activeOutputPlayers: activeOutputPlayers,
                playbackStatuses: statuses,
                supportedSampleRates: supportedRates,
                previousWasMultiPlayer: self.isMultiPlayerConflictActiveOnProcessQueue
            )

            switch action {
            case .multiPlayerConflict(let targetRate, let isSupported):
                self.arbitrationConfirmedSinglePlayer = nil
                // Invalidate in-flight single track probes immediately
                self.currentTrackGeneration &+= 1
                self.pendingCandidate = nil

                guard isSupported else {
                    RateSyncLog.switching.info("[MultiPlayer] device does not support \(targetRate, privacy: .public) Hz, keeping current format")
                    self.arbitrationTracker.cancelStabilization(reason: "device does not support target rate")
                    self.multiPlayerStabilizationWorkItem?.cancel()
                    self.multiPlayerStabilizationWorkItem = nil
                    if self.isMultiPlayerConflictActiveOnProcessQueue {
                        self.setMultiPlayerConflictActive(false)
                    }
                    self.arbitrationTracker.resetConflict()
                    return
                }

                if self.isMultiPlayerConflictActiveOnProcessQueue {
                    if currentDevice?.nominalSampleRate != targetRate {
                        self.commitMultiPlayerConflict(targetRate: targetRate, isSupportedByDevice: true, deviceID: controlledDeviceID)
                    }
                } else {
                    let scheduleResult = self.arbitrationTracker.scheduleStabilization(
                        targetRate: targetRate,
                        players: activeOutputPlayers
                    )
                    if scheduleResult.shouldSchedule {
                        let timerVersion = scheduleResult.version
                        let workItem = DispatchWorkItem { [weak self] in
                            guard let self else { return }
                            self.processQueue.async {
                                guard self.arbitrationTracker.scheduledStateVersion == timerVersion else { return }
                                self.multiPlayerStabilizationWorkItem = nil

                                let nowDevice = self.controlledOutputDevice
                                guard let nowDeviceID = nowDevice?.id, nowDeviceID == controlledDeviceID else {
                                    self.arbitrationTracker.cancelStabilization(reason: "controlled device changed during stabilization")
                                    return
                                }

                                let nowProcesses = self.audioProcessMonitor.currentAudioProcesses()
                                let nowActive = MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(
                                    processes: nowProcesses,
                                    controlledDeviceID: nowDeviceID
                                )

                                let recordSnapshots: [String: PlayerPlaybackRecordSnapshot] = self.latestPlayerRecords.mapValues {
                                    PlayerPlaybackRecordSnapshot(
                                        bundleIdentifier: $0.bundleIdentifier,
                                        isPlaying: $0.trackInfo.payload.isPlaying,
                                        processID: $0.processID,
                                        recordedAt: $0.recordedAt
                                    )
                                }

                                guard self.arbitrationTracker.canCommitStabilization(
                                    timerVersion: timerVersion,
                                    activeOutputPlayers: nowActive,
                                    records: recordSnapshots
                                ) else {
                                    RateSyncLog.switching.info("[MultiPlayer] stabilization condition no longer met (version=\(timerVersion)), cancelling 48 kHz switch")
                                    self.arbitrationTracker.cancelStabilization(reason: "condition not met at stabilization expiration")
                                    return
                                }

                                guard self.arbitrationTracker.endStabilizationTimer(timerVersion: timerVersion) else { return }
                                self.commitMultiPlayerConflict(targetRate: targetRate, isSupportedByDevice: isSupported, deviceID: nowDeviceID)
                            }
                        }
                        self.multiPlayerStabilizationWorkItem = workItem
                        self.processQueue.asyncAfter(
                            deadline: .now() + Self.multiPlayerStabilizationDelay,
                            execute: workItem
                        )
                    }
                }

            case .singlePlayer(let bundleID, let isTransitionFromMultiPlayer):
                self.arbitrationTracker.cancelStabilization(reason: "transition to single player \(bundleID)")
                self.multiPlayerStabilizationWorkItem?.cancel()
                self.multiPlayerStabilizationWorkItem = nil
                self.arbitrationConfirmedSinglePlayer = bundleID

                let currentTrackBundleID = self.currentTrack.flatMap { Self.resolveBundleIdentifier(track: $0) }
                let currentTrackUID = self.currentTrack?.id
                let latestTrackUID = self.latestPlayerRecords[bundleID]?.trackInfo.payload.uniqueIdentifier
                let isTrackChanged = trackChangedFromDirectQuery.contains(bundleID)
                    || (latestTrackUID != nil && currentTrackUID != latestTrackUID)
                let needsRecovery = self.isMultiPlayerConflictActiveOnProcessQueue || isTransitionFromMultiPlayer || currentTrackBundleID != bundleID || isTrackChanged

                if needsRecovery {
                    self.setMultiPlayerConflictActive(false)
                    self.arbitrationTracker.resetConflict()
                    RateSyncLog.switching.info("[MultiPlayer] recovering single player \(bundleID, privacy: .public)")
                    self.reevaluateSinglePlayerFormat(bundleIdentifier: bundleID)
                } else if let currentTrack = self.currentTrack,
                          Self.resolveBundleIdentifier(track: currentTrack) == bundleID {
                    if !self.isAppleMusicSource && self.formatProbeBudget.isPaused {
                        let now = Date()
                        let record = self.latestPlayerRecords[bundleID]
                        let resumedAt = record?.trackInfo.payload.isPlaying == true ? record?.recordedAt : nil
                        self.resumeFormatProbing(at: resumedAt ?? now)
                    }
                    // The initial track event can arrive before arbitration
                    // finishes. Re-run the probe now that a fresh single-player
                    // authority has been established; when triggered from the
                    // periodic polling timer, skip re-probing already-settled tracks.
                    let shouldRerunProbe: Bool
                    if fromSteadyStatePolling {
                        let deviceMatched = self.isCurrentDeviceMatched(for: currentTrack, device: currentDevice)
                        let effectiveAppleMusicState: AppleMusicSampleRateState = self.appleMusicSampleRateState == .notPlaying
                            ? .waiting
                            : self.appleMusicSampleRateState
                        shouldRerunProbe = SteadyStatePollingPolicy.shouldPollTrack(
                            hasCurrentTrack: true,
                            isTrackLocked: self.isTrackLockedOnDevice(currentTrack, device: currentDevice),
                            isDeviceMatched: deviceMatched,
                            hasPendingCandidate: self.pendingCandidate != nil,
                            appleMusicState: effectiveAppleMusicState,
                            trackStartedAt: self.currentTrackRequeryStartedAt ?? self.currentTrackStartedAt,
                            now: Date(),
                            isPlaybackPaused: !self.isAppleMusicSource && self.formatProbeBudget.isPaused
                        )
                    } else {
                        shouldRerunProbe = true
                    }
                    if shouldRerunProbe {
                        self.switchLatestSampleRate(for: currentTrack, generation: self.currentTrackGeneration)
                    }
                }

            case .keepCurrent(let reason):
                self.arbitrationConfirmedSinglePlayer = nil
                self.arbitrationTracker.cancelStabilization(reason: reason)
                self.multiPlayerStabilizationWorkItem?.cancel()
                self.multiPlayerStabilizationWorkItem = nil
                self.invalidatePendingFormatWrites(reason: "arbitration kept current format: \(reason)")
                if !reason.contains("cannot be determined") {
                    if self.isMultiPlayerConflictActiveOnProcessQueue {
                        self.setMultiPlayerConflictActive(false)
                        self.arbitrationTracker.resetConflict()
                    }
                }
                RateSyncLog.switching.info("[MultiPlayer] keepCurrent: \(reason, privacy: .public)")
            }
        }
    }

    func commitMultiPlayerConflict(targetRate: Double, isSupportedByDevice: Bool, deviceID: AudioObjectID) {
        let processes = audioProcessMonitor.currentAudioProcesses()
        guard !isArbitrationPending,
              isPlaybackEvaluationCurrent(processes: processes, deviceID: deviceID) else {
            return
        }
        guard isSupportedByDevice else {
            RateSyncLog.switching.info("[MultiPlayer] device does not support \(targetRate, privacy: .public) Hz, keeping current format")
            self.setMultiPlayerConflictActive(false)
            self.arbitrationTracker.resetConflict()
            return
        }
        guard let device = self.controlledOutputDevice,
              device.id == deviceID else {
            self.setMultiPlayerConflictActive(false)
            self.arbitrationTracker.resetConflict()
            return
        }

        // Records can start the wait, but the write needs fresh playing evidence.
        // Keep these answers local to the conflict path; they do not authorize single-player writes.
        let candidates = conflictPlaybackPIDs(in: processes, on: deviceID)
        guard candidates.count >= 2 else { return }
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        let queryGeneration = arbitrationTracker.queryGeneration
        let trackGeneration = currentTrackGeneration
        let outputPIDs = PlaybackWriteAuthorityPolicy.activeOutputPIDs(in: processes, on: deviceID)
        let maxAnswerAge = PlaybackWriteAuthorityPolicy.maxLiveAnswerAge

        func confirm(_ players: [String: Set<pid_t>], keeping recentAnswers: [String: TimeInterval]) {
            let group = DispatchGroup()
            let lock = NSLock()
            var playingAnswers = recentAnswers
            for (bundleID, pids) in players {
                group.enter()
                playerPlaybackResolver.resolvePlaybackStatus(
                    for: bundleID, activeProcessIDs: pids, latestRecord: latestPlayerRecords[bundleID],
                    hasOtherAudioSource: true, requiresLiveEvidence: true
                ) { status in
                    let answeredAt = ProcessInfo.processInfo.systemUptime
                    if status == .playing {
                        lock.lock()
                        playingAnswers[bundleID] = answeredAt
                        lock.unlock()
                    }
                    group.leave()
                }
            }

            group.notify(queue: processQueue) { [weak self] in
                guard let self, !self.isArbitrationPending,
                      self.arbitrationTracker.isQueryResultValid(queryGen: queryGeneration),
                      self.currentTrackGeneration == trackGeneration,
                      let liveDevice = self.controlledOutputDevice,
                      liveDevice.id == deviceID,
                      liveDevice.uid == device.uid else { return }

                let liveProcesses = self.audioProcessMonitor.currentAudioProcesses()
                guard self.conflictPlaybackPIDs(in: liveProcesses, on: deviceID) == candidates,
                      PlaybackWriteAuthorityPolicy.activeOutputPIDs(in: liveProcesses, on: deviceID) == outputPIDs,
                      self.isPlaybackEvaluationCurrent(processes: liveProcesses, deviceID: deviceID),
                      liveDevice.nominalSampleRates?.contains(targetRate) == true else {
                    self.evaluateMultiPlayerActivity()
                    return
                }

                let now = ProcessInfo.processInfo.systemUptime
                guard now <= deadline else { return }
                let fresh = playingAnswers.filter { now - $0.value <= maxAnswerAge }
                if fresh.count >= 2 {
                    self.applyConfirmedMultiPlayerConflict(targetRate: targetRate, device: liveDevice)
                } else if recentAnswers.isEmpty, !fresh.isEmpty, playingAnswers.count >= 2 {
                    // Refresh only the earlier positive answers, once, within the same deadline.
                    let stale = candidates.filter { playingAnswers[$0.key] != nil && fresh[$0.key] == nil }
                    confirm(stale, keeping: fresh)
                } else {
                    RateSyncLog.switching.info("[MultiPlayer] fewer than two fresh playing answers; keeping current format")
                }
            }
        }
        confirm(candidates, keeping: [:])
    }

    private func conflictPlaybackPIDs(in processes: [AudioProcessSnapshot], on deviceID: AudioObjectID) -> [String: Set<pid_t>] {
        var result: [String: Set<pid_t>] = [:]
        for process in processes where process.isRunningOutput && process.outputDeviceIDs.contains(deviceID) {
            guard let bundleID = process.bundleIdentifier,
                  MultiPlayerArbitrationPolicy.registeredBundleIdentifiers.contains(bundleID),
                  resolvedPlaybackStatuses[bundleID] == .playing else { continue }
            result[bundleID, default: []].insert(process.pid)
        }
        return result
    }

    private func applyConfirmedMultiPlayerConflict(targetRate: Double, device: AudioDevice) {
        RateSyncLog.switching.info("[MultiPlayer] multiple players active, switching output to \(targetRate, privacy: .public) Hz")
        self.currentTrackGeneration &+= 1
        self.pendingCandidate = nil
        let rateOk = device.setNominalSampleRate(targetRate)
        let confirmedNominal = device.nominalSampleRate
        let applySucceeded = DeviceFormatVerification.isSampleRateApplied(
            targetRate: targetRate,
            nominalRate: confirmedNominal,
            rateSetOk: rateOk
        )
        if applySucceeded {
            self.setMultiPlayerConflictActive(true)
            self.arbitrationTracker.markConflictActive()
            RateSyncLog.switching.info("[MultiPlayer] 48 kHz verified and applied to device '\(device.name, privacy: .public)'")
            let readBackOutputBitDepth = device.streams(scope: .output)?.first?.physicalFormat
                .map { Int($0.mBitsPerChannel) }
                .flatMap { $0 > 0 ? $0 : nil }
            self.updateSampleRate(
                targetRate,
                bitDepth: readBackOutputBitDepth ?? self.previousBitDepth,
                runUserScript: true,
                preserveCandidate: false
            )
        } else {
            self.setMultiPlayerConflictActive(false)
            self.arbitrationTracker.resetConflict()
            RateSyncLog.switching.error("[MultiPlayer] Device '\(device.name, privacy: .public)' rejected 48 kHz (rateSetOk=\(rateOk), confirmedNominal=\(confirmedNominal ?? -1, privacy: .public) Hz), preserving current format")
        }
    }

    func reevaluateSinglePlayerFormat(bundleIdentifier: String) {
        guard self.arbitrationConfirmedSinglePlayer == bundleIdentifier,
              !self.isArbitrationPending,
              self.resolvedPlaybackStatuses[bundleIdentifier] == .playing else {
            RateSyncLog.switching.info("[MultiPlayer] refusing single-player recovery for \(bundleIdentifier, privacy: .public) without fresh playing authority")
            return
        }
        RateSyncLog.switching.info("[MultiPlayer] re-evaluating single player format for \(bundleIdentifier, privacy: .public)")
        self.currentTrackGeneration &+= 1
        self.pendingCandidate = nil

        let latestRecord = self.latestPlayerRecords[bundleIdentifier]
        let trackSnapshot: MediaTrack?
        let trackChanged: Bool
        if let record = latestRecord {
            let mediaTrack = MediaTrack(trackInfo: record.trackInfo)
            trackChanged = (self.currentTrack != mediaTrack)
            self.previousTrack = self.currentTrack
            self.currentTrack = mediaTrack
            trackSnapshot = mediaTrack

            RateSyncWidgetConfiguration.saveNowPlayingTrack(
                title: record.trackInfo.payload.title,
                artist: record.trackInfo.payload.artist,
                artworkDataBase64: record.trackInfo.payload.artworkDataBase64,
                updatedAt: record.recordedAt
            )
            reloadWidgetTimeline(reason: "now playing metadata updated on single player recovery")
        } else {
            trackChanged = false
            trackSnapshot = self.currentTrack
        }

        if let confirmedDate = self.confirmedPlayerFormats[bundleIdentifier]?.lastTrackChangeDate {
            self.lastTrackChangeDate = confirmedDate
        } else if let playerBoundary = self.lastTrackChangeDatesByPlayer[bundleIdentifier] {
            self.lastTrackChangeDate = playerBoundary
        }
        if let confirmedStartedAt = self.confirmedPlayerFormats[bundleIdentifier]?.trackStartedAt {
            self.currentTrackStartedAt = confirmedStartedAt
        } else if let playerStartedAt = self.trackStartedAtByPlayer[bundleIdentifier] {
            self.currentTrackStartedAt = playerStartedAt
        }

        if bundleIdentifier == PlayerProfile.appleMusic.bundleIdentifier {
            self.appleMusic.invalidatePlaybackStateCache()
            self.appleMusicSampleRateQueryID &+= 1
            self.appleMusicSampleRateState = .waiting
            let now = Date()
            self.appleMusicSampleRateWaitStartedAt = now
            self.appleMusicSampleRateLastQueriedAt = nil
            self.currentTrackStartedAt = now
            self.currentTrackRequeryStartedAt = now
            let isConfirmed = trackSnapshot.map { self.hasConfirmedTrackFormat(for: $0) } ?? false
            if trackChanged || !isConfirmed {
                self.appleMusicLastKnownCurrentTrackSampleRate = nil
                self.appleMusicFormatEvidence = nil
                self.appleMusicDecoderFormatEvidence = nil
                self.appleMusicFallbackFormat = nil
                self.appleMusicFallbackAttemptedForTrack = false
                self.appleMusicAtmosProbeScheduledGeneration = nil
                self.appleMusicAtmosProbeCompletedGeneration = nil
                self.appleMusicAtmosProbeLastCompletedAt = nil
            }
            self.renewTimer()
            if let track = trackSnapshot {
                self.trackDeviceMatch.removeValue(forKey: track)
                self.trackAndSample.removeValue(forKey: track)
                self.trackAndBitDepth.removeValue(forKey: track)
                self.trackLockedDeviceUID.removeValue(forKey: track)
                self.switchLatestSampleRate(for: track, generation: self.currentTrackGeneration)
            }
        } else {
            self.resetNonAppleMusicProbeWindow()
            let now = Date()
            self.currentTrackRequeryStartedAt = now
            self.renewTimer()
            if let track = trackSnapshot {
                self.trackDeviceMatch.removeValue(forKey: track)
                self.trackAndSample.removeValue(forKey: track)
                self.trackAndBitDepth.removeValue(forKey: track)
                self.trackLockedDeviceUID.removeValue(forKey: track)
                if let confirmed = self.confirmedPlayerFormats[bundleIdentifier],
                   confirmed.track == track {
                    RateSyncLog.switching.info("[MultiPlayer] restoring preserved format \(confirmed.sampleRate, privacy: .public) Hz / \(confirmed.sourceBitDepth.map { "\($0)bit" } ?? "nil", privacy: .public) for \(bundleIdentifier, privacy: .public)")
                    let defaultDevice = self.controlledOutputDevice
                    let stat = CMPlayerStats(
                        sampleRate: confirmed.sourceSampleRate ?? confirmed.sampleRate,
                        bitDepth: confirmed.sourceBitDepth,
                        date: confirmed.lastTrackChangeDate ?? self.lastTrackChangeDate ?? now
                    )
                    self.cacheConfirmedDeviceMatch(
                        track,
                        deviceUID: confirmed.deviceUID ?? defaultDevice?.uid,
                        sampleRate: confirmed.sampleRate,
                        bitDepth: confirmed.sourceBitDepth ?? confirmed.bitDepth,
                        sourceSampleRate: confirmed.sourceSampleRate ?? confirmed.sampleRate
                    )
                    self.applyStats(
                        [stat],
                        source: .decoderLog,
                        expectedTrack: track,
                        generation: self.currentTrackGeneration,
                        recursion: false
                    )
                } else {
                    self.switchLatestSampleRate(for: track, generation: self.currentTrackGeneration)
                }
            }
        }
    }

}
