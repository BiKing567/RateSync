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

    func cancelArbitrationStabilization(reason: String) {
        arbitrationTracker.cancelStabilization(reason: reason)
        multiPlayerStabilizationWorkItem?.cancel()
        multiPlayerStabilizationWorkItem = nil
    }

    func resetMultiPlayerConflict() {
        if isMultiPlayerConflictActiveOnProcessQueue { setMultiPlayerConflictActive(false) }
        arbitrationTracker.resetConflict()
    }

    func handlePlayerPauseOrStop(_ trackInfo: TrackInfo, eventDate: Date?) {
        let newMediaTrack = MediaTrack(trackInfo: trackInfo)
        if consumesDACTrackEvent(newMediaTrack, player: Self.resolveBundleIdentifier(track: newMediaTrack), isPlaying: false) { return }
        invalidatePendingFormatWrites(reason: "current player paused or stopped")

        let trackChanged = (currentTrack != newMediaTrack)
        let bundleID = trackInfo.payload.bundleIdentifier ?? currentTrack.flatMap { Self.resolveBundleIdentifier(track: $0) }
        if let bundleID {
            signalProbe.invalidate(bundleIdentifier: bundleID, deviceID: controlledOutputDevice?.id)
        }
        if bundleID == PlayerProfile.appleMusic.bundleIdentifier {
            appleMusic.invalidatePlaybackStateCache()
            appleMusicState.sampleRateState = .notPlaying
            appleMusicState.waitStartedAt = nil
            appleMusicState.cancelTimersAndInvalidateQuery()
            if trackChanged || !trackFormatCache.hasConfirmedFormat(for: newMediaTrack) {
                appleMusicState.clearEvidence(resetAtmosLatches: true)
            }
        } else {
            formatProbeBudget.setPaused(true)
        }

        if trackChanged, let bundleID = trackInfo.payload.bundleIdentifier {
            let receivedAt = eventDate ?? Date()
            trackStartedAtByPlayer[bundleID] = receivedAt
            lastTrackChangeDatesByPlayer[bundleID] = receivedAt.addingTimeInterval(-0.5)
        }

        previousTrack = currentTrack
        currentTrack = newMediaTrack
        updateWidgetNowPlayingIfNeeded(trackInfo, eventDate: eventDate, reason: "now playing metadata updated on pause")
    }

    func playerTrackInfoDidChange(_ trackInfo: TrackInfo, bundleIdentifier: String?, eventDate: Date?) {
        guard let bundleID = bundleIdentifier ?? trackInfo.payload.bundleIdentifier else { return }
        let receivedAt = eventDate ?? Date()
        let record = PlayerTrackRecord(trackInfo: trackInfo, bundleIdentifier: bundleID, processID: trackInfo.payload.PID, recordedAt: receivedAt)

        processQueue.async { [weak self] in
            guard let self else { return }
            let newMediaTrack = MediaTrack(trackInfo: trackInfo)
            if let op = self.dacSwitch, op.token.player != bundleID, trackInfo.payload.isPlaying == true { self.cancelDACSwitch() }
            if self.consumesDACTrackEvent(newMediaTrack, player: bundleID, isPlaying: trackInfo.payload.isPlaying) { return }

            let previousRecordTrack = self.latestPlayerRecords[bundleID].map { MediaTrack(trackInfo: $0.trackInfo) }
            self.latestPlayerRecords[bundleID] = record
            let isSameSong = (previousRecordTrack == newMediaTrack) && (self.lastTrackChangeDatesByPlayer[bundleID] != nil)
            if PlayerProfile.profile(for: bundleID)?.formatDetection == .audioQueueLogs,
               !isSameSong || trackInfo.payload.isPlaying == false {
                self.signalProbe.invalidate(bundleIdentifier: bundleID, deviceID: self.controlledOutputDevice?.id)
            }

            if !isSameSong {
                if let consumedDate = self.currentTrackAudioQueueLogDateByPlayer[bundleID] {
                    if let previousDate = self.previousTrackAudioQueueLogDateByPlayer[bundleID] {
                        self.previousTrackAudioQueueLogDateByPlayer[bundleID] = max(previousDate, consumedDate)
                    } else {
                        self.previousTrackAudioQueueLogDateByPlayer[bundleID] = consumedDate
                    }
                }
                self.currentTrackAudioQueueLogDateByPlayer.removeValue(forKey: bundleID)
                self.confirmedPlayerFormats.removeValue(forKey: bundleID)
                self.confirmedPlayerTrackIdentifiers.removeValue(forKey: bundleID)
                if bundleID == PlayerProfile.appleMusic.bundleIdentifier {
                    self.appleMusicState.clearEvidence(clearRateBoundTrack: true, resetAtmosLatches: true, minimumLogDate: .some(nil))
                }
                if let previousStartedAt = self.trackStartedAtByPlayer[bundleID], previousStartedAt < receivedAt {
                    if let existing = self.previousTrackStartedAtByPlayer[bundleID] {
                        self.previousTrackStartedAtByPlayer[bundleID] = max(existing, previousStartedAt)
                    } else {
                        self.previousTrackStartedAtByPlayer[bundleID] = previousStartedAt
                    }
                }
                self.trackStartedAtByPlayer[bundleID] = receivedAt
                self.lastTrackChangeDatesByPlayer[bundleID] = receivedAt.addingTimeInterval(-0.5)
            } else if self.trackStartedAtByPlayer[bundleID] == nil && trackInfo.payload.isPlaying != false {
                self.trackStartedAtByPlayer[bundleID] = receivedAt
                self.lastTrackChangeDatesByPlayer[bundleID] = receivedAt.addingTimeInterval(-0.5)
            }

            guard let controlledDeviceID = self.controlledOutputDevice?.id else { return }
            let processes = self.audioProcessMonitor.currentAudioProcesses()
            let activePlayers = MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(
                processes: processes, controlledDeviceID: controlledDeviceID
            )
            let shouldAccept = MultiPlayerArbitrationPolicy.shouldAcceptTrackEvent(
                forControlledDeviceID: controlledDeviceID, playerBundleIdentifier: bundleID, processes: processes
            )
            let isCurrentPlayer = (self.currentTrack.flatMap { Self.resolveBundleIdentifier(track: $0) } == bundleID)
            let isTransientTransitionPause = PlayerTrackInfoPolicy.isTransientTransitionPause(
                isPlaying: trackInfo.payload.isPlaying,
                isSameSong: isSameSong,
                shouldAccept: shouldAccept,
                bundleIdentifier: bundleID,
                hasActiveCoreAudioOutput: self.hasActiveCoreAudioOutput(
                    for: newMediaTrack, on: self.controlledOutputDevice, in: processes
                )
            )

            if PlayerTrackInfoPolicy.shouldPauseForStopEvent(
                isPlaying: trackInfo.payload.isPlaying,
                isTransientTransitionPause: isTransientTransitionPause
            ) {
                self.cancelArbitrationStabilization(reason: "player \(bundleID) reported pause/stop")
                self.resolvedPlaybackStatuses[bundleID] = .paused
                if self.arbitrationConfirmedSinglePlayer == bundleID { self.arbitrationConfirmedSinglePlayer = nil }
                if bundleID == PlayerProfile.appleMusic.bundleIdentifier { self.appleMusic.invalidatePlaybackStateCache() }
                if isCurrentPlayer {
                    RateSyncLog.switching.info("[Pause/Stop] current player \(bundleID, privacy: .public) paused/stopped (shouldAccept=\(shouldAccept)), invalidating in-flight track queries")
                    self.handlePlayerPauseOrStop(trackInfo, eventDate: receivedAt)
                } else {
                    self.invalidatePendingFormatWrites(reason: "player \(bundleID) paused or stopped")
                }
            } else if shouldAccept {
                if isTransientTransitionPause {
                    RateSyncLog.switching.info("[Probe] ignoring transient paused transition for \(bundleID, privacy: .public) while CoreAudio output remains active")
                }
                let multiActive = activePlayers.count > 1 || self.isMultiPlayerConflictActiveOnProcessQueue || self.arbitrationTracker.isStabilizationScheduled
                if !multiActive { self.handleTrackDidChange(trackInfo, eventDate: receivedAt) }
            } else {
                RateSyncLog.switching.info("[Takeover] \(bundleID, privacy: .public) is not outputting to controlled device \(controlledDeviceID), ignoring track change for controlled device")
            }

            self.evaluateMultiPlayerActivityInternal(controlledDeviceID: controlledDeviceID, processes: processes, activeOutputPlayers: activePlayers)
        }
    }

    func evaluateMultiPlayerActivity(fromProcessActivityChanged: Bool = false) {
        processQueue.async { [weak self] in
            guard let self, let controlledDeviceID = self.controlledOutputDevice?.id else { return }
            let processes = self.audioProcessMonitor.currentAudioProcesses()
            let activeOutputPlayers = MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(
                processes: processes, controlledDeviceID: controlledDeviceID
            )
            self.evaluateMultiPlayerActivityInternal(
                controlledDeviceID: controlledDeviceID,
                processes: processes,
                activeOutputPlayers: activeOutputPlayers,
                fromProcessActivityChanged: fromProcessActivityChanged
            )
        }
    }

    func evaluateMultiPlayerActivityInternal(
        controlledDeviceID: AudioObjectID,
        processes: [AudioProcessSnapshot],
        activeOutputPlayers: Set<String>,
        requiresLiveEvidence: Bool = false,
        fromSteadyStatePolling: Bool = false,
        fromProcessActivityChanged: Bool = false
    ) {
        let outputSnapshot = PlaybackOutputSnapshot(deviceID: controlledDeviceID, processes: processes)
        if fromProcessActivityChanged,
           arbitrationStartedOutputSnapshot == outputSnapshot,
           isArbitrationPending || arbitrationEvaluatedAt != nil || outputSnapshot.processes.isEmpty {
            return
        }

        if let op = dacSwitch {
            if dacContextIsCurrent(op, processes: processes) { return }
            cancelDACSwitch()
        }
        if activeOutputPlayers.isEmpty, dacHistory.awaitingPlaybackEcho(
            track: currentTrack, generation: currentTrackGeneration, player: Self.resolveBundleIdentifier(track: currentTrack),
            deviceUID: controlledOutputDevice?.uid, now: Date()
        ) { return }

        let evaluatedAt = Date()
        let outputPIDs = PlaybackWriteAuthorityPolicy.activeOutputPIDs(in: processes, on: controlledDeviceID)
        let outputChanged = arbitrationEvaluatedDeviceID == controlledDeviceID && arbitrationEvaluatedOutputPIDs != outputPIDs
        arbitrationStartedOutputSnapshot = outputSnapshot
        let queryGen = arbitrationTracker.beginQuery()
        let previousActivePlayers = arbitrationTracker.lastKnownActivePlayers
        let playersChanged = arbitrationTracker.updateActiveOutputPlayers(activeOutputPlayers)
        if playersChanged {
            multiPlayerStabilizationWorkItem?.cancel()
            multiPlayerStabilizationWorkItem = nil
        }

        if let current = currentTrack,
           let currentBundleID = Self.resolveBundleIdentifier(track: current),
           !activeOutputPlayers.contains(currentBundleID) {
            coreAudioController.cancelPendingDirectWrite()
            currentTrackGeneration &+= 1
            pendingCandidate = nil
        }

        guard !activeOutputPlayers.isEmpty else {
            signalProbe.invalidate(deviceID: controlledDeviceID)
            arbitrationTracker.handleEmptyProcesses()
            multiPlayerStabilizationWorkItem?.cancel()
            multiPlayerStabilizationWorkItem = nil
            isArbitrationPending = false
            arbitrationConfirmedSinglePlayer = nil
            arbitrationEvaluatedAt = nil
            resolvedPlaybackStatuses.removeAll()
            if isMultiPlayerConflictActiveOnProcessQueue { setMultiPlayerConflictActive(false) }
            return
        }

        for departedPlayer in previousActivePlayers.subtracting(activeOutputPlayers) {
            signalProbe.invalidate(bundleIdentifier: departedPlayer, deviceID: controlledDeviceID)
        }

        isArbitrationPending = true
        if playersChanged { arbitrationConfirmedSinglePlayer = nil }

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
            playerPlaybackResolver.resolvePlaybackStatus(
                for: player,
                activeProcessIDs: playerActivePIDs[player] ?? [],
                latestRecord: latestPlayerRecords[player],
                hasOtherAudioSource: hasOtherAudioSource,
                requiresLiveEvidence: requiresLiveEvidence || (outputChanged && hasOtherAudioSource),
                onTrackIdentityResolved: { identity in
                    lock.withLock { resolvedIdentities[player] = identity }
                }
            ) { status in
                lock.withLock { statuses[player] = status }
                group.leave()
            }
        }

        group.notify(queue: processQueue) { [weak self] in
            self?.completeArbitrationEvaluation(
                queryGen: queryGen, controlledDeviceID: controlledDeviceID, outputPIDs: outputPIDs,
                evaluatedAt: evaluatedAt, playerActivePIDs: playerActivePIDs, activeOutputPlayers: activeOutputPlayers,
                statuses: statuses, resolvedIdentities: resolvedIdentities, fromSteadyStatePolling: fromSteadyStatePolling
            )
        }
    }

    private func completeArbitrationEvaluation(
        queryGen: UInt64,
        controlledDeviceID: AudioObjectID,
        outputPIDs: Set<pid_t>,
        evaluatedAt: Date,
        playerActivePIDs: [String: Set<pid_t>],
        activeOutputPlayers: Set<String>,
        statuses: [String: PlayerPlaybackStatus],
        resolvedIdentities: [String: PlayerTrackIdentity],
        fromSteadyStatePolling: Bool
    ) {
        guard dacSwitch == nil else { return }
        if let cutoff = dacArbitrationCutoff, queryGen < cutoff { return }
        guard arbitrationTracker.isQueryResultValid(queryGen: queryGen) else {
            RateSyncLog.switching.info("[MultiPlayer] stale query result generation \(queryGen) vs current \(self.arbitrationTracker.queryGeneration), discarded")
            return
        }
        isArbitrationPending = false

        let currentDevice = controlledOutputDevice
        guard currentDevice?.id == controlledDeviceID else {
            RateSyncLog.switching.info("[MultiPlayer] controlled device changed during arbitration, discarded")
            return
        }
        let currentProcesses = audioProcessMonitor.currentAudioProcesses()
        guard PlaybackWriteAuthorityPolicy.activeOutputPIDs(in: currentProcesses, on: controlledDeviceID) == outputPIDs else {
            arbitrationEvaluatedAt = nil
            arbitrationConfirmedSinglePlayer = nil
            evaluateMultiPlayerActivity()
            return
        }

        let trackChangedFromDirectQuery = syncDirectTrackIdentities(
            resolvedIdentities: resolvedIdentities, statuses: statuses,
            playerActivePIDs: playerActivePIDs, evaluatedAt: evaluatedAt
        )
        var statuses = statuses
        if isProcessTapConflictProbeEnabledOnProcessQueue, activeOutputPlayers.count >= 2, let deviceUID = currentDevice?.uid {
            let probeNowUptime = ProcessInfo.processInfo.systemUptime
            for player in activeOutputPlayers where PlayerProfile.profile(for: player)?.formatDetection == .audioQueueLogs && statuses[player] == .unknown {
                let playerPIDs = playerActivePIDs[player] ?? []
                if let refined = cachedSignalRefinedStatus(for: player, deviceID: controlledDeviceID, activeProcessIDs: playerPIDs, nowUptime: probeNowUptime) {
                    statuses[player] = refined
                } else {
                    signalProbe.probeIfNeeded(
                        for: player,
                        deviceID: controlledDeviceID,
                        deviceUID: deviceUID,
                        activeProcessIDs: playerPIDs,
                        mode: .sustained
                    ) { [weak self] verdict in
                        guard verdict == .sustainedAudible else { return }
                        self?.evaluateMultiPlayerActivity()
                    }
                }
            }
        }

        arbitrationEvaluatedAt = evaluatedAt
        arbitrationEvaluatedDeviceID = controlledDeviceID
        arbitrationEvaluatedOutputPIDs = outputPIDs
        resolvedPlaybackStatuses = statuses

        let action = MultiPlayerArbitrationPolicy.evaluate(
            activeOutputPlayers: activeOutputPlayers,
            playbackStatuses: statuses,
            supportedSampleRates: currentDevice?.nominalSampleRates ?? [],
            previousWasMultiPlayer: isMultiPlayerConflictActiveOnProcessQueue
        )
        switch action {
        case .multiPlayerConflict(let targetRate, let isSupported):
            handleMultiPlayerConflictAction(
                targetRate: targetRate, isSupported: isSupported, controlledDeviceID: controlledDeviceID,
                currentDevice: currentDevice, activeOutputPlayers: activeOutputPlayers
            )
        case .singlePlayer(let bundleID, let isTransitionFromMultiPlayer):
            handleSinglePlayerAction(
                bundleID: bundleID, isTransitionFromMultiPlayer: isTransitionFromMultiPlayer,
                fromSteadyStatePolling: fromSteadyStatePolling, currentDevice: currentDevice,
                trackChangedFromDirectQuery: trackChangedFromDirectQuery
            )
        case .keepCurrent(let reason):
            arbitrationConfirmedSinglePlayer = nil
            cancelArbitrationStabilization(reason: reason)
            invalidatePendingFormatWrites(reason: "arbitration kept current format: \(reason)")
            if !reason.contains("cannot be determined"), isMultiPlayerConflictActiveOnProcessQueue {
                resetMultiPlayerConflict()
            }
            RateSyncLog.switching.info("[MultiPlayer] keepCurrent: \(reason, privacy: .public)")
        }
    }

    private func syncDirectTrackIdentities(
        resolvedIdentities: [String: PlayerTrackIdentity],
        statuses: [String: PlayerPlaybackStatus],
        playerActivePIDs: [String: Set<pid_t>],
        evaluatedAt: Date
    ) -> Set<String> {
        var changed = Set<String>()
        for (player, identity) in resolvedIdentities {
            guard statuses[player] == .playing,
                  let resolvedTitle = identity.title, !resolvedTitle.isEmpty,
                  let activePID = playerActivePIDs[player]?.sorted().first else { continue }
            guard let existingRecord = latestPlayerRecords[player] else {
                recordDirectTrackChange(for: player, title: resolvedTitle, identity: identity, activePID: activePID, evaluatedAt: evaluatedAt, replacingExistingRecord: false)
                changed.insert(player)
                continue
            }
            let knownID = confirmedPlayerTrackIdentifiers[player] ?? existingRecord.trackIdentifier
            let expected = PlayerTrackIdentity(
                playerTrackID: knownID, title: existingRecord.trackInfo.payload.title,
                artist: existingRecord.trackInfo.payload.artist, album: existingRecord.trackInfo.payload.album
            )
            if !PlayerTrackIdentity.matches(expected: expected, live: identity, sampleRateMatchMode: .ignore) {
                recordDirectTrackChange(for: player, title: resolvedTitle, identity: identity, activePID: activePID, evaluatedAt: evaluatedAt, replacingExistingRecord: true)
                changed.insert(player)
            } else if let trackID = identity.playerTrackID, knownID == nil,
                      pendingCandidate == nil, !writeConfirmationCoordinator.isCheckPending,
                      confirmedPlayerFormats[player] == nil {
                if player == PlayerProfile.appleMusic.bundleIdentifier && identity.sampleRate == nil {
                    appleMusicState.clearEvidence(minimumLogDate: .some(evaluatedAt))
                    clearLogStatsCache()
                }
                confirmedPlayerTrackIdentifiers[player] = trackID
            }
        }
        return changed
    }

    private func handleMultiPlayerConflictAction(
        targetRate: Double,
        isSupported: Bool,
        controlledDeviceID: AudioObjectID,
        currentDevice: AudioDevice?,
        activeOutputPlayers: Set<String>
    ) {
        arbitrationConfirmedSinglePlayer = nil
        coreAudioController.cancelPendingDirectWrite()
        currentTrackGeneration &+= 1
        pendingCandidate = nil

        guard isSupported else {
            RateSyncLog.switching.info("[MultiPlayer] device does not support \(targetRate, privacy: .public) Hz, keeping current format")
            cancelArbitrationStabilization(reason: "device does not support target rate")
            resetMultiPlayerConflict()
            return
        }
        if isMultiPlayerConflictActiveOnProcessQueue {
            if currentDevice?.nominalSampleRate != targetRate {
                commitMultiPlayerConflict(targetRate: targetRate, isSupportedByDevice: true, deviceID: controlledDeviceID)
            }
            return
        }
        let scheduleResult = arbitrationTracker.scheduleStabilization(targetRate: targetRate, players: activeOutputPlayers)
        guard scheduleResult.shouldSchedule else { return }
        let timerVersion = scheduleResult.version
        let workItem = DispatchWorkItem { [weak self] in
            self?.processQueue.async {
                guard let self, self.arbitrationTracker.scheduledStateVersion == timerVersion else { return }
                self.multiPlayerStabilizationWorkItem = nil
                guard let nowDeviceID = self.controlledOutputDevice?.id, nowDeviceID == controlledDeviceID else {
                    self.arbitrationTracker.cancelStabilization(reason: "controlled device changed during stabilization")
                    return
                }
                let nowActive = MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(
                    processes: self.audioProcessMonitor.currentAudioProcesses(), controlledDeviceID: nowDeviceID
                )
                let records = self.latestPlayerRecords.mapValues {
                    PlayerPlaybackRecordSnapshot(bundleIdentifier: $0.bundleIdentifier, isPlaying: $0.trackInfo.payload.isPlaying, processID: $0.processID, recordedAt: $0.recordedAt)
                }
                guard self.arbitrationTracker.canCommitStabilization(timerVersion: timerVersion, activeOutputPlayers: nowActive, records: records) else {
                    RateSyncLog.switching.info("[MultiPlayer] stabilization condition no longer met (version=\(timerVersion)), cancelling 48 kHz switch")
                    self.arbitrationTracker.cancelStabilization(reason: "condition not met at stabilization expiration")
                    return
                }
                guard self.arbitrationTracker.endStabilizationTimer(timerVersion: timerVersion) else { return }
                self.commitMultiPlayerConflict(targetRate: targetRate, isSupportedByDevice: isSupported, deviceID: nowDeviceID)
            }
        }
        multiPlayerStabilizationWorkItem = workItem
        processQueue.asyncAfter(deadline: .now() + Self.multiPlayerStabilizationDelay, execute: workItem)
    }

    private func handleSinglePlayerAction(
        bundleID: String,
        isTransitionFromMultiPlayer: Bool,
        fromSteadyStatePolling: Bool,
        currentDevice: AudioDevice?,
        trackChangedFromDirectQuery: Set<String>
    ) {
        cancelArbitrationStabilization(reason: "transition to single player \(bundleID)")
        arbitrationConfirmedSinglePlayer = bundleID

        let currentTrackBundleID = currentTrack.flatMap { Self.resolveBundleIdentifier(track: $0) }
        let latestTrackUID = latestPlayerRecords[bundleID]?.trackInfo.payload.uniqueIdentifier
        let isTrackChanged = trackChangedFromDirectQuery.contains(bundleID) || (latestTrackUID != nil && currentTrack?.id != latestTrackUID)
        let needsRecovery = isMultiPlayerConflictActiveOnProcessQueue || isTransitionFromMultiPlayer || currentTrackBundleID != bundleID || isTrackChanged

        if needsRecovery {
            resetMultiPlayerConflict()
            RateSyncLog.switching.info("[MultiPlayer] recovering single player \(bundleID, privacy: .public)")
            reevaluateSinglePlayerFormat(bundleIdentifier: bundleID)
        } else if let currentTrack, Self.resolveBundleIdentifier(track: currentTrack) == bundleID {
            if !isAppleMusicSource && formatProbeBudget.isPaused {
                let record = latestPlayerRecords[bundleID]
                let resumedAt = record?.trackInfo.payload.isPlaying == true ? record?.recordedAt : nil
                resumeFormatProbing(at: resumedAt ?? Date())
            }
            if !fromSteadyStatePolling || shouldPollCurrentTrack(currentTrack, on: currentDevice, treatingNotPlayingAsWaiting: true) {
                switchLatestSampleRate(for: currentTrack, generation: currentTrackGeneration)
            }
        }
    }

    private func recordDirectTrackChange(
        for player: String, title: String, identity: PlayerTrackIdentity,
        activePID: pid_t, evaluatedAt: Date, replacingExistingRecord: Bool
    ) {
        let info = TrackInfo(payload: TrackInfo.Payload(
            title: title, artist: identity.artist, album: identity.album,
            isPlaying: true, bundleIdentifier: player, PID: activePID
        ))
        latestPlayerRecords[player] = PlayerTrackRecord(
            trackInfo: info, bundleIdentifier: player, processID: activePID,
            recordedAt: evaluatedAt, trackIdentifier: identity.playerTrackID
        )
        if replacingExistingRecord {
            confirmedPlayerFormats.removeValue(forKey: player)
            confirmedPlayerTrackIdentifiers[player] = identity.playerTrackID
            if player == PlayerProfile.appleMusic.bundleIdentifier {
                let minLogDate: Date? = (identity.playerTrackID != nil && identity.sampleRate == nil) ? evaluatedAt : nil
                appleMusicState.clearEvidence(clearRateBoundTrack: true, resetAtmosLatches: true, minimumLogDate: .some(minLogDate))
                clearLogStatsCache()
            }
        } else if let trackID = identity.playerTrackID {
            if player == PlayerProfile.appleMusic.bundleIdentifier && identity.sampleRate == nil {
                appleMusicState.clearEvidence(minimumLogDate: .some(evaluatedAt))
                clearLogStatsCache()
            }
            confirmedPlayerTrackIdentifiers[player] = trackID
        }
        trackStartedAtByPlayer[player] = evaluatedAt
        lastTrackChangeDatesByPlayer[player] = evaluatedAt.addingTimeInterval(-0.5)
    }

    func commitMultiPlayerConflict(targetRate: Double, isSupportedByDevice: Bool, deviceID: AudioObjectID) {
        let processes = audioProcessMonitor.currentAudioProcesses()
        guard !isArbitrationPending, isPlaybackEvaluationCurrent(processes: processes, deviceID: deviceID) else { return }
        guard isSupportedByDevice, let device = controlledOutputDevice, device.id == deviceID else {
            if !isSupportedByDevice {
                RateSyncLog.switching.info("[MultiPlayer] device does not support \(targetRate, privacy: .public) Hz, keeping current format")
            }
            resetMultiPlayerConflict()
            return
        }

        let candidates = conflictPlaybackPIDs(in: processes, on: deviceID)
        guard candidates.count >= 2 else { return }
        let deadline = ProcessInfo.processInfo.systemUptime + 4.0
        let queryGeneration = arbitrationTracker.queryGeneration
        let trackGeneration = currentTrackGeneration
        let outputPIDs = PlaybackWriteAuthorityPolicy.activeOutputPIDs(in: processes, on: deviceID)
        let maxAnswerAge = PlaybackWriteAuthorityPolicy.maxLiveAnswerAge
        let isProcessTapConflictProbeEnabled = isProcessTapConflictProbeEnabledOnProcessQueue
        let deviceUID = device.uid ?? ""

        func confirm(
            _ players: [String: Set<pid_t>],
            keeping recentAnswers: [String: TimeInterval],
            keepingProbeDerived: Set<String> = []
        ) {
            let group = DispatchGroup()
            let lock = NSLock()
            var playingAnswers = recentAnswers
            var probeDerivedPlayers = keepingProbeDerived.intersection(recentAnswers.keys)
            for (bundleID, pids) in players {
                group.enter()
                playerPlaybackResolver.resolvePlaybackStatus(
                    for: bundleID, activeProcessIDs: pids, latestRecord: latestPlayerRecords[bundleID],
                    hasOtherAudioSource: true, requiresLiveEvidence: true
                ) { [weak self] status in
                    let answeredAt = ProcessInfo.processInfo.systemUptime
                    if status == .playing {
                        lock.withLock {
                            playingAnswers[bundleID] = answeredAt
                            probeDerivedPlayers.remove(bundleID)
                        }
                        group.leave()
                        return
                    }
                    guard let self,
                          status == .unknown,
                          isProcessTapConflictProbeEnabled,
                          PlayerProfile.profile(for: bundleID)?.formatDetection == .audioQueueLogs else {
                        group.leave()
                        return
                    }
                    let probeNowUptime = ProcessInfo.processInfo.systemUptime
                    let reading = self.signalProbe.cachedReading(
                        for: bundleID,
                        deviceID: deviceID,
                        activeProcessIDs: pids,
                        nowUptime: probeNowUptime
                    )
                    if let confirmedUptime = SignalProbeReadingPolicy.confirmedPlayingTimestamp(
                        for: bundleID,
                        reading: reading,
                        nowUptime: probeNowUptime
                    ) {
                        lock.withLock {
                            playingAnswers[bundleID] = confirmedUptime
                            probeDerivedPlayers.insert(bundleID)
                        }
                        group.leave()
                        return
                    }
                    self.signalProbe.probeIfNeeded(
                        for: bundleID,
                        deviceID: deviceID,
                        deviceUID: deviceUID,
                        activeProcessIDs: pids,
                        mode: .quickConfirmation
                    ) { [weak self] verdict in
                        if verdict == .sustainedAudible,
                           let refreshedReading = self?.signalProbe.cachedReading(
                               for: bundleID,
                               deviceID: deviceID,
                               activeProcessIDs: pids,
                               nowUptime: ProcessInfo.processInfo.systemUptime
                           ),
                           refreshedReading.verdict == .sustainedAudible {
                            lock.withLock {
                                playingAnswers[bundleID] = refreshedReading.observedUptime
                                probeDerivedPlayers.insert(bundleID)
                            }
                        }
                        group.leave()
                    }
                }
            }

            group.notify(queue: processQueue) { [weak self] in
                guard let self, !self.isArbitrationPending,
                      self.arbitrationTracker.isQueryResultValid(queryGen: queryGeneration),
                      self.currentTrackGeneration == trackGeneration,
                      let liveDevice = self.controlledOutputDevice,
                      liveDevice.id == deviceID, liveDevice.uid == device.uid else { return }

                let liveProcesses = self.audioProcessMonitor.currentAudioProcesses()
                guard self.conflictPlaybackPIDs(in: liveProcesses, on: deviceID) == candidates,
                      PlaybackWriteAuthorityPolicy.activeOutputPIDs(in: liveProcesses, on: deviceID) == outputPIDs,
                      self.isPlaybackEvaluationCurrent(processes: liveProcesses, deviceID: deviceID),
                      liveDevice.nominalSampleRates?.contains(targetRate) == true else {
                    self.evaluateMultiPlayerActivity()
                    return
                }

                if !self.isProcessTapConflictProbeEnabledOnProcessQueue && !probeDerivedPlayers.isEmpty {
                    for player in probeDerivedPlayers {
                        playingAnswers.removeValue(forKey: player)
                    }
                    if playingAnswers.count < 2 {
                        self.evaluateMultiPlayerActivity()
                        return
                    }
                }

                let now = ProcessInfo.processInfo.systemUptime
                guard now <= deadline else { return }
                let fresh = playingAnswers.filter { now - $0.value <= maxAnswerAge }
                if fresh.count >= 2 {
                    self.applyConfirmedMultiPlayerConflict(targetRate: targetRate, device: liveDevice)
                } else if recentAnswers.isEmpty, !fresh.isEmpty, playingAnswers.count >= 2 {
                    confirm(
                        candidates.filter { playingAnswers[$0.key] != nil && fresh[$0.key] == nil },
                        keeping: fresh,
                        keepingProbeDerived: probeDerivedPlayers
                    )
                } else {
                    RateSyncLog.switching.info("[MultiPlayer] fewer than two fresh playing answers; keeping current format")
                }
            }
        }
        confirm(candidates, keeping: [:])
    }

    private func cachedSignalRefinedStatus(
        for player: String,
        deviceID: AudioObjectID,
        activeProcessIDs: Set<pid_t>,
        nowUptime: TimeInterval
    ) -> PlayerPlaybackStatus? {
        guard PlayerProfile.profile(for: player)?.formatDetection == .audioQueueLogs,
              let verdict = signalProbe.cachedVerdict(for: player, deviceID: deviceID, activeProcessIDs: activeProcessIDs, nowUptime: nowUptime) else { return nil }
        return SignalProbeArbitrationPolicy.effectiveStatus(baseStatus: .unknown, signalVerdict: verdict)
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
        coreAudioController.cancelPendingDirectWrite()
        currentTrackGeneration &+= 1
        pendingCandidate = nil
        let rateOk = device.setNominalSampleRate(targetRate)
        let confirmedNominal = device.nominalSampleRate
        if DeviceFormatVerification.isSampleRateApplied(targetRate: targetRate, nominalRate: confirmedNominal, rateSetOk: rateOk) {
            setMultiPlayerConflictActive(true)
            arbitrationTracker.markConflictActive()
            RateSyncLog.switching.info("[MultiPlayer] 48 kHz verified and applied to device '\(device.name, privacy: .public)'")
            updateSampleRate(targetRate, bitDepth: coreAudioController.outputBitDepth(for: device) ?? previousBitDepth, runUserScript: true)
        } else {
            resetMultiPlayerConflict()
            RateSyncLog.switching.error("[MultiPlayer] Device '\(device.name, privacy: .public)' rejected 48 kHz (rateSetOk=\(rateOk), confirmedNominal=\(confirmedNominal ?? -1, privacy: .public) Hz), preserving current format")
        }
    }

    func reevaluateSinglePlayerFormat(bundleIdentifier: String) {
        guard arbitrationConfirmedSinglePlayer == bundleIdentifier,
              !isArbitrationPending,
              resolvedPlaybackStatuses[bundleIdentifier] == .playing else {
            RateSyncLog.switching.info("[MultiPlayer] refusing single-player recovery for \(bundleIdentifier, privacy: .public) without fresh playing authority")
            return
        }
        RateSyncLog.switching.info("[MultiPlayer] re-evaluating single player format for \(bundleIdentifier, privacy: .public)")
        coreAudioController.cancelPendingDirectWrite()
        currentTrackGeneration &+= 1
        pendingCandidate = nil

        let trackSnapshot: MediaTrack?
        let trackChanged: Bool
        if let record = latestPlayerRecords[bundleIdentifier] {
            let mediaTrack = MediaTrack(trackInfo: record.trackInfo)
            trackChanged = (currentTrack != mediaTrack)
            previousTrack = currentTrack
            currentTrack = mediaTrack
            trackSnapshot = mediaTrack
            updateWidgetNowPlayingIfNeeded(record.trackInfo, eventDate: record.recordedAt, reason: "now playing metadata updated on single player recovery")
        } else {
            trackChanged = false
            trackSnapshot = currentTrack
        }

        let confirmed = confirmedPlayerFormats[bundleIdentifier]
        lastTrackChangeDate = confirmed?.lastTrackChangeDate ?? lastTrackChangeDatesByPlayer[bundleIdentifier] ?? lastTrackChangeDate
        currentTrackStartedAt = confirmed?.trackStartedAt ?? trackStartedAtByPlayer[bundleIdentifier] ?? currentTrackStartedAt

        let now = Date()
        if bundleIdentifier == PlayerProfile.appleMusic.bundleIdentifier {
            appleMusic.invalidatePlaybackStateCache()
            appleMusicState.beginWaiting(at: now, resetQueryID: true, resetAtmosCompletion: false)
            currentTrackStartedAt = now
            currentTrackRequeryStartedAt = now
            let isConfirmed = trackSnapshot.map { trackFormatCache.hasConfirmedFormat(for: $0) } ?? false
            if trackChanged || !isConfirmed { appleMusicState.clearEvidence(resetAtmosLatches: true) }
            renewTimer()
            if let track = trackSnapshot {
                trackFormatCache.remove(track)
                switchLatestSampleRate(for: track, generation: currentTrackGeneration)
            }
            return
        }

        resetNonAppleMusicProbeWindow()
        currentTrackRequeryStartedAt = now
        renewTimer()
        guard let track = trackSnapshot else { return }
        trackFormatCache.remove(track)
        if PlayerProfile.profile(for: bundleIdentifier)?.formatDetection == .cogHTTP {
            switchLatestSampleRate(for: track, generation: currentTrackGeneration)
            return
        }
        if let confirmed, confirmed.track == track {
            RateSyncLog.switching.info("[MultiPlayer] restoring preserved format \(confirmed.sampleRate, privacy: .public) Hz / \(confirmed.sourceBitDepth.map { "\($0)bit" } ?? "nil", privacy: .public) for \(bundleIdentifier, privacy: .public)")
            let stat = CMPlayerStats(
                sampleRate: confirmed.sourceSampleRate ?? confirmed.sampleRate,
                bitDepth: confirmed.sourceBitDepth,
                date: confirmed.lastTrackChangeDate ?? lastTrackChangeDate ?? now
            )
            recordConfirmedMatch(
                track: track, deviceUID: confirmed.deviceUID ?? controlledOutputDevice?.uid,
                sampleRate: confirmed.sampleRate, bitDepth: confirmed.sourceBitDepth ?? confirmed.bitDepth,
                sourceSampleRate: confirmed.sourceSampleRate ?? confirmed.sampleRate,
                sourceBitDepth: nil, recordPlayerFormat: false
            )
            applyStats([stat], source: .decoderLog, expectedTrack: track, generation: currentTrackGeneration, recursion: false)
        } else {
            switchLatestSampleRate(for: track, generation: currentTrackGeneration)
        }
    }
}
