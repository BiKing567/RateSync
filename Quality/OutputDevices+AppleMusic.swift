//
//  OutputDevices+AppleMusic.swift
//  Quality
//

import Foundation
import CoreAudio
import SimplyCoreAudio
import OSLog

extension OutputDevices {
    /// Applies Apple Music's EQ preset matching the current track's genre.
    /// Apple Music-specific automation is kept in AppleMusicService.
    func applyAppleMusicEQIfNeeded() {
        processQueue.async { [weak self] in
            self?.scheduleAppleMusicEQUpdate()
        }
    }

    func scheduleAppleMusicEQUpdate() {
        let isEnabled = isAutoEQEnabledOnProcessQueue
        let isCurrentSource = isAppleMusicSource
        DispatchQueue.global(qos: .userInitiated).async { [appleMusic] in
            appleMusic.applyEQIfNeeded(isEnabled: isEnabled, isCurrentSource: isCurrentSource)
        }
    }

    func resolveAppleMusicCurrentTrackSampleRate(
        expectedTrack: MediaTrack,
        generation: UInt64,
        recursion: Bool
    ) {
        guard isExpectedTrackCurrent(expectedTrack, generation: generation) else { return }
        scheduleAppleMusicAtmosProbeIfNeeded(expectedTrack: expectedTrack, generation: generation)

        switch appleMusicState.sampleRateState {
        case .inactive:
            return
        case .querying:
            return
        case .notPlaying:
            // MediaRemote can retain the same track snapshot across pause/resume.
            // Reset the detection and query windows when playback resumes; otherwise a
            // long pause would make the first resumed query look timed out or settled.
            let resumedAt = Date()
            currentTrackStartedAt = resumedAt
            currentTrackRequeryStartedAt = resumedAt
            appleMusicState.beginWaiting(at: resumedAt, resetQueryID: false, resetAtmosCompletion: true)
        case .resolved(let sampleRate):
            let now = Date()
            guard AppleMusicCurrentTrackRatePolicy.shouldRevalidate(
                lastQueriedAt: appleMusicState.lastQueriedAt,
                now: now,
                trackStartedAt: currentTrackRequeryStartedAt ?? currentTrackStartedAt,
                isTrackLocked: trackFormatCache.hasConfirmedFormat(for: expectedTrack)
            ) else {
                applyAppleMusicCurrentTrackSampleRate(
                    sampleRate,
                    expectedTrack: expectedTrack,
                    generation: generation,
                    recursion: recursion
                )
                return
            }

            // A quick first answer can be a transient 44.1 kHz value while
            // Music finishes loading a 96/192 kHz track. Start a fresh bounded
            // query window for the same track instead of reusing that answer.
            RateSyncLog.switching.info(
                "[AM CurrentTrackRate] revalidating settled track after \(AppleMusicCurrentTrackRatePolicy.revalidationInterval, privacy: .public)s"
            )
            appleMusicState.sampleRateState = .waiting
            appleMusicState.waitStartedAt = now
        case .fallbackToLogs:
            fallbackAppleMusicToPreservedRateOrLogs(
                expectedTrack: expectedTrack,
                generation: generation,
                recursion: recursion
            )
            return
        case .waiting:
            break
        }

        let startedAt = appleMusicState.waitStartedAt ?? Date()
        appleMusicState.waitStartedAt = startedAt
        let elapsed = Date().timeIntervalSince(startedAt)
        if elapsed >= AppleMusicSampleRatePolicy.maximumWait {
            logAppleMusicSampleRateDecision(
                track: expectedTrack,
                elapsed: elapsed,
                result: "missing value",
                fallback: appleMusicState.lastKnownSampleRate == nil
                    ? "timeout"
                    : "timeout_preserveCurrentTrack"
            )
            fallbackAppleMusicToPreservedRateOrLogs(
                expectedTrack: expectedTrack,
                generation: generation,
                recursion: true
            )
            return
        }

        appleMusicState.queryID &+= 1
        let queryID = appleMusicState.queryID
        appleMusicState.sampleRateState = .querying
        appleMusicState.lastQueriedAt = Date()
        let remaining = max(0, AppleMusicSampleRatePolicy.maximumWait - elapsed)
        processQueue.asyncAfter(deadline: .now() + remaining) { [weak self] in
            guard let self,
                  self.appleMusicState.isCurrentQuery(queryID),
                  self.isExpectedTrackCurrent(expectedTrack, generation: generation),
                  case .querying = self.appleMusicState.sampleRateState else { return }
            let timeoutElapsed = Date().timeIntervalSince(startedAt)
            self.logAppleMusicSampleRateDecision(
                track: expectedTrack,
                elapsed: timeoutElapsed,
                result: "AppleScript request timed out",
                fallback: self.appleMusicState.lastKnownSampleRate == nil
                    ? "timeout"
                    : "timeout_preserveCurrentTrack"
            )
            self.fallbackAppleMusicToPreservedRateOrLogs(
                expectedTrack: expectedTrack,
                generation: generation,
                recursion: true
            )
        }
        let finishQuery: (AppleMusicSampleRateQueryResult, AppleMusicService.PlaybackState?) -> Void = { [weak self] result, state in
            guard let self else { return }
            guard self.appleMusicState.isCurrentQuery(queryID) else { return }
            guard self.isExpectedTrackCurrent(expectedTrack, generation: generation) else {
                RateSyncLog.switching.info("[AM CurrentTrackRate] stale AppleScript result discarded")
                if case .querying = self.appleMusicState.sampleRateState {
                    if let lastKnown = self.appleMusicState.lastKnownSampleRate {
                        self.appleMusicState.sampleRateState = .resolved(lastKnown)
                    } else {
                        self.appleMusicState.sampleRateState = .waiting
                    }
                }
                return
            }
            guard case .querying = self.appleMusicState.sampleRateState else { return }

            let elapsed = Date().timeIntervalSince(startedAt)
            let resolution = elapsed >= AppleMusicSampleRatePolicy.maximumWait
                ? AppleMusicSampleRateResolution.fallbackToLogs
                : AppleMusicSampleRatePolicy.resolution(for: result, elapsed: elapsed)
            self.logAppleMusicSampleRateDecision(
                track: expectedTrack,
                elapsed: elapsed,
                result: result.logLabel,
                fallback: resolution == .fallbackToLogs
                    ? (elapsed >= AppleMusicSampleRatePolicy.maximumWait || result == .missingValue ? "timeout" : "unavailable")
                    : nil
            )

            switch resolution {
            case .apply(let sampleRate):
                guard self.matchesExpectedTrackMetadata(expectedTrack: expectedTrack, liveState: state) else {
                    RateSyncLog.switching.info("[AM CurrentTrackRate] AppleScript returned metadata for a different track, retrying shortly")
                    if case .retry(let delay) = AppleMusicSampleRatePolicy.resolution(for: .missingValue, elapsed: elapsed) {
                        self.scheduleAppleMusicRateRetry(
                            after: delay,
                            expectedTrack: expectedTrack,
                            generation: generation,
                            queryID: queryID
                        )
                    } else {
                        self.fallbackAppleMusicToPreservedRateOrLogs(
                            expectedTrack: expectedTrack,
                            generation: generation,
                            recursion: true
                        )
                    }
                    return
                }
                self.appleMusicState.rateBoundTrack = AppleMusicSessionState.RateBoundTrack(
                    generation: generation,
                    trackIdentifier: state?.trackIdentifier,
                    sampleRate: sampleRate
                )
                if let trackID = state?.trackIdentifier {
                    self.confirmedPlayerTrackIdentifiers[PlayerProfile.appleMusic.bundleIdentifier] = trackID
                }
                self.applyAppleMusicCurrentTrackSampleRate(
                    sampleRate,
                    expectedTrack: expectedTrack,
                    generation: generation,
                    recursion: recursion
                )
            case .retry(let delay):
                self.scheduleAppleMusicRateRetry(
                    after: delay,
                    expectedTrack: expectedTrack,
                    generation: generation,
                    queryID: queryID
                )
            case .fallbackToLogs:
                self.fallbackAppleMusicToPreservedRateOrLogs(
                    expectedTrack: expectedTrack,
                    generation: generation,
                    recursion: true
                )
            case .noPlayback:
                self.appleMusicState.rateBoundTrack = nil
                self.appleMusicState.sampleRateState = .notPlaying
                self.appleMusicState.waitStartedAt = nil
                self.scheduleAppleMusicResumeCheck(
                    expectedTrack: expectedTrack,
                    generation: generation
                )
            }
        }
        if queryInitialDACRate(track: expectedTrack, generation: generation, finish: finishQuery) { return }
        appleMusic.fetchCurrentTrackState { [weak self] result, state in
            self?.processQueue.async { finishQuery(result, state) }
        }
    }

