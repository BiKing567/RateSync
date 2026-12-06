//
//  OutputDevices+AudioLogs.swift
//  Quality
//

import Foundation
import CoreAudio
import SimplyCoreAudio
import OSLog

extension OutputDevices {
    func canQueryOSLog() -> Bool {
        osLogAccessLock.withLock {
            SystemAccessPolicy.shouldQueryOSLog(
                isOSLogAvailable: isOSLogAvailableOnProcessQueue,
                consecutiveStoreFailures: consecutiveOSLogFailures
            )
        }
    }

    private func recordOSLogQuerySuccess() {
        osLogAccessLock.withLock {
            consecutiveOSLogFailures = 0
        }
    }

    private func recordOSLogQueryFailure() {
        let result = osLogAccessLock.withLock { () -> (latchedUnavailable: Bool, failures: Int) in
            consecutiveOSLogFailures += 1
            let canContinue = SystemAccessPolicy.shouldQueryOSLog(
                isOSLogAvailable: isOSLogAvailableOnProcessQueue,
                consecutiveStoreFailures: consecutiveOSLogFailures
            )
            if !canContinue && isOSLogAvailableOnProcessQueue {
                isOSLogAvailableOnProcessQueue = false
                return (true, consecutiveOSLogFailures)
            }
            return (false, consecutiveOSLogFailures)
        }
        if result.latchedUnavailable {
            RateSyncLog.switching.info("[SystemAccess] OSLog store unavailable after \(result.failures, privacy: .public) consecutive failures; switching to limited mode")
            syncOSLogAvailableOnMain(false)
        }
    }

    func getAllStats(process: String = PlayerProfile.appleMusic.processName,
                     parser: ([SimpleConsole]) -> [CMPlayerStats] = CMPlayerParser.parseCoreAudioConsoleLogs,
                     durationSeconds: TimeInterval = 5.0) -> [CMPlayerStats] {
        guard canQueryOSLog() else { return [] }

        var allStats = [CMPlayerStats]()

        do {
            let entryTypes: [EntryType] = process == PlayerProfile.appleMusic.processName
                ? [.coreAudio, .appleMusic]
                : [.coreAudio]
            let logs = try Console.getRecentEntries(types: entryTypes, process: process, durationSeconds: durationSeconds)
            recordOSLogQuerySuccess()
            allStats.append(contentsOf: parser(logs))
            let statsSummary = allStats.map { "\($0.sampleRate)Hz/\($0.bitDepth.map { "\($0)bit" } ?? "nil")" }.joined(separator: ", ")
            RateSyncLog.switching.info("[getAllStats] count=\(allStats.count, privacy: .public) [\(statsSummary, privacy: .public)]")
        }
        catch {
            recordOSLogQueryFailure()
            RateSyncLog.switching.info("[getAllStats, error] \(String(describing: error), privacy: .public)")
        }

        return allStats
    }

    func recordMediaRemoteBitDepthEvidence(_ validDepth: Int?, at date: Date) {
        guard let validDepth else { return }
        let probeEvidence = TrackFormatResolutionPolicy.BitDepthEvidence(
            bitDepth: validDepth,
            source: .mediaRemoteReport,
            date: date
        )
        if TrackFormatResolutionPolicy.shouldPreferBitDepthEvidence(
            probeEvidence,
            over: cachedBitDepthEvidence
        ) {
            cachedBitDepthEvidence = probeEvidence
        }
    }

    func applyMediaRemoteProbe(
        sampleRate: Double?,
        reportedBitDepth: Int?,
        expectedTrack: MediaTrack?,
        generation: UInt64,
        recursion: Bool
    ) {
        let now = Date()
        let validRate = TrackFormatResolutionPolicy.validSampleRate(sampleRate)
        if let validRate {
            cachedMediaRemoteSampleRate = validRate
        }
        let validDepth = TrackFormatResolutionPolicy.validBitDepth(reportedBitDepth)
        recordMediaRemoteBitDepthEvidence(validDepth, at: now)
        let effectiveRate = validRate ?? cachedMediaRemoteSampleRate
        let targetTrack = expectedTrack ?? currentTrack
        let bundleID = Self.resolveBundleIdentifier(track: targetTrack)
        let presetRate = Self.presetSampleRate(for: bundleID)

        if let effectiveRate,
           validDepth != nil || !isBitDepthDetectionEnabledOnProcessQueue || presetRate == nil {
            let effectiveDepth = validDepth ?? (isBitDepthDetectionEnabledOnProcessQueue ? cachedBitDepthEvidence?.bitDepth : nil)
            let stat = CMPlayerStats(sampleRate: effectiveRate, bitDepth: effectiveDepth, date: now)
            RateSyncLog.switching.info("[MRProbe] direct audio format: \(effectiveRate) Hz, \(effectiveDepth ?? -1) bit")
            applyStats([stat], source: .mediaRemoteProbe, expectedTrack: expectedTrack, generation: generation, recursion: recursion)
            return
        }

        runLogChain(
            probeSampleRate: effectiveRate,
            probeBitDepth: validDepth,
            expectedTrack: expectedTrack,
            generation: generation,
            recursion: recursion
        )
    }

    /// Log-based rate resolution plus preset/MediaRemote field merging, run after the
    /// MediaRemote probe reported partial/no format data (or was skipped).
    func runLogChain(
        probeSampleRate: Double? = nil,
        probeBitDepth: Int? = nil,
        expectedTrack: MediaTrack?,
        generation: UInt64,
        recursion: Bool
    ) {
        guard dacSwitch == nil, !coreAudioController.isDirectWritePending else { return }
        guard isExpectedTrackCurrent(expectedTrack, generation: generation) else { return }
        let targetTrack = expectedTrack ?? currentTrack

        if isAppleMusicSource {
            runAppleMusicLogChain(
                targetTrack: targetTrack,
                expectedTrack: expectedTrack,
                generation: generation,
                recursion: recursion
            )
        } else {
            runNonAppleMusicLogChain(
                probeSampleRate: probeSampleRate,
                probeBitDepth: probeBitDepth,
                targetTrack: targetTrack,
                expectedTrack: expectedTrack,
                generation: generation,
                recursion: recursion
            )
        }
    }