    private func matchesExpectedTrackMetadata(
        expectedTrack: MediaTrack,
        liveState state: AppleMusicService.PlaybackState?
    ) -> Bool {
        guard let state, state.title != nil || state.artist != nil || state.album != nil else {
            return true
        }
        let expectedIdentity = PlayerTrackIdentity(
            title: expectedTrack.title,
            artist: expectedTrack.artist,
            album: expectedTrack.album
        )
        let liveIdentity = PlayerTrackIdentity(
            playerTrackID: state.trackIdentifier,
            title: state.title,
            artist: state.artist,
            album: state.album
        )
        return PlayerTrackIdentity.matches(
            expected: expectedIdentity,
            live: liveIdentity,
            sampleRateMatchMode: .ignore
        )
    }

    private func scheduleAppleMusicRateRetry(
        after delay: TimeInterval,
        expectedTrack: MediaTrack,
        generation: UInt64,
        queryID: UInt64
    ) {
        appleMusicState.sampleRateState = .waiting
        processQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self,
                  self.appleMusicState.isCurrentQuery(queryID),
                  self.isExpectedTrackCurrent(expectedTrack, generation: generation) else { return }
            self.switchLatestSampleRate(for: expectedTrack, recursion: true, generation: generation)
        }
    }

    private func fallbackAppleMusicToPreservedRateOrLogs(
        expectedTrack: MediaTrack,
        generation: UInt64,
        recursion: Bool
    ) {
        guard !preserveAppleMusicCurrentTrackRateOrFallback(
            expectedTrack: expectedTrack,
            generation: generation,
            recursion: recursion
        ) else {
            return
        }
        appleMusicState.sampleRateState = .fallbackToLogs
        runAppleMusicLogFallback(
            expectedTrack: expectedTrack,
            generation: generation,
            recursion: recursion
        )
    }

    func scheduleAppleMusicResumeCheck(
        expectedTrack: MediaTrack,
        generation: UInt64
    ) {
        guard isExpectedTrackCurrent(expectedTrack, generation: generation),
              appleMusicState.resumeRetryWorkItem == nil,
              let delay = AppleMusicPlaybackRecoveryPolicy.retryDelay(
                  hasCurrentTrack: true,
                  isTrackLocked: trackFormatCache.hasConfirmedFormat(for: expectedTrack),
                  attempts: appleMusicState.resumeCheckAttempts
              ) else {
            return
        }
        appleMusicState.resumeCheckAttempts += 1

        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.appleMusicState.resumeRetryWorkItem = nil
            guard self.isExpectedTrackCurrent(expectedTrack, generation: generation),
                  case .notPlaying = self.appleMusicState.sampleRateState else {
                return
            }
            self.switchLatestSampleRate(
                for: expectedTrack,
                recursion: true,
                generation: generation
            )
        }
        appleMusicState.resumeRetryWorkItem = workItem
        processQueue.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    func applyAppleMusicCurrentTrackSampleRate(
        _ sampleRate: Double,
        expectedTrack: MediaTrack,
        generation: UInt64,
        recursion: Bool
    ) {
        guard isExpectedTrackCurrent(expectedTrack, generation: generation) else { return }

        let effectiveRate = AppleMusicFormatPolicy.effectiveSampleRate(
            scriptRate: sampleRate,
            decoderEvidence: appleMusicState.decoderFormatEvidence,
            formatEvidence: appleMusicState.formatEvidence,
            trackStartedAt: currentTrackStartedAt,
            expectedTrackID: expectedTrack.id,
            expectedTrackTitle: expectedTrack.title,
            decoderToleranceThreshold: lastTrackChangeDate
        ) ?? sampleRate

        if effectiveRate.isFinite,
           effectiveRate > 0,
           effectiveRate <= RateSwitchingPolicy.maxPlausibleSampleRate {
            appleMusicState.lastKnownSampleRate = effectiveRate
        }

        // A later AppleScript or decoder answer for the same track is new evidence, not
        // jitter from another track. Drop the old same-track lock so the
        // normal stability gate can confirm and apply the corrected rate.
        if let cachedSampleRate = trackFormatCache.lockedFormat(for: expectedTrack)?.sampleRate,
           cachedSampleRate != effectiveRate {
            trackFormatCache.clearLock(for: expectedTrack)
            pendingCandidate = nil
            RateSyncLog.switching.info(
                "[AM CurrentTrackRate] replacing stale same-track rate \(cachedSampleRate, privacy: .public) with \(effectiveRate, privacy: .public)"
            )
        }
        if let matched = trackFormatCache.confirmedMatch(for: expectedTrack),
           matched.sourceSampleRate != effectiveRate,
           matched.sampleRate != effectiveRate {
            trackFormatCache.removeConfirmedMatch(for: expectedTrack)
        }
        let atmosphere = appleMusicState.formatEvidence.flatMap { stat -> CMPlayerStats? in
            guard AppleMusicFormatPolicy.canOverrideConfirmedTrackRate(
                formatEvidence: stat,
                expectedTrackID: expectedTrack.id,
                expectedTrackTitle: expectedTrack.title,
                trackStartedAt: currentTrackStartedAt
            ) else {
                return nil
            }
            return stat
        }
        let action = AppleMusicCurrentTrackRatePolicy.action(
            hasCurrentTrackRate: effectiveRate.isFinite && effectiveRate > 0,
            hasPriorityEvidence: atmosphere != nil,
            atmosProbeCompleted: appleMusicState.atmosProbeCompletedGeneration == generation
        )

        switch action {
        case .applyPriorityFormat:
            guard let atmosphere else { return }
            applyStats(
                [atmosphere],
                source: .appleMusicFormatLog,
                expectedTrack: expectedTrack,
                generation: generation,
                recursion: recursion
            )
            return
        case .waitForAtmosProbe:
            appleMusicState.sampleRateState = .resolved(effectiveRate)
            return
        case .fallbackToLogs:
            appleMusicState.sampleRateState = .fallbackToLogs
            runAppleMusicLogFallback(
                expectedTrack: expectedTrack,
                generation: generation,
                recursion: true
            )
            return
        case .applyCurrentTrackRate:
            break
        }

        appleMusicState.sampleRateState = .resolved(effectiveRate)
        let atmosProbeStatus = appleMusicState.atmosProbeCompletedGeneration == generation ? "complete" : "pending"
        let bitDepthEvidence = AppleMusicFormatPolicy.bitDepthEvidence(
            formatEvidence: appleMusicState.formatEvidence,
            decoderEvidence: appleMusicState.decoderFormatEvidence,
            targetSampleRate: effectiveRate,
            expectedTrackID: expectedTrack.id,
            expectedTrackTitle: expectedTrack.title
        )
        RateSyncLog.switching.info("[AM RateDecision] source=AppleScript/Decoder action=evaluateRate sampleRate=\(effectiveRate, privacy: .public) bitDepth=\(bitDepthEvidence.map { "\($0)bit" } ?? "nil", privacy: .public) atmosProbe=\(atmosProbeStatus, privacy: .public)")

        let stat = CMPlayerStats.sampleRateOnly(
            sampleRate: effectiveRate,
            bitDepth: bitDepthEvidence
        )
        applyStats(
            [stat],
            source: .appleMusicCurrentTrack,
            expectedTrack: expectedTrack,
            generation: generation,
            recursion: recursion
        )
        scheduleAppleMusicEQUpdate()
    }

    /// Keep a valid same-track AppleScript result authoritative when a later
    /// revalidation times out. Log fallback remains available for tracks for
    /// which AppleScript never supplied a usable current-track rate.
    @discardableResult
    func preserveAppleMusicCurrentTrackRateOrFallback(
        expectedTrack: MediaTrack,
        generation: UInt64,
        recursion: Bool
    ) -> Bool {
        let hasKnownCurrentTrackRate = appleMusicState.lastKnownSampleRate != nil
        guard AppleMusicCurrentTrackRatePolicy.shouldPreserveCurrentTrackRateOnFallback(
                  hasKnownCurrentTrackRate: hasKnownCurrentTrackRate
              ),
              let sampleRate = appleMusicState.lastKnownSampleRate else {
            return false
        }

        appleMusicState.sampleRateState = .resolved(sampleRate)
        RateSyncLog.switching.info(
            "[AM CurrentTrackRate] revalidation fallback preserved last AppleScript rate \(sampleRate, privacy: .public)"
        )
        applyAppleMusicCurrentTrackSampleRate(
            sampleRate,
            expectedTrack: expectedTrack,
            generation: generation,
            recursion: recursion
        )
        return true
    }

    func runAppleMusicLogFallback(
        expectedTrack: MediaTrack,
        generation: UInt64,
        recursion: Bool
    ) {
        guard isExpectedTrackCurrent(expectedTrack, generation: generation) else { return }
        runLogChain(expectedTrack: expectedTrack, generation: generation, recursion: recursion)
        scheduleAppleMusicRecoveryProbeIfNeeded(expectedTrack: expectedTrack, generation: generation)
    }

    func scheduleAppleMusicRecoveryProbeIfNeeded(expectedTrack: MediaTrack, generation: UInt64) {
        guard AppleMusicCurrentTrackRatePolicy.shouldScheduleRecoveryProbe(
            state: appleMusicState.sampleRateState,
            hasKnownCurrentTrackRate: appleMusicState.lastKnownSampleRate != nil,
            attempts: appleMusicState.recoveryAttempts
        ) else { return }
        guard appleMusicState.recoveryWorkItem == nil else { return }

        let attempts = appleMusicState.recoveryAttempts + 1
        appleMusicState.recoveryAttempts = attempts
        let delay = AppleMusicCurrentTrackRatePolicy.recoveryProbeInterval
        RateSyncLog.switching.info("[AM RecoveryProbe] scheduling recovery attempt \(attempts, privacy: .public)/\(AppleMusicCurrentTrackRatePolicy.maxRecoveryAttempts, privacy: .public) in \(delay, privacy: .public)s")

        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.appleMusicState.recoveryWorkItem = nil
            guard self.isExpectedTrackCurrent(expectedTrack, generation: generation),
                  self.isAppleMusicSource,
                  case .fallbackToLogs = self.appleMusicState.sampleRateState,
                  self.appleMusicState.lastKnownSampleRate == nil else { return }

            RateSyncLog.switching.info("[AM RecoveryProbe] attempting to recover primary AppleScript source (attempt \(attempts, privacy: .public))")
            self.appleMusicState.beginWaiting(at: Date(), resetQueryID: false, resetAtmosCompletion: false)
            self.resolveAppleMusicCurrentTrackSampleRate(
                expectedTrack: expectedTrack,
                generation: generation,
                recursion: true
            )
        }
        appleMusicState.recoveryWorkItem = workItem
        processQueue.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    func scheduleAppleMusicAtmosProbeIfNeeded(expectedTrack: MediaTrack, generation: UInt64) {
        guard osLogAccessLock.withLock({ isOSLogAvailableOnProcessQueue }) else {
            appleMusicState.markAtmosProbeCompleted(generation: generation)
            return
        }
        guard AppleMusicFormatProbePolicy.shouldSchedule(
            generation: generation,
            scheduledGeneration: appleMusicState.atmosProbeScheduledGeneration,
            completedGeneration: appleMusicState.atmosProbeCompletedGeneration,
            lastCompletedAt: appleMusicState.atmosProbeLastCompletedAt,
            now: Date(),
            trackStartedAt: currentTrackRequeryStartedAt ?? currentTrackStartedAt,
            sampleRateState: appleMusicState.sampleRateState
        ) else { return }
        appleMusicState.atmosProbeScheduledGeneration = generation
        let logThreshold = appleMusicState.effectiveLogThreshold(lastTrackChangeDate: lastTrackChangeDate, recursion: false)
        let trackID = expectedTrack.id ?? "unknown"
        let probeStartedAt = appleMusicState.waitStartedAt ?? Date()

        appleMusicAtmosProbeQueue.async { [weak self] in
            guard let self else { return }
            let stats = self.cachedAppleMusicStats(
                process: PlayerProfile.appleMusic.processName,
                generation: generation
            ).filter { stat in
                guard let logThreshold else { return true }
                return stat.date >= logThreshold
            }

            self.processQueue.async { [weak self] in
                guard let self else { return }
                guard self.isExpectedTrackCurrent(expectedTrack, generation: generation),
                      self.isAppleMusicSource else { return }
                self.rememberAppleMusicFormat(from: stats, for: expectedTrack)
                self.rememberAppleMusicDecoderFormat(from: stats, for: expectedTrack)
                if let preferredFormat = self.appleMusicState.formatEvidence,
                   preferredFormat.isPriorityAppleMusicFormat {
                    let isMismatched = preferredFormat.isMismatched(trackID: expectedTrack.id, title: expectedTrack.title)
                    if isMismatched || (self.currentTrackStartedAt.map { preferredFormat.date < $0 } == true && !preferredFormat.isAttributed(trackID: expectedTrack.id, title: expectedTrack.title)) {
                        self.appleMusicState.formatEvidence = nil
                    } else {
                        let canOverrideConfirmed = AppleMusicFormatPolicy.canOverrideConfirmedTrackRate(
                            formatEvidence: preferredFormat,
                            expectedTrackID: expectedTrack.id,
                            expectedTrackTitle: expectedTrack.title,
                            trackStartedAt: self.currentTrackStartedAt
                        )
                        let canUseUnattributedFallback = (self.appleMusicState.sampleRateState == .fallbackToLogs)
                            && (self.appleMusicState.lastKnownSampleRate == nil)
                            && !isMismatched
                        if canOverrideConfirmed || canUseUnattributedFallback {
                            self.appleMusicState.markAtmosProbeCompleted(generation: generation)
                            guard self.appleMusicState.sampleRateState != .notPlaying else { return }

                            let elapsed = Date().timeIntervalSince(probeStartedAt)
                            let evidenceType = preferredFormat.isDolbyAtmos ? "DolbyAtmos" : "spatialAudio"
                            RateSyncLog.switching.info("[AM AtmosEvidence] track=\(trackID, privacy: .public) source=AppleMusicLog type=\(evidenceType, privacy: .public) sampleRate=\(preferredFormat.sampleRate, privacy: .public) elapsed=\(elapsed, privacy: .public)s")
                            self.applyStats(
                                [preferredFormat],
                                source: .appleMusicFormatLog,
                                expectedTrack: expectedTrack,
                                generation: generation,
                                recursion: false
                            )
                            return
                        }
                    }
                }

                let elapsed = Date().timeIntervalSince(probeStartedAt)
                guard self.appleMusicState.sampleRateState != .notPlaying else {
                    self.appleMusicState.markAtmosProbeCompleted(generation: generation)
                    return
                }

                if let retryDelay = AppleMusicFormatProbePolicy.retryDelay(
                    after: elapsed,
                    hasPriorityEvidence: false
                ) {
                    RateSyncLog.switching.info("[AM AtmosEvidence] track=\(trackID, privacy: .public) found=false elapsed=\(elapsed, privacy: .public)s retryIn=\(retryDelay, privacy: .public)s")
                    self.processQueue.asyncAfter(deadline: .now() + retryDelay) { [weak self] in
                        guard let self,
                              self.isExpectedTrackCurrent(expectedTrack, generation: generation),
                              self.appleMusicState.atmosProbeScheduledGeneration == generation else { return }
                        self.appleMusicState.atmosProbeScheduledGeneration = nil
                        self.scheduleAppleMusicAtmosProbeIfNeeded(
                            expectedTrack: expectedTrack,
                            generation: generation
                        )
                    }
                    return
                }

                self.appleMusicState.markAtmosProbeCompleted(generation: generation)
                RateSyncLog.switching.info("[AM AtmosEvidence] track=\(trackID, privacy: .public) found=false elapsed=\(elapsed, privacy: .public)s fallback=AppleScript")
                if case .resolved(let sampleRate) = self.appleMusicState.sampleRateState {
                    self.applyAppleMusicCurrentTrackSampleRate(
                        sampleRate,
                        expectedTrack: expectedTrack,
                        generation: generation,
                        recursion: true
                    )
                }
            }
        }
    }

    func logAppleMusicSampleRateDecision(
        track: MediaTrack,
        elapsed: TimeInterval,
        result: String,
        fallback: String?
    ) {
        let fallbackDescription = fallback ?? "none"
        RateSyncLog.switching.info("[AM CurrentTrackRate] track=\(track.id ?? "unknown", privacy: .public) source=AppleScript elapsed=\(elapsed, privacy: .public)s result=\(result, privacy: .public) fallback=\(fallbackDescription, privacy: .public)")
    }

    func rememberAppleMusicFormat(from stats: [CMPlayerStats], for track: MediaTrack? = nil) {
        let targetTrack = track ?? currentTrack
        if let existing = appleMusicState.formatEvidence,
           existing.isMismatched(trackID: targetTrack?.id, title: targetTrack?.title) {
            appleMusicState.formatEvidence = nil
        }
        let trackStartedAt = currentTrackStartedAt
        let validStats = stats.filter { stat in
            guard stat.isAppleMusicFormat else { return false }
            switch stat.attribution(trackID: targetTrack?.id, title: targetTrack?.title) {
            case .mismatched:
                return false
            case .matched:
                return true
            case .unattributed:
                guard let trackStartedAt else { return true }
                return stat.date >= trackStartedAt
            }
        }
        let incoming = validStats.first(where: { $0.isPriorityAppleMusicFormat && $0.isAttributed(trackID: targetTrack?.id, title: targetTrack?.title) })
            ?? validStats.max(by: { lhs, rhs in
                if lhs.date != rhs.date {
                    return lhs.date < rhs.date
                }
                return !lhs.isPriorityAppleMusicFormat && rhs.isPriorityAppleMusicFormat
            })
        guard let incoming else {
            return
        }
        let existing = appleMusicState.formatEvidence
        guard AppleMusicFormatPolicy.shouldReplaceCachedFormat(
            currentIsPriorityFormat: existing?.isPriorityAppleMusicFormat == true,
            incomingIsPriorityFormat: incoming.isPriorityAppleMusicFormat,
            currentIsAttributedToTrack: existing?.isAttributed(trackID: targetTrack?.id, title: targetTrack?.title) == true,
            incomingIsNewer: existing.map { incoming.date > $0.date } ?? true
        ) else {
            return
        }
        appleMusicState.formatEvidence = incoming
    }

    func rememberAppleMusicDecoderFormat(from stats: [CMPlayerStats], for track: MediaTrack? = nil) {
        let targetTrack = track ?? currentTrack
        if let existing = appleMusicState.decoderFormatEvidence,
           existing.isMismatched(trackID: targetTrack?.id, title: targetTrack?.title) {
            appleMusicState.decoderFormatEvidence = nil
        }
        let minDate = appleMusicState.effectiveLogThreshold(lastTrackChangeDate: lastTrackChangeDate, recursion: false) ?? currentTrackStartedAt
        guard let incoming = stats
            .filter({ stat in
                guard !stat.isAppleMusicFormat && stat.bitDepth != nil else { return false }
                guard !stat.isMismatched(trackID: targetTrack?.id, title: targetTrack?.title) else { return false }
                if let minDate {
                    return stat.date >= minDate
                }
                return true
            })
            .max(by: { $0.date < $1.date }) else {
            return
        }
        if let existing = appleMusicState.decoderFormatEvidence,
           incoming.date < existing.date {
            return
        }
        appleMusicState.decoderFormatEvidence = incoming
    }

    func cachedAppleMusicStats(process: String, generation: UInt64? = nil) -> [CMPlayerStats] {
        let key = LogStatsCachePolicy.appleMusicCacheKey(process: process)
        return fetchCachedLogStats(
            key: key,
            generation: generation ?? currentTrackGeneration
        ) {
            self.getAllStats(
                process: process,
                parser: CMPlayerParser.parseAppleMusicConsoleLogs,
                durationSeconds: AppleMusicFormatParser.logWindowSeconds
            )
        }
    }

    func effectiveAppleMusicLogThreshold(recursion: Bool) -> Date? {
        appleMusicState.effectiveLogThreshold(lastTrackChangeDate: lastTrackChangeDate, recursion: recursion)
    }

    func cancelAppleMusicProbeTimersAndInvalidateQuery(resetAtmosLatches: Bool = false) {
        appleMusicState.cancelTimersAndInvalidateQuery(resetAtmosLatches: resetAtmosLatches)
    }

    func resetAppleMusicAtmosProbeLatches() {
        appleMusicState.resetAtmosProbeLatches()
    }

    func resetAppleMusicFormatEvidence(
        clearRateBoundTrack: Bool = false,
        clearDecoderEvidence: Bool = true,
        resetAtmosLatches: Bool = false,
        minimumLogDate: Date?? = nil
    ) {
        appleMusicState.clearEvidence(
            clearRateBoundTrack: clearRateBoundTrack,
            clearDecoderEvidence: clearDecoderEvidence,
            resetAtmosLatches: resetAtmosLatches,
            minimumLogDate: minimumLogDate
        )
    }

    func handleDiscoveredAppleMusicTrackIdentifier(_ trackID: String, expectedTrack: MediaTrack?) {
        let appleMusicBundleID = PlayerProfile.appleMusic.bundleIdentifier
        let now = Date()
        invalidatePendingFormatWrites(
            reason: "Apple Music track ID discovered (\(trackID)) without live sample rate; re-collecting evidence"
        )
        if let existingRecord = latestPlayerRecords[appleMusicBundleID],
           existingRecord.trackIdentifier == nil {
            latestPlayerRecords[appleMusicBundleID] = PlayerTrackRecord(
                trackInfo: existingRecord.trackInfo,
                bundleIdentifier: existingRecord.bundleIdentifier,
                processID: existingRecord.processID,
                recordedAt: existingRecord.recordedAt,
                trackIdentifier: trackID
            )
        }
        confirmedPlayerTrackIdentifiers[appleMusicBundleID] = trackID
        confirmedPlayerFormats.removeValue(forKey: appleMusicBundleID)
        if let track = expectedTrack ?? currentTrack {
            trackFormatCache.remove(track)
        }
        appleMusic.invalidatePlaybackStateCache()
        let keepAttributedFormatEvidence = appleMusicState.formatEvidence.map {
            $0.isAttributed(trackID: trackID, title: expectedTrack?.title)
        } == true
        let keepAttributedDecoderEvidence = appleMusicState.decoderFormatEvidence.map {
            $0.isAttributed(trackID: trackID, title: expectedTrack?.title)
        } == true
        if keepAttributedFormatEvidence, let evidence = appleMusicState.formatEvidence {
            appleMusicState.rateBoundTrack = AppleMusicSessionState.RateBoundTrack(
                generation: currentTrackGeneration,
                trackIdentifier: trackID,
                sampleRate: evidence.sampleRate
            )
            appleMusicState.minimumLogDate = nil
            RateSyncLog.switching.info(
                "[AM TrackID] discovered trackID=\(trackID, privacy: .public) matching attributed format log (\(evidence.sampleRate, privacy: .public) Hz); preserving evidence"
            )
        } else {
            appleMusicState.cancelTimersAndInvalidateQuery(resetAtmosLatches: true)
            appleMusicState.clearEvidence(
                clearRateBoundTrack: true,
                clearDecoderEvidence: !keepAttributedDecoderEvidence,
                minimumLogDate: .some(now)
            )
            currentTrackStartedAt = now
            currentTrackRequeryStartedAt = now
            lastTrackChangeDate = now
            trackStartedAtByPlayer[appleMusicBundleID] = now
            lastTrackChangeDatesByPlayer[appleMusicBundleID] = now
            appleMusicState.beginWaiting(at: now, resetQueryID: false, resetAtmosCompletion: false)
            clearLogStatsCache()

            RateSyncLog.switching.info(
                "[AM TrackID] discovered trackID=\(trackID, privacy: .public) without live sample rate; discarding prior candidate and re-querying"
            )
        }
        guard isAppleMusicSource, let track = currentTrack else { return }
        switchLatestSampleRate(for: track, generation: currentTrackGeneration)
    }

}