    private func runNonAppleMusicLogChain(
        probeSampleRate: Double?,
        probeBitDepth: Int?,
        targetTrack: MediaTrack?,
        expectedTrack: MediaTrack?,
        generation: UInt64,
        recursion: Bool
    ) {
        let now = Date()
        let bundleID = Self.resolveBundleIdentifier(track: targetTrack)
        let presetRate = Self.presetSampleRate(for: bundleID)
        let validProbeDepth = TrackFormatResolutionPolicy.validBitDepth(probeBitDepth)
        let hasVerifiedMediaRemoteBitDepth = validProbeDepth != nil
            || cachedBitDepthEvidence?.source == .mediaRemoteReport
        let osLogAvailable = osLogAccessLock.withLock { isOSLogAvailableOnProcessQueue }
        let shouldQueryLogs = osLogAvailable && formatProbeBudget.shouldProbeLogs(
            hasPresetSampleRate: presetRate != nil,
            hasMediaRemoteBitDepth: hasVerifiedMediaRemoteBitDepth,
            enableBitDepthDetection: isBitDepthDetectionEnabledOnProcessQueue,
            now: now
        )
        let rawLogStats: [CMPlayerStats]
        if shouldQueryLogs {
            rawLogStats = statsFromLogs(for: targetTrack, recursion: recursion)
            if presetRate != nil {
                let foundBitDepth = rawLogStats.contains { TrackFormatResolutionPolicy.validBitDepth($0.bitDepth) != nil }
                formatProbeBudget.recordLogAttempt(foundBitDepth: foundBitDepth, now: now)
            }
        } else {
            rawLogStats = []
        }

        let aqSource = audioQueueSource(for: rawLogStats)
        let resolution = TrackFormatResolutionPolicy.resolveNonAppleMusic(
            mediaRemoteSampleRate: probeSampleRate,
            mediaRemoteBitDepth: probeBitDepth,
            logStats: rawLogStats,
            cachedSampleRate: cachedMediaRemoteSampleRate,
            cachedBitDepthEvidence: cachedBitDepthEvidence,
            presetSampleRate: presetRate,
            audioQueueSource: aqSource,
            defaultLogSource: aqSource,
            enableBitDepthDetection: isBitDepthDetectionEnabledOnProcessQueue,
            now: now
        )
        if let resolvedEvidence = resolution.resolvedBitDepthEvidence,
           TrackFormatResolutionPolicy.shouldPreferBitDepthEvidence(resolvedEvidence, over: cachedBitDepthEvidence) {
            cachedBitDepthEvidence = resolvedEvidence
        }
        if let first = resolution.stats.first, let bundleID, presetRate != nil {
            RateSyncLog.switching.info("[PresetMerge] \(bundleID, privacy: .public) -> \(first.sampleRate, privacy: .public) Hz, \(first.bitDepth ?? -1, privacy: .public) bit")
        }
        var statsToApply = resolution.stats
        if statsToApply.isEmpty,
           let bID = bundleID,
           let confirmed = confirmedPlayerFormats[bID],
           confirmed.track == targetTrack {
            let fallbackStat = CMPlayerStats(
                sampleRate: confirmed.sourceSampleRate ?? confirmed.sampleRate,
                bitDepth: confirmed.sourceBitDepth,
                date: confirmed.lastTrackChangeDate ?? lastTrackChangeDate ?? now
            )
            statsToApply = [fallbackStat]
            RateSyncLog.switching.info("[RetryFallback] using confirmed format \(confirmed.sampleRate, privacy: .public) Hz for \(bID, privacy: .public)")
        }
        applyStats(
            statsToApply,
            source: resolution.stats.isEmpty && !statsToApply.isEmpty ? .decoderLog : resolution.source,
            expectedTrack: expectedTrack,
            generation: generation,
            recursion: recursion
        )
    }

    private func runAppleMusicLogChain(
        targetTrack: MediaTrack?,
        expectedTrack: MediaTrack?,
        generation: UInt64,
        recursion: Bool
    ) {
        let rawLogStats = statsFromLogs(for: targetTrack, recursion: recursion)
        let toleranceThreshold = appleMusicState.effectiveLogThreshold(
            lastTrackChangeDate: lastTrackChangeDate,
            recursion: recursion
        )
        let logStats = AppleMusicFormatPolicy.filterFallbackLogs(
            rawLogStats,
            expectedTrackID: targetTrack?.id,
            expectedTrackTitle: targetTrack?.title,
            trackStartedAt: currentTrackStartedAt,
            toleranceThreshold: toleranceThreshold
        )
        rememberAppleMusicFormat(from: logStats, for: targetTrack)
        rememberAppleMusicDecoderFormat(from: logStats, for: targetTrack)
        if let preferredFallback = AppleMusicFormatPolicy.preferredFallbackEvidence(
            formatEvidence: appleMusicState.formatEvidence,
            decoderEvidence: appleMusicState.decoderFormatEvidence,
            expectedTrackID: targetTrack?.id,
            expectedTrackTitle: targetTrack?.title,
            trackStartedAt: currentTrackStartedAt,
            decoderToleranceThreshold: toleranceThreshold
        ) {
            applyStats(
                [preferredFallback.stat],
                source: preferredFallback.source,
                expectedTrack: expectedTrack,
                generation: generation,
                recursion: recursion
            )
            return
        }
        let source: RateSource = logStats.first?.isAppleMusicFormat == true ? .appleMusicFormatLog : .decoderLog
        applyStats(logStats, source: source, expectedTrack: expectedTrack, generation: generation, recursion: recursion)
    }

    /// Classifies an AudioQueue log result for the gate.
    ///
    /// A line written BEFORE the current track change describes the previous
    /// track. Recursive retries widen the staleness filter by 1.5s, so such a
    /// line does reach applyStats - deliberately, because on a slow first
    /// write it is the only available data. It is still real data, but it is
    /// not trustworthy enough to apply immediately: the fast AudioQueue gate
    /// would lock in the OLD track's rate before the new line lands. Those
    /// results fall back to the conservative gate, which confirms long enough
    /// for the new track's own line to be written.
    func audioQueueSource(for stats: [CMPlayerStats]) -> RateSource {
        guard let lastTrackChangeDate, let newest = stats.map(\.date).max() else {
            return .audioQueueLog
        }
        if newest < lastTrackChangeDate {
            RateSyncLog.switching.info("[Gate] AudioQueue log predates track change, using conservative gate")
            return .staleAudioQueueLog
        }
        return .audioQueueLog
    }

    /// Best-effort preset sample rates for apps that expose no sample rate
    /// anywhere (no Now Playing audio format keys, no parseable decoder logs,
    /// no AppleScript access). Verified facts only:
    /// - Spotify streams (lossy or the 2025 CD-lossless "HD" tier) are 44.1 kHz.
    /// Extend this table per app after measuring its actual behaviour.
    static func presetSampleRate(for bundleIdentifier: String?) -> Double? {
        guard let bundleIdentifier else { return nil }
        return PlayerProfile.profile(for: bundleIdentifier)?.fallbackSampleRate
    }

    /// Log-based fallback chain, per source process:
    /// - Any other process (e.g. "NeteaseMusic"): AudioQueue "New output"
    ///   entries, which report the decoded sample rate for players that
    ///   render through AudioQueue without resampling.
    func statsFromLogs(for track: MediaTrack? = nil, recursion: Bool) -> [CMPlayerStats] {
        guard let processName = Self.resolveProcessName(track: track ?? currentTrack) else {
            RateSyncLog.switching.info("cannot resolve source process name, skipping log chain")
            return []
        }
        let isMusicProcess = (processName == PlayerProfile.appleMusic.processName)

        var allStats: [CMPlayerStats]
        if isMusicProcess {
            guard isAppleMusicSource else { return [] }
            // P2: recursive retries widen the tolerance window. Apple Music decoder logs can be
            // written more than 0.5s before the MediaRemote event (e.g. delayed UI state updates);
            // a strict filter would permanently discard them and, if the AppleScript fallback
            // also fails, the switch would be lost.
            let threshold = appleMusicState.effectiveLogThreshold(
                lastTrackChangeDate: lastTrackChangeDate,
                recursion: recursion
            )
            allStats = self.cachedAppleMusicStats(process: processName)
            if let threshold {
                allStats = allStats.filter { $0.date >= threshold }
            }
        } else {
            RateSyncLog.switching.info("log chain for process \(processName) via AudioQueue parser")
            // AudioQueue session pairing boundary must remain strictly consistent across retries.
            // Widening the boundary for retries would pull in previous-track converter logs (e.g. t - 0.8s)
            // that erroneously suppress the new track's hardware output logs (t), causing wrong switches.
            let bundleID = Self.resolveBundleIdentifier(track: track ?? currentTrack)
            let playerBoundary = bundleID.flatMap { self.lastTrackChangeDatesByPlayer[$0] }
            let aqBoundary = playerBoundary ?? lastTrackChangeDate
            allStats = self.cachedAudioQueueStats(process: processName, since: aqBoundary)
            if let aqBoundary {
                allStats = allStats.filter { $0.date >= aqBoundary }
            }
        }
        return allStats
    }

    func cachedAudioQueueStats(process: String, since: Date? = nil) -> [CMPlayerStats] {
        let key = LogStatsCachePolicy.audioQueueCacheKey(
            process: process,
            generation: currentTrackGeneration,
            since: since
        )
        return fetchCachedLogStats(key: key, generation: currentTrackGeneration) {
            self.getAllStats(
                process: process,
                parser: { CMPlayerParser.parseAudioQueueConsoleLogs($0, since: since) },
                durationSeconds: 60
            )
        }
    }

    /// Applies the best matching device format for the given stats, and
    /// schedules one retry when nothing usable was found yet.
    func applyStats(
        _ allStats: [CMPlayerStats],
        source: RateSource = .decoderLog,
        expectedTrack: MediaTrack?,
        generation: UInt64,
        recursion: Bool
    ) {
        guard dacSwitch == nil, !coreAudioController.isDirectWritePending else { return }
        guard !isMultiPlayerConflictActiveOnProcessQueue && !arbitrationTracker.isStabilizationScheduled else {
            RateSyncLog.switching.info("[MultiPlayer] active conflict or stabilization scheduled, skipping applyStats")
            return
        }
        guard isExpectedTrackCurrent(expectedTrack, generation: generation) else { return }
        let policy = RateSwitchingPolicy.gatePolicy(for: source)
        guard let defaultDevice = self.controlledOutputDevice else { return }
        let defaultDeviceID = defaultDevice.id

        let processes = self.audioProcessMonitor.currentAudioProcesses()
        let activePlayers = MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(
            processes: processes,
            controlledDeviceID: defaultDeviceID
        )

        let targetTrack = expectedTrack ?? currentTrack
        let targetBundleID = targetTrack.flatMap { Self.resolveBundleIdentifier(track: $0) }

        guard let bundleID = targetBundleID,
              self.canWriteFormatForPlayer(
                bundleID, activePlayers: activePlayers, processes: processes, deviceID: defaultDeviceID
              ) else {
            RateSyncLog.switching.info("[applyStats] no confirmed playback source for device \(defaultDeviceID), skipping format write")
            return
        }

        if let first = allStats.first,
           let supported = coreAudioController.supportedSampleRates(for: defaultDevice),
           // Reject implausible rates before they can reach CoreAudio:
           // 0 Hz / negative rates would select the LOWEST supported rate
           // and absurd rates the highest, silently forcing the device to
           // an extreme format. A rejected stat falls through so the single
           // non-recursive retry below can still pick up a later valid reading.
           first.sampleRate.isFinite,
           first.sampleRate > 0,
           first.sampleRate <= RateSwitchingPolicy.maxPlausibleSampleRate {
            writeConfirmationCoordinator.invalidateIfCandidateChanged(
                generation: generation,
                sampleRate: first.sampleRate,
                bitDepth: first.bitDepth
            )
            let sampleRate = Float64(first.sampleRate)
            let physicalFormat = coreAudioController.outputStreamPhysicalFormat(for: defaultDevice)
            let currentOutputBitDepth = physicalFormat
                .map { Int($0.mBitsPerChannel) }
                .flatMap { $0 > 0 ? $0 : nil }
            // This is only a selector hint; the final 24-bit fallback must never count as evidence
            // for changing bit depth when the source did not report one.
            let selectionHintBitDepth = first.bitDepth ?? currentOutputBitDepth ?? previousBitDepth ?? 24
            // Clamp instead of truncating, and clamp before use:
            // Int32(truncatingIfNeeded:) silently turns an absurd depth
            // into a bogus but plausible-looking value.
            let bitDepth = Int32(clamping: min(max(selectionHintBitDepth, 1), RateSwitchingPolicy.maxPlausibleBitDepth))
            let hasOtherAudioSource = processes.contains {
                $0.isRunningOutput && $0.outputDeviceIDs.contains(defaultDeviceID) && $0.bundleIdentifier != bundleID
            }

            guard evaluateStabilityGate(
                sampleRate: sampleRate,
                device: defaultDevice,
                targetTrack: targetTrack,
                expectedTrack: expectedTrack,
                targetBundleID: bundleID,
                source: source,
                policy: policy,
                activePlayersCount: activePlayers.count,
                hasOtherAudioSource: hasOtherAudioSource,
                generation: generation
            ) else {
                return
            }
            pendingCandidate = nil

            guard let formats = getFormats(device: defaultDevice, supportedRates: supported) else { return }
            let availableDepthsAtTargetRate = formats
                .filter { $0.mSampleRate == sampleRate }
                .map { Int($0.mBitsPerChannel) }
                .sorted()
            let availableDepthsDescription = availableDepthsAtTargetRate.isEmpty
                ? "none"
                : availableDepthsAtTargetRate.map { "\($0)bit" }.joined(separator: ", ")

            RateSyncLog.switching.info(
                "[FormatSelector] source=\(source, privacy: .public) sourceRate=\(sampleRate, privacy: .public) Hz sourceDepth=\(first.bitDepth.map { "\($0)bit" } ?? "nil", privacy: .public) deviceDepth=\(currentOutputBitDepth.map { "\($0)bit" } ?? "nil", privacy: .public) hintDepth=\(bitDepth, privacy: .public) bit availableAtRate=[\(availableDepthsDescription, privacy: .public)]"
            )

            let suitableFormat = AudioFormatSelector.nearestFormat(
                sampleRate: sampleRate,
                bitDepth: bitDepth,
                supportedSampleRates: supported,
                formats: formats,
                preferSampleRateMultiples: isSampleRateMultiplesPreferredOnProcessQueue,
                preferredChannels: physicalFormat?.mChannelsPerFrame
            )
            RateSyncLog.switching.info("NEAREST FORMAT \(suitableFormat.map { "\($0.mSampleRate)Hz/\($0.mBitsPerChannel)bit" } ?? "none", privacy: .public)")

            if let suitableFormat {
                if tryReuseSameTrackLock(
                    suitableFormat: suitableFormat,
                    sourceFormat: first,
                    sampleRate: sampleRate,
                    device: defaultDevice,
                    currentOutputBitDepth: currentOutputBitDepth
                ) {
                    return
                }
                dispatchFormatWrite(
                    suitableFormat: suitableFormat,
                    sourceFormat: first,
                    source: source,
                    sampleRate: sampleRate,
                    device: defaultDevice,
                    deviceID: defaultDeviceID,
                    currentOutputBitDepth: currentOutputBitDepth,
                    targetTrack: targetTrack,
                    bundleID: bundleID,
                    activePlayersCount: activePlayers.count,
                    hasOtherAudioSource: hasOtherAudioSource,
                    generation: generation
                )
            }
            return
        }

        // Console logs may not contain the new track's format yet right after a track change.
        // Retry once shortly instead of waiting for the slower fallback timer.
        if !recursion {
            processQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self,
                      self.isExpectedTrackCurrent(expectedTrack, generation: generation) else { return }
                self.switchLatestSampleRate(for: expectedTrack, recursion: true, generation: generation)
            }
        }
    }

    private func evaluateStabilityGate(
        sampleRate: Float64,
        device: AudioDevice,
        targetTrack: MediaTrack?,
        expectedTrack: MediaTrack?,
        targetBundleID: String,
        source: RateSource,
        policy: RateGatePolicy,
        activePlayersCount: Int,
        hasOtherAudioSource: Bool,
        generation: UInt64
    ) -> Bool {
        let sinceTrackChange = lastTrackChangeDate.map { Date().timeIntervalSince($0) } ?? .infinity
        let rateDiffersFromDevice = device.nominalSampleRate != sampleRate
        let fastGate = DACSwitchPolicy.allowsFastGate(
            enabled: isPauseBeforeSwitchEnabledOnProcessQueue,
            initialSoloSwitch: activePlayersCount == 1 && !hasOtherAudioSource
                && lastDACPauseGeneration != generation
                && targetTrack.flatMap { trackFormatCache.lockedFormat(for: $0) } == nil,
            player: targetBundleID,
            source: source,
            rate: sampleRate
        )
        guard rateDiffersFromDevice && !fastGate else { return true }

        let alreadyConfirmedForTrack = currentTrack.map {
            trackFormatCache.confirmedMatch(for: $0)?.sourceSampleRate == sampleRate
        } ?? false
        guard !alreadyConfirmedForTrack else { return true }

        let now = Date()
        let candidate = RateGateDecisionPolicy.updateCandidate(
            current: pendingCandidate,
            rate: sampleRate,
            generation: generation,
            now: now
        )
        pendingCandidate = candidate

        let isLocked = currentTrack.map { isTrackLockedOnDevice($0, device: device) } ?? false
        let requiredPersistence = RateGateDecisionPolicy.requiredPersistence(isLocked: isLocked, policy: policy)
        let boundarySatisfied = RateGateDecisionPolicy.isBoundarySatisfied(sinceTrackChange: sinceTrackChange, policy: policy)
        let stabilitySatisfied = RateGateDecisionPolicy.isStabilitySatisfied(
            candidateFirstSeen: candidate.firstSeen,
            now: now,
            requiredPersistence: requiredPersistence
        )
        guard !(boundarySatisfied && stabilitySatisfied) else {
            RateSyncLog.switching.info("[Gate] candidate \(sampleRate, privacy: .public) Hz confirmed stable, applying")
            return true
        }

        let persistenceElapsed = now.timeIntervalSince(candidate.firstSeen)
        if !boundarySatisfied && !stabilitySatisfied {
            RateSyncLog.switching.info("[Gate] candidate \(sampleRate, privacy: .public) Hz inside boundary (\(String(format: "%.1f", sinceTrackChange), privacy: .public)/\(String(format: "%.1f", policy.boundary), privacy: .public)s) and awaiting stability (\(String(format: "%.1f", persistenceElapsed), privacy: .public)/\(String(format: "%.1f", requiredPersistence), privacy: .public)s), re-evaluating in 0.5s")
        } else if !boundarySatisfied {
            RateSyncLog.switching.info("[Gate] candidate \(sampleRate, privacy: .public) != device \(device.nominalSampleRate ?? -1, privacy: .public) Hz inside boundary window (\(String(format: "%.1f", sinceTrackChange), privacy: .public)/\(String(format: "%.1f", policy.boundary), privacy: .public)s), re-evaluating in 0.5s")
        } else {
            RateSyncLog.switching.info("[Gate] candidate \(sampleRate, privacy: .public) Hz awaiting stability (\(String(format: "%.1f", persistenceElapsed), privacy: .public)/\(String(format: "%.1f", requiredPersistence), privacy: .public)s), re-evaluating in 0.5s")
        }
        processQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self,
                  self.isExpectedTrackCurrent(expectedTrack, generation: generation) else { return }
            self.switchLatestSampleRate(for: expectedTrack, recursion: true, generation: generation)
        }
        return false
    }

    private func tryReuseSameTrackLock(
        suitableFormat: AudioStreamBasicDescription,
        sourceFormat: CMPlayerStats,
        sampleRate: Float64,
        device: AudioDevice,
        currentOutputBitDepth: Int?
    ) -> Bool {
        // Same-track lock: once a sample rate has been applied for the current
        // track, never switch again within the same song unless the output
        // device itself changed, the parsed sample rate differs from the
        // applied one, or bit depth changed in bit-depth mode.
        guard let currentTrack,
              let locked = trackFormatCache.lockedFormat(for: currentTrack),
              isTrackLockedOnDevice(currentTrack, device: device),
              locked.sampleRate == suitableFormat.mSampleRate else {
            return false
        }

        let bitDepthChanged = RateSwitchingPolicy.shouldApplyBitDepthChange(
            isEnabled: isBitDepthDetectionEnabledOnProcessQueue,
            reportedBitDepth: sourceFormat.bitDepth,
            currentBitDepth: currentOutputBitDepth ?? locked.bitDepth,
            selectedBitDepth: Int(suitableFormat.mBitsPerChannel)
        )
        guard !bitDepthChanged else {
            RateSyncLog.switching.info("same track, bit depth changed, re-applying format")
            return false
        }

        let resolvedDepth = currentOutputBitDepth ?? locked.bitDepth
        trackFormatCache.recordConfirmedMatch(
            currentTrack,
            deviceUID: device.uid,
            sampleRate: locked.sampleRate,
            bitDepth: resolvedDepth,
            sourceSampleRate: sampleRate,
            protecting: currentTrack
        )
        if let reportedBitDepth = sourceFormat.bitDepth {
            trackFormatCache.recordLockedResult(
                currentTrack,
                deviceUID: device.uid,
                sampleRate: locked.sampleRate,
                bitDepth: resolvedDepth,
                sourceSampleRate: sampleRate,
                protecting: currentTrack
            )
            if let bundleID = Self.resolveBundleIdentifier(track: currentTrack) {
                recordConfirmedPlayerFormat(
                    bundleIdentifier: bundleID,
                    sampleRate: locked.sampleRate,
                    bitDepth: resolvedDepth,
                    track: currentTrack,
                    sourceSampleRate: sampleRate,
                    sourceBitDepth: reportedBitDepth,
                    deviceUID: device.uid
                )
            }
        }
        cancelRetryTimer()
        RateSyncLog.switching.info("same track, sample rate already applied, skip")
        return true
    }

    private func resolveAppleMusicWriteIdentity(
        source: RateSource,
        format: CMPlayerStats,
        expectedTrack: MediaTrack?,
        bundleID: String,
        generation: UInt64
    ) -> (sampleRateMatchMode: SampleRateMatchMode, expectedTrackIdentifier: String?) {
        let sampleRateMatchMode: SampleRateMatchMode
        if bundleID == PlayerProfile.appleMusic.bundleIdentifier {
            sampleRateMatchMode = AppleMusicFormatPolicy.sampleRateMatchMode(
                for: source,
                format: format,
                expectedTrackID: expectedTrack?.id,
                expectedTrackTitle: expectedTrack?.title
            )
        } else {
            sampleRateMatchMode = .ignore
        }
        let expectedTrackIdentifier: String?
        if sampleRateMatchMode != .ignore,
           let bound = appleMusicState.rateBoundTrack,
           bound.generation == generation,
           bound.sampleRate == format.sampleRate {
            expectedTrackIdentifier = bound.trackIdentifier
                ?? confirmedPlayerTrackIdentifiers[bundleID]
                ?? latestPlayerRecords[bundleID]?.trackIdentifier
        } else {
            expectedTrackIdentifier = confirmedPlayerTrackIdentifiers[bundleID]
                ?? latestPlayerRecords[bundleID]?.trackIdentifier
        }
        return (sampleRateMatchMode, expectedTrackIdentifier)
    }

    private func dispatchFormatWrite(
        suitableFormat: AudioStreamBasicDescription,
        sourceFormat: CMPlayerStats,
        source: RateSource,
        sampleRate: Float64,
        device: AudioDevice,
        deviceID: AudioObjectID,
        currentOutputBitDepth: Int?,
        targetTrack: MediaTrack?,
        bundleID: String,
        activePlayersCount: Int,
        hasOtherAudioSource: Bool,
        generation: UInt64
    ) {
        let currentDeviceSampleRate = device.nominalSampleRate ?? previousSampleRate
        let sampleRateChanged = suitableFormat.mSampleRate != currentDeviceSampleRate
        let bitDepthChanged = RateSwitchingPolicy.shouldApplyBitDepthChange(
            isEnabled: isBitDepthDetectionEnabledOnProcessQueue,
            reportedBitDepth: sourceFormat.bitDepth,
            currentBitDepth: currentOutputBitDepth ?? previousBitDepth,
            selectedBitDepth: Int(suitableFormat.mBitsPerChannel)
        )
        let formatChanged = sampleRateChanged || bitDepthChanged

        let appliedBitDepth = DeviceFormatVerification.resolveAppliedBitDepth(
            isBitDepthDetectionEnabled: isBitDepthDetectionEnabledOnProcessQueue,
            sourceReportedBitDepth: sourceFormat.bitDepth,
            targetBitDepth: suitableFormat.mBitsPerChannel,
            readBackBitDepth: currentOutputBitDepth,
            currentOutputBitDepth: currentOutputBitDepth,
            previousBitDepth: previousBitDepth
        )

        // An equal-rate result is a NO-OP (device already correct).
        // Leave `locked` uncached and record `confirmedMatch` separately so
        // steady-state polling stops after the settling window without triggering
        // the slow override tier on stale initial reads.
        let mode = DACSwitchPolicy.mode(
            enabled: isPauseBeforeSwitchEnabledOnProcessQueue,
            formatChanged: formatChanged,
            player: bundleID
        )
        if mode == .unchanged {
            if let currentTrack {
                let matchedRate = currentDeviceSampleRate ?? suitableFormat.mSampleRate
                trackFormatCache.recordConfirmedMatch(
                    currentTrack,
                    deviceUID: device.uid,
                    sampleRate: matchedRate,
                    bitDepth: appliedBitDepth,
                    sourceSampleRate: sampleRate,
                    protecting: currentTrack
                )
                if let currentBundleID = Self.resolveBundleIdentifier(track: currentTrack) {
                    recordConfirmedPlayerFormat(
                        bundleIdentifier: currentBundleID,
                        sampleRate: matchedRate,
                        bitDepth: appliedBitDepth,
                        track: currentTrack,
                        sourceSampleRate: sampleRate,
                        sourceBitDepth: sourceFormat.bitDepth,
                        deviceUID: device.uid
                    )
                }
            }
            RateSyncLog.switching.info("already at target format target=\(suitableFormat.mSampleRate, privacy: .public)Hz/\(suitableFormat.mBitsPerChannel, privacy: .public)bit (device at \(currentDeviceSampleRate ?? -1, privacy: .public)Hz/\(appliedBitDepth ?? -1, privacy: .public)bit), nothing to apply (left uncached)")
            return
        }

        let identity = resolveAppleMusicWriteIdentity(
            source: source,
            format: sourceFormat,
            expectedTrack: targetTrack,
            bundleID: bundleID,
            generation: generation
        )
        let directWrite: () -> Void = { [weak self] in
            self?.applyConfirmedFormat(
                suitableFormat,
                to: device,
                sourceRate: sampleRate,
                sourceBitDepth: sourceFormat.bitDepth,
                expectedTrack: targetTrack,
                generation: generation
            )
        }
        let confirmWrite: (@escaping () -> Void) -> Void = { [weak self] writeAction in
            self?.confirmPlaybackBeforeFormatWrite(
                bundleID: bundleID,
                deviceID: deviceID,
                expectedTrack: targetTrack,
                generation: generation,
                sourceFormat: sourceFormat,
                expectedTrackIdentifier: identity.expectedTrackIdentifier,
                sampleRateMatchMode: identity.sampleRateMatchMode,
                write: writeAction
            )
        }

        if mode == .pause,
           activePlayersCount == 1,
           !hasOtherAudioSource,
           let uid = device.uid,
           let track = targetTrack {
            let change = DeviceFormatChange(
                device: device,
                format: suitableFormat,
                writesBitDepth: isBitDepthDetectionEnabledOnProcessQueue && sourceFormat.bitDepth != nil
            )
            let token = DACSwitchToken(
                track: track,
                generation: generation,
                player: bundleID,
                deviceUID: uid,
                sampleRate: suitableFormat.mSampleRate,
                bitDepth: change.writesBitDepth ? Int(suitableFormat.mBitsPerChannel) : nil
            )
            if dacHistory.canBegin(token, formatAlreadyApplied: change.isApplied()) {
                let scriptRate: Double? = (source == .appleMusicCurrentTrack ? sampleRate : nil)
                let beginPauseSwitch: () -> Void = { [weak self] in
                    guard let self else { return }
                    self.beginDACSwitch(
                        token,
                        change: change,
                        scriptRate: scriptRate,
                        expectedTrackIdentifier: identity.expectedTrackIdentifier,
                        sampleRateMatchMode: identity.sampleRateMatchMode,
                        onSkippedToDirectFallback: directWrite
                    ) { [weak self] success in
                        self?.recordFormatWrite(
                            success,
                            change: change,
                            sourceRate: sampleRate,
                            sourceBitDepth: sourceFormat.bitDepth,
                            currentOutputBitDepth: currentOutputBitDepth,
                            generation: generation
                        )
                    }
                }
                if authorizingDACProbe != nil {
                    beginPauseSwitch()
                } else {
                    confirmWrite(beginPauseSwitch)
                }
            } else if change.isApplied() {
                recordFormatWrite(
                    true,
                    change: change,
                    sourceRate: sampleRate,
                    sourceBitDepth: sourceFormat.bitDepth,
                    currentOutputBitDepth: currentOutputBitDepth,
                    generation: generation
                )
            } else {
                confirmWrite(directWrite)
            }
        } else {
            confirmWrite(directWrite)
        }
    }


    func confirmPlaybackBeforeFormatWrite(
        bundleID: String,
        deviceID: AudioObjectID,
        expectedTrack: MediaTrack?,
        generation: UInt64,
        sourceFormat: CMPlayerStats,
        expectedTrackIdentifier: String? = nil,
        sampleRateMatchMode: SampleRateMatchMode = .ignore,
        write: @escaping () -> Void
    ) {
        let request = PlaybackWriteConfirmationCoordinator.Request(
            bundleID: bundleID,
            deviceID: deviceID,
            generation: generation,
            sourceSampleRate: sourceFormat.sampleRate,
            sourceBitDepth: sourceFormat.bitDepth,
            expectedTrackIdentifier: expectedTrackIdentifier,
            sampleRateMatchMode: Self.coordinatorRateMatchMode(sampleRateMatchMode),
            maxLiveAnswerAge: PlaybackWriteAuthorityPolicy.maxLiveAnswerAge,
            timeout: 2
        )
        let environment = PlaybackWriteConfirmationCoordinator.Environment(
            now: { ProcessInfo.processInfo.systemUptime },
            dispatchToQueue: { [weak self] work in
                self?.processQueue.async(execute: work)
            },
            scheduleAfter: { [weak self] delay, work in
                self?.processQueue.asyncAfter(deadline: .now() + delay, execute: work)
            },
            currentProcesses: { [weak self] in
                guard let self else { return [] }
                return Self.coordinatorProcessSnapshots(self.audioProcessMonitor.currentAudioProcesses())
            },
            registeredActivePlayers: { snapshots, deviceID in
                MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(
                    processes: Self.audioProcessSnapshots(snapshots),
                    controlledDeviceID: deviceID
                )
            },
            activeOutputPIDs: { snapshots, deviceID in
                PlaybackWriteAuthorityPolicy.activeOutputPIDs(
                    in: Self.audioProcessSnapshots(snapshots),
                    on: deviceID
                )
            },
            canWriteFormatForPlayer: { [weak self] player, activePlayers, snapshots, deviceID in
                guard let self else { return false }
                return self.canWriteFormatForPlayer(
                    player,
                    activePlayers: activePlayers,
                    processes: Self.audioProcessSnapshots(snapshots),
                    deviceID: deviceID
                )
            },
            currentQueryGeneration: { [weak self] in
                self?.arbitrationTracker.queryGeneration ?? 0
            },
            isQueryResultValid: { [weak self] queryGeneration in
                self?.arbitrationTracker.isQueryResultValid(queryGen: queryGeneration) ?? false
            },
            isExpectedTrackCurrent: { [weak self] in
                self?.isExpectedTrackCurrent(expectedTrack, generation: generation) ?? false
            },
            controlledDeviceID: { [weak self] in
                self?.controlledOutputDevice?.id
            },
            resolvePlaybackStatus: { [weak self] player, activeProcessIDs, hasOtherAudioSource, completion in
                guard let self else {
                    completion(.unknown)
                    return
                }
                self.playerPlaybackResolver.resolvePlaybackStatus(
                    for: player,
                    activeProcessIDs: activeProcessIDs,
                    latestRecord: self.latestPlayerRecords[player],
                    hasOtherAudioSource: hasOtherAudioSource,
                    requiresLiveEvidence: true
                ) { status in
                    completion(Self.coordinatorPlaybackStatus(status))
                }
            },
            resolveDirectTrackPlaybackStatus: { [weak self] player, activeProcessIDs, expectedTrackID, expectedSampleRate, matchMode, onDiscovered, completion in
                guard let self else {
                    completion(.unknown)
                    return
                }
                self.playerPlaybackResolver.resolveDirectTrackPlaybackStatus(
                    for: player,
                    activeProcessIDs: activeProcessIDs,
                    latestRecord: self.latestPlayerRecords[player],
                    expectedTrackIdentifier: expectedTrackID,
                    expectedSampleRate: expectedSampleRate,
                    sampleRateMatchMode: Self.sampleRateMatchMode(matchMode),
                    onDiscoveredAppleMusicTrackIdentifier: onDiscovered
                ) { status in
                    completion(Self.coordinatorPlaybackStatus(status))
                }
            },
            onAuthorized: write,
            onDiscoveredTrackIdentifier: { [weak self] discoveredTrackID in
                self?.handleDiscoveredAppleMusicTrackIdentifier(discoveredTrackID, expectedTrack: expectedTrack)
            },
            onRejected: { [weak self] rejectedBundleID, targetStatus, hasOtherAudioSource in
                guard let self else { return }
                self.resolvedPlaybackStatuses[rejectedBundleID] = Self.playerPlaybackStatus(targetStatus)
                self.arbitrationConfirmedSinglePlayer = nil
                self.arbitrationEvaluatedAt = nil
                self.invalidatePendingFormatWrites(
                    reason: "single-player playback could not be verified before \(hasOtherAudioSource ? "mixed-output" : "single-player") format write"
                )
            }
        )
        writeConfirmationCoordinator.confirm(request, environment: environment)
    }

    private static func coordinatorProcessSnapshots(
        _ processes: [AudioProcessSnapshot]
    ) -> [PlaybackWriteConfirmationCoordinator.ProcessSnapshot] {
        processes.map {
            PlaybackWriteConfirmationCoordinator.ProcessSnapshot(
                pid: $0.pid,
                bundleIdentifier: $0.bundleIdentifier,
                isRunningOutput: $0.isRunningOutput,
                outputDeviceIDs: $0.outputDeviceIDs
            )
        }
    }

    private static func audioProcessSnapshots(
        _ snapshots: [PlaybackWriteConfirmationCoordinator.ProcessSnapshot]
    ) -> [AudioProcessSnapshot] {
        snapshots.map {
            AudioProcessSnapshot(
                pid: $0.pid,
                bundleIdentifier: $0.bundleIdentifier,
                isRunningOutput: $0.isRunningOutput,
                outputDeviceIDs: $0.outputDeviceIDs
            )
        }
    }

    private static func coordinatorPlaybackStatus(
        _ status: PlayerPlaybackStatus
    ) -> PlaybackWriteConfirmationCoordinator.PlaybackStatus {
        switch status {
        case .playing: return .playing
        case .paused: return .paused
        case .stopped: return .stopped
        case .unknown: return .unknown
        }
    }

    private static func playerPlaybackStatus(
        _ status: PlaybackWriteConfirmationCoordinator.PlaybackStatus
    ) -> PlayerPlaybackStatus {
        switch status {
        case .playing: return .playing
        case .paused: return .paused
        case .stopped: return .stopped
        case .unknown: return .unknown
        }
    }

    private static func coordinatorRateMatchMode(
        _ mode: SampleRateMatchMode
    ) -> PlaybackWriteConfirmationCoordinator.RateMatchMode {
        switch mode {
        case .ignore: return .ignore
        case .requireExact: return .requireExact
        case .rejectMismatchIfReported: return .rejectMismatchIfReported
        }
    }

    private static func sampleRateMatchMode(
        _ mode: PlaybackWriteConfirmationCoordinator.RateMatchMode
    ) -> SampleRateMatchMode {
        switch mode {
        case .ignore: return .ignore
        case .requireExact: return .requireExact
        case .rejectMismatchIfReported: return .rejectMismatchIfReported
        }
    }

    private func applyConfirmedFormat(
        _ suitableFormat: AudioStreamBasicDescription,
        to defaultDevice: AudioDevice,
        sourceRate sampleRate: Double,
        sourceBitDepth: Int?,
        expectedTrack: MediaTrack?,
        generation: UInt64
    ) {
        let currentOutputBitDepth = coreAudioController.outputBitDepth(for: defaultDevice)
        let sampleRateChanged = suitableFormat.mSampleRate != (defaultDevice.nominalSampleRate ?? previousSampleRate)
        let bitDepthChanged = RateSwitchingPolicy.shouldApplyBitDepthChange(
            isEnabled: isBitDepthDetectionEnabledOnProcessQueue,
            reportedBitDepth: sourceBitDepth,
            currentBitDepth: currentOutputBitDepth ?? previousBitDepth,
            selectedBitDepth: Int(suitableFormat.mBitsPerChannel)
        )
        guard sampleRateChanged || bitDepthChanged else { return }

        if sourceBitDepth != nil {
            RateSyncLog.switching.info("APPLYING rate \(suitableFormat.mSampleRate, privacy: .public) Hz depth \(suitableFormat.mBitsPerChannel, privacy: .public)")
        } else {
            RateSyncLog.switching.info("APPLYING rate \(suitableFormat.mSampleRate, privacy: .public) Hz; bit depth unknown, preserving current depth")
        }

        let change = DeviceFormatChange(
            device: defaultDevice,
            format: suitableFormat,
            writesBitDepth: isBitDepthDetectionEnabledOnProcessQueue && sourceBitDepth != nil
        )
        coreAudioController.performDirectFormatWrite(
            change,
            isStillCurrent: { [weak self] in
                guard let self else { return false }
                return self.dacSwitch == nil
                    && !self.isMultiPlayerConflictActiveOnProcessQueue
                    && !self.arbitrationTracker.isStabilizationScheduled
                    && self.isExpectedTrackCurrent(expectedTrack, generation: generation)
                    && self.controlledOutputDevice?.id == defaultDevice.id
            },
            completion: { [weak self] applied in
                self?.recordFormatWrite(
                    applied,
                    change: change,
                    sourceRate: sampleRate,
                    sourceBitDepth: sourceBitDepth,
                    currentOutputBitDepth: currentOutputBitDepth,
                    generation: generation
                )
            }
        )
    }

}
