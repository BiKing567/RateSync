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
                consecutiveStoreFailures: consecutiveOSLogFailures,
                osLogGrantedAtLaunch: osLogGrantedAtLaunch,
                lastFailureAt: lastOSLogFailureAt
            )
        }
    }

    private func recordOSLogQueryFailure() {
        let latchedUnavailable: Int? = osLogAccessLock.withLock {
            consecutiveOSLogFailures += 1
            lastOSLogFailureAt = Date()
            let canContinue = SystemAccessPolicy.shouldQueryOSLog(
                isOSLogAvailable: isOSLogAvailableOnProcessQueue,
                consecutiveStoreFailures: consecutiveOSLogFailures,
                osLogGrantedAtLaunch: osLogGrantedAtLaunch,
                lastFailureAt: lastOSLogFailureAt
            )
            guard !canContinue && isOSLogAvailableOnProcessQueue else { return nil }
            isOSLogAvailableOnProcessQueue = false
            return consecutiveOSLogFailures
        }
        if let failures = latchedUnavailable {
            RateSyncLog.switching.info("[SystemAccess] OSLog store unavailable after \(failures, privacy: .public) consecutive failures; switching to limited mode")
            publishOnMain(\.isOSLogAvailable, false)
        }
    }

    func getAllStats(
        process: String = PlayerProfile.appleMusic.processName,
        parser: ([SimpleConsole]) -> [CMPlayerStats] = CMPlayerParser.parseCoreAudioConsoleLogs,
        durationSeconds: TimeInterval = 5.0
    ) -> [CMPlayerStats] {
        guard canQueryOSLog() else { return [] }
        do {
            let entryTypes: [EntryType] = process == PlayerProfile.appleMusic.processName ? [.coreAudio, .appleMusic] : [.coreAudio]
            let logs = try Console.getRecentEntries(types: entryTypes, process: process, durationSeconds: durationSeconds)
            let restoredAvailability = osLogAccessLock.withLock {
                let wasUnavailable = !isOSLogAvailableOnProcessQueue
                consecutiveOSLogFailures = 0
                lastOSLogFailureAt = nil
                isOSLogAvailableOnProcessQueue = true
                return wasUnavailable
            }
            if restoredAvailability {
                RateSyncLog.switching.info("[SystemAccess] OSLog store recovered; restoring normal mode")
                publishOnMain(\.isOSLogAvailable, true)
            }
            let allStats = parser(logs)
            let statsSummary = allStats.map { "\($0.sampleRate)Hz/\($0.bitDepth.map { "\($0)bit" } ?? "nil")" }.joined(separator: ", ")
            RateSyncLog.switching.info("[getAllStats] count=\(allStats.count, privacy: .public) [\(statsSummary, privacy: .public)]")
            return allStats
        } catch {
            recordOSLogQueryFailure()
            RateSyncLog.switching.info("[getAllStats, error] \(String(describing: error), privacy: .public)")
            return []
        }
    }

    func recordMediaRemoteBitDepthEvidence(_ validDepth: Int?, at date: Date) {
        guard let validDepth else { return }
        let evidence = TrackFormatResolutionPolicy.BitDepthEvidence(bitDepth: validDepth, source: .mediaRemoteReport, date: date)
        if TrackFormatResolutionPolicy.shouldPreferBitDepthEvidence(evidence, over: cachedBitDepthEvidence) {
            cachedBitDepthEvidence = evidence
        }
    }

    func applyMediaRemoteProbe(
        sampleRate: Double?, reportedBitDepth: Int?, expectedTrack: MediaTrack?, generation: UInt64, recursion: Bool
    ) {
        let now = Date()
        let validRate = TrackFormatResolutionPolicy.validSampleRate(sampleRate)
        if let validRate { cachedMediaRemoteSampleRate = validRate }
        let validDepth = TrackFormatResolutionPolicy.validBitDepth(reportedBitDepth)
        recordMediaRemoteBitDepthEvidence(validDepth, at: now)
        let effectiveRate = validRate ?? cachedMediaRemoteSampleRate
        let bundleID = Self.resolveBundleIdentifier(track: expectedTrack ?? currentTrack)
        let presetRate = Self.presetSampleRate(for: bundleID)

        if let effectiveRate, validDepth != nil || !isBitDepthDetectionEnabledOnProcessQueue || presetRate == nil {
            let effectiveDepth = validDepth ?? (isBitDepthDetectionEnabledOnProcessQueue ? cachedBitDepthEvidence?.bitDepth : nil)
            RateSyncLog.switching.info("[MRProbe] direct audio format: \(effectiveRate) Hz, \(effectiveDepth ?? -1) bit")
            applyStats([CMPlayerStats(sampleRate: effectiveRate, bitDepth: effectiveDepth, date: now)],
                       source: .mediaRemoteProbe, expectedTrack: expectedTrack, generation: generation, recursion: recursion)
            return
        }
        runLogChain(probeSampleRate: effectiveRate, probeBitDepth: validDepth, expectedTrack: expectedTrack, generation: generation, recursion: recursion)
    }

    func runLogChain(
        probeSampleRate: Double? = nil, probeBitDepth: Int? = nil,
        expectedTrack: MediaTrack?, generation: UInt64, recursion: Bool
    ) {
        guard dacSwitch == nil, !coreAudioController.isDirectWritePending,
              isExpectedTrackCurrent(expectedTrack, generation: generation) else { return }
        let targetTrack = expectedTrack ?? currentTrack

        if isAppleMusicSource {
            let rawLogStats = statsFromLogs(for: targetTrack, recursion: recursion)
            let tolerance = appleMusicState.effectiveLogThreshold(lastTrackChangeDate: lastTrackChangeDate, recursion: recursion)
            let logStats = AppleMusicFormatPolicy.filterFallbackLogs(
                rawLogStats, expectedTrackID: targetTrack?.id, expectedTrackTitle: targetTrack?.title,
                trackStartedAt: currentTrackStartedAt, toleranceThreshold: tolerance
            )
            rememberAppleMusicFormat(from: logStats, for: targetTrack)
            rememberAppleMusicDecoderFormat(from: logStats, for: targetTrack)
            if let preferred = AppleMusicFormatPolicy.preferredFallbackEvidence(
                formatEvidence: appleMusicState.formatEvidence, decoderEvidence: appleMusicState.decoderFormatEvidence,
                expectedTrackID: targetTrack?.id, expectedTrackTitle: targetTrack?.title,
                trackStartedAt: currentTrackStartedAt, decoderToleranceThreshold: tolerance
            ) {
                applyStats([preferred.stat], source: preferred.source, expectedTrack: expectedTrack, generation: generation, recursion: recursion)
                return
            }
            let source: RateSource = logStats.first?.isAppleMusicFormat == true ? .appleMusicFormatLog : .decoderLog
            applyStats(logStats, source: source, expectedTrack: expectedTrack, generation: generation, recursion: recursion)
            return
        }

        let now = Date()
        let bundleID = Self.resolveBundleIdentifier(track: targetTrack)
        let presetRate = Self.presetSampleRate(for: bundleID)
        let hasMRDepth = TrackFormatResolutionPolicy.validBitDepth(probeBitDepth) != nil || cachedBitDepthEvidence?.source == .mediaRemoteReport
        let shouldQueryLogs = canQueryOSLog()
            && formatProbeBudget.shouldProbeLogs(
                hasPresetSampleRate: presetRate != nil, hasMediaRemoteBitDepth: hasMRDepth,
                enableBitDepthDetection: isBitDepthDetectionEnabledOnProcessQueue, now: now
            )
        let rawLogStats = shouldQueryLogs ? statsFromLogs(for: targetTrack, recursion: recursion) : []
        if shouldQueryLogs, presetRate != nil {
            formatProbeBudget.recordLogAttempt(foundBitDepth: rawLogStats.contains { TrackFormatResolutionPolicy.validBitDepth($0.bitDepth) != nil }, now: now)
        }

        let aqSource = audioQueueSource(for: rawLogStats)
        let resolution = TrackFormatResolutionPolicy.resolveNonAppleMusic(
            mediaRemoteSampleRate: probeSampleRate, mediaRemoteBitDepth: probeBitDepth, logStats: rawLogStats,
            cachedSampleRate: cachedMediaRemoteSampleRate, cachedBitDepthEvidence: cachedBitDepthEvidence,
            presetSampleRate: presetRate, audioQueueSource: aqSource, defaultLogSource: aqSource,
            enableBitDepthDetection: isBitDepthDetectionEnabledOnProcessQueue, now: now
        )
        if let resolvedEvidence = resolution.resolvedBitDepthEvidence,
           TrackFormatResolutionPolicy.shouldPreferBitDepthEvidence(resolvedEvidence, over: cachedBitDepthEvidence) {
            cachedBitDepthEvidence = resolvedEvidence
        }
        if let first = resolution.stats.first, let bundleID, presetRate != nil {
            RateSyncLog.switching.info("[PresetMerge] \(bundleID, privacy: .public) -> \(first.sampleRate, privacy: .public) Hz, \(first.bitDepth ?? -1, privacy: .public) bit")
        }
        var statsToApply = resolution.stats
        if statsToApply.isEmpty, let bID = bundleID, let confirmed = confirmedPlayerFormats[bID], confirmed.track == targetTrack {
            statsToApply = [CMPlayerStats(
                sampleRate: confirmed.sourceSampleRate ?? confirmed.sampleRate,
                bitDepth: confirmed.sourceBitDepth,
                date: confirmed.lastTrackChangeDate ?? lastTrackChangeDate ?? now
            )]
            RateSyncLog.switching.info("[RetryFallback] using confirmed format \(confirmed.sampleRate, privacy: .public) Hz for \(bID, privacy: .public)")
        }
        applyStats(
            statsToApply,
            source: resolution.stats.isEmpty && !statsToApply.isEmpty ? .decoderLog : resolution.source,
            expectedTrack: expectedTrack, generation: generation, recursion: recursion
        )
    }

    func audioQueueSource(for stats: [CMPlayerStats]) -> RateSource {
        guard let lastTrackChangeDate, let newest = stats.map(\.date).max(), newest < lastTrackChangeDate else {
            return .audioQueueLog
        }
        RateSyncLog.switching.info("[Gate] AudioQueue log predates track change, using conservative gate")
        return .staleAudioQueueLog
    }

    static func presetSampleRate(for bundleIdentifier: String?) -> Double? {
        bundleIdentifier.flatMap { PlayerProfile.profile(for: $0)?.fallbackSampleRate }
    }

    func statsFromLogs(for track: MediaTrack? = nil, recursion: Bool) -> [CMPlayerStats] {
        let target = track ?? currentTrack
        guard let processName = Self.resolveProcessName(track: target) else {
            RateSyncLog.switching.info("cannot resolve source process name, skipping log chain")
            return []
        }
        if processName == PlayerProfile.appleMusic.processName {
            guard isAppleMusicSource else { return [] }
            let threshold = appleMusicState.effectiveLogThreshold(lastTrackChangeDate: lastTrackChangeDate, recursion: recursion)
            let stats = cachedAppleMusicStats(process: processName)
            return threshold.map { boundary in stats.filter { $0.date >= boundary } } ?? stats
        }
        RateSyncLog.switching.info("log chain for process \(processName) via AudioQueue parser")
        // AudioQueue session pairing boundary must remain consistent across retries.
        let bundleID = Self.resolveBundleIdentifier(track: target)
        let aqBoundary = bundleID.flatMap { lastTrackChangeDatesByPlayer[$0] } ?? lastTrackChangeDate
        let fallbackSince: Date? = PlayerProfile.profile(for: bundleID)?.formatDetection == .audioQueueLogs
            ? AudioQueueLogBoundaryPolicy.prebufferedFallbackSince(
                trackChangeBoundary: aqBoundary,
                previousTrackConsumedLogDate: bundleID.flatMap { previousTrackAudioQueueLogDateByPlayer[$0] },
                previousTrackStartedAt: bundleID.flatMap { previousTrackStartedAtByPlayer[$0] }
            )
            : nil
        let stats = cachedAudioQueueStats(process: processName, since: aqBoundary, fallbackSince: fallbackSince)
        let effectiveBoundary = fallbackSince ?? aqBoundary
        let filtered = effectiveBoundary.map { boundary in stats.filter { $0.date >= boundary } } ?? stats
        if let maxObservedDate = stats.map(\.date).max() {
            recordAudioQueueLogObservation(for: bundleID, logDate: maxObservedDate)
        }
        return filtered
    }

    func recordAudioQueueLogObservation(for bundleIdentifier: String?, logDate: Date) {
        guard let bundleIdentifier,
              PlayerProfile.profile(for: bundleIdentifier)?.formatDetection == .audioQueueLogs else { return }
        if let existing = currentTrackAudioQueueLogDateByPlayer[bundleIdentifier] {
            currentTrackAudioQueueLogDateByPlayer[bundleIdentifier] = max(existing, logDate)
        } else {
            currentTrackAudioQueueLogDateByPlayer[bundleIdentifier] = logDate
        }
    }

    func recordAudioQueueLogConsumption(for bundleIdentifier: String?, logDate: Date) {
        recordAudioQueueLogObservation(for: bundleIdentifier, logDate: logDate)
    }

    func cachedAudioQueueStats(process: String, since: Date? = nil, fallbackSince: Date? = nil) -> [CMPlayerStats] {
        let baseKey = LogStatsCachePolicy.audioQueueCacheKey(process: process, generation: currentTrackGeneration, since: since)
        let key: String
        if let fallbackSince {
            let fallbackKey = Int64((fallbackSince.timeIntervalSince1970 * 1000).rounded())
            key = "\(baseKey):fb:\(fallbackKey)"
        } else {
            key = baseKey
        }
        return fetchCachedLogStats(key: key, generation: currentTrackGeneration) {
            self.getAllStats(process: process, parser: { logs in
                let primary = CMPlayerParser.parseAudioQueueConsoleLogs(logs, since: since)
                if !primary.isEmpty || fallbackSince == nil {
                    return primary
                }
                if let fallbackSince {
                    RateSyncLog.switching.info("[AudioQueueFallback] querying prebuffered window since \(fallbackSince, privacy: .public)")
                    return CMPlayerParser.parseAudioQueueConsoleLogs(logs, since: fallbackSince)
                }
                return primary
            }, durationSeconds: 60)
        }
    }

    func applyStats(
        _ allStats: [CMPlayerStats], source: RateSource = .decoderLog,
        expectedTrack: MediaTrack?, generation: UInt64, recursion: Bool
    ) {
        guard dacSwitch == nil, !coreAudioController.isDirectWritePending,
              !isMultiPlayerConflictActiveOnProcessQueue, !arbitrationTracker.isStabilizationScheduled else {
            if isMultiPlayerConflictActiveOnProcessQueue || arbitrationTracker.isStabilizationScheduled {
                RateSyncLog.switching.info("[MultiPlayer] active conflict or stabilization scheduled, skipping applyStats")
            }
            return
        }
        guard isExpectedTrackCurrent(expectedTrack, generation: generation),
              let defaultDevice = controlledOutputDevice else { return }

        let policy = RateSwitchingPolicy.gatePolicy(for: source)
        let defaultDeviceID = defaultDevice.id
        let processes = audioProcessMonitor.currentAudioProcesses()
        let activePlayers = MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(processes: processes, controlledDeviceID: defaultDeviceID)
        let targetTrack = expectedTrack ?? currentTrack

        guard let bundleID = targetTrack.flatMap({ Self.resolveBundleIdentifier(track: $0) }),
              canWriteFormatForPlayer(bundleID, activePlayers: activePlayers, processes: processes, deviceID: defaultDeviceID) else {
            RateSyncLog.switching.info("[applyStats] no confirmed playback source for device \(defaultDeviceID), skipping format write")
            return
        }

        if let first = allStats.first,
           let supported = coreAudioController.supportedSampleRates(for: defaultDevice),
           first.sampleRate.isFinite, first.sampleRate > 0, first.sampleRate <= RateSwitchingPolicy.maxPlausibleSampleRate {
            writeConfirmationCoordinator.invalidateIfCandidateChanged(generation: generation, sampleRate: first.sampleRate, bitDepth: first.bitDepth)
            let sampleRate = Float64(first.sampleRate)
            let physicalFormat = coreAudioController.outputStreamPhysicalFormat(for: defaultDevice)
            let currentOutputBitDepth = physicalFormat.map { Int($0.mBitsPerChannel) }.flatMap { $0 > 0 ? $0 : nil }
            let selectionHintBitDepth = first.bitDepth ?? currentOutputBitDepth ?? previousBitDepth ?? 24
            let bitDepth = Int32(clamping: min(max(selectionHintBitDepth, 1), RateSwitchingPolicy.maxPlausibleBitDepth))
            let hasOtherAudioSource = processes.contains {
                $0.isRunningOutput && $0.outputDeviceIDs.contains(defaultDeviceID) && $0.bundleIdentifier != bundleID
            }

            guard evaluateStabilityGate(
                sampleRate: sampleRate, device: defaultDevice, targetTrack: targetTrack, expectedTrack: expectedTrack,
                targetBundleID: bundleID, source: source, policy: policy,
                activePlayersCount: activePlayers.count, hasOtherAudioSource: hasOtherAudioSource, generation: generation
            ) else { return }
            pendingCandidate = nil

            guard let formats = coreAudioController.formats(for: defaultDevice, supportedRates: supported) else { return }
            let depthsAtRate = formats.filter { $0.mSampleRate == sampleRate }.map { Int($0.mBitsPerChannel) }.sorted()
            let depthsDesc = depthsAtRate.isEmpty ? "none" : depthsAtRate.map { "\($0)bit" }.joined(separator: ", ")
            RateSyncLog.switching.info("[FormatSelector] source=\(source, privacy: .public) sourceRate=\(sampleRate, privacy: .public) Hz sourceDepth=\(first.bitDepth.map { "\($0)bit" } ?? "nil", privacy: .public) deviceDepth=\(currentOutputBitDepth.map { "\($0)bit" } ?? "nil", privacy: .public) hintDepth=\(bitDepth, privacy: .public) bit availableAtRate=[\(depthsDesc, privacy: .public)]")

            let suitableFormat = AudioFormatSelector.nearestFormat(
                sampleRate: sampleRate, bitDepth: bitDepth, supportedSampleRates: supported, formats: formats,
                preferSampleRateMultiples: isSampleRateMultiplesPreferredOnProcessQueue, preferredChannels: physicalFormat?.mChannelsPerFrame
            )
            RateSyncLog.switching.info("NEAREST FORMAT \(suitableFormat.map { "\($0.mSampleRate)Hz/\($0.mBitsPerChannel)bit" } ?? "none", privacy: .public)")

            if let suitableFormat {
                if tryReuseSameTrackLock(suitableFormat: suitableFormat, sourceFormat: first, sampleRate: sampleRate, device: defaultDevice, currentOutputBitDepth: currentOutputBitDepth) {
                    return
                }
                dispatchFormatWrite(
                    suitableFormat: suitableFormat, sourceFormat: first, source: source, sampleRate: sampleRate,
                    device: defaultDevice, deviceID: defaultDeviceID, currentOutputBitDepth: currentOutputBitDepth,
                    targetTrack: targetTrack, bundleID: bundleID, activePlayersCount: activePlayers.count,
                    hasOtherAudioSource: hasOtherAudioSource, generation: generation
                )
            }
            return
        }

        if !recursion { scheduleSwitchRetry(expectedTrack: expectedTrack, generation: generation) }
    }

    private func scheduleSwitchRetry(expectedTrack: MediaTrack?, generation: UInt64, delay: TimeInterval = 0.5) {
        processQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.isExpectedTrackCurrent(expectedTrack, generation: generation) else { return }
            self.switchLatestSampleRate(for: expectedTrack, recursion: true, generation: generation)
        }
    }

    private func evaluateStabilityGate(
        sampleRate: Float64, device: AudioDevice, targetTrack: MediaTrack?, expectedTrack: MediaTrack?,
        targetBundleID: String, source: RateSource, policy: RateGatePolicy,
        activePlayersCount: Int, hasOtherAudioSource: Bool, generation: UInt64
    ) -> Bool {
        let sinceTrackChange = lastTrackChangeDate.map { Date().timeIntervalSince($0) } ?? .infinity
        let fastGate = DACSwitchPolicy.allowsFastGate(
            enabled: isPauseBeforeSwitchEnabledOnProcessQueue,
            initialSoloSwitch: activePlayersCount == 1 && !hasOtherAudioSource && lastDACPauseGeneration != generation
                && targetTrack.flatMap { trackFormatCache.lockedFormat(for: $0) } == nil,
            player: targetBundleID, source: source, rate: sampleRate
        )
        guard device.nominalSampleRate != sampleRate && !fastGate else { return true }
        guard currentTrack.flatMap({ trackFormatCache.confirmedMatch(for: $0)?.sourceSampleRate }) != sampleRate else { return true }

        let now = Date()
        let candidate = RateGateDecisionPolicy.updateCandidate(current: pendingCandidate, rate: sampleRate, generation: generation, now: now)
        pendingCandidate = candidate

        let isLocked = currentTrack.map { isTrackLockedOnDevice($0, device: device) } ?? false
        let requiredPersistence = RateGateDecisionPolicy.requiredPersistence(isLocked: isLocked, policy: policy)
        let boundarySatisfied = RateGateDecisionPolicy.isBoundarySatisfied(sinceTrackChange: sinceTrackChange, policy: policy)
        let stabilitySatisfied = RateGateDecisionPolicy.isStabilitySatisfied(candidateFirstSeen: candidate.firstSeen, now: now, requiredPersistence: requiredPersistence)
        guard !(boundarySatisfied && stabilitySatisfied) else {
            RateSyncLog.switching.info("[Gate] candidate \(sampleRate, privacy: .public) Hz confirmed stable, applying")
            return true
        }

        let elapsed = now.timeIntervalSince(candidate.firstSeen)
        RateSyncLog.switching.info("[Gate] candidate \(sampleRate, privacy: .public) Hz (device \(device.nominalSampleRate ?? -1, privacy: .public) Hz) boundary=\(String(format: "%.1f", sinceTrackChange), privacy: .public)/\(String(format: "%.1f", policy.boundary), privacy: .public)s stability=\(String(format: "%.1f", elapsed), privacy: .public)/\(String(format: "%.1f", requiredPersistence), privacy: .public)s, re-evaluating in 0.5s")
        scheduleSwitchRetry(expectedTrack: expectedTrack, generation: generation)
        return false
    }

    func recordConfirmedMatch(
        track: MediaTrack, deviceUID: String?, sampleRate: Float64, bitDepth: Int?,
        sourceSampleRate: Float64?, sourceBitDepth: Int?, lock: Bool = false, recordPlayerFormat: Bool = true
    ) {
        if lock {
            trackFormatCache.recordLockedResult(track, deviceUID: deviceUID, sampleRate: sampleRate, bitDepth: bitDepth, sourceSampleRate: sourceSampleRate, protecting: currentTrack)
        } else {
            trackFormatCache.recordConfirmedMatch(track, deviceUID: deviceUID, sampleRate: sampleRate, bitDepth: bitDepth, sourceSampleRate: sourceSampleRate, protecting: currentTrack)
        }
        if recordPlayerFormat, let bundleID = Self.resolveBundleIdentifier(track: track) {
            recordConfirmedPlayerFormat(
                bundleIdentifier: bundleID, sampleRate: sampleRate, bitDepth: bitDepth,
                track: track, sourceSampleRate: sourceSampleRate, sourceBitDepth: sourceBitDepth, deviceUID: deviceUID
            )
        }
    }

    private func tryReuseSameTrackLock(
        suitableFormat: AudioStreamBasicDescription, sourceFormat: CMPlayerStats,
        sampleRate: Float64, device: AudioDevice, currentOutputBitDepth: Int?
    ) -> Bool {
        guard let currentTrack, let locked = trackFormatCache.lockedFormat(for: currentTrack),
              isTrackLockedOnDevice(currentTrack, device: device), locked.sampleRate == suitableFormat.mSampleRate else { return false }

        let bitDepthChanged = RateSwitchingPolicy.shouldApplyBitDepthChange(
            isEnabled: isBitDepthDetectionEnabledOnProcessQueue, reportedBitDepth: sourceFormat.bitDepth,
            currentBitDepth: currentOutputBitDepth ?? locked.bitDepth, selectedBitDepth: Int(suitableFormat.mBitsPerChannel)
        )
        guard !bitDepthChanged else {
            RateSyncLog.switching.info("same track, bit depth changed, re-applying format")
            return false
        }
        let hasReportedDepth = sourceFormat.bitDepth != nil
        recordConfirmedMatch(
            track: currentTrack, deviceUID: device.uid, sampleRate: locked.sampleRate,
            bitDepth: currentOutputBitDepth ?? locked.bitDepth, sourceSampleRate: sampleRate,
            sourceBitDepth: sourceFormat.bitDepth, lock: hasReportedDepth, recordPlayerFormat: hasReportedDepth
        )
        recordAudioQueueLogConsumption(
            for: Self.resolveBundleIdentifier(track: currentTrack), logDate: sourceFormat.date
        )
        cancelRetryTimer()
        RateSyncLog.switching.info("same track, sample rate already applied, skip")
        return true
    }

    private func dispatchFormatWrite(
        suitableFormat: AudioStreamBasicDescription, sourceFormat: CMPlayerStats, source: RateSource,
        sampleRate: Float64, device: AudioDevice, deviceID: AudioObjectID, currentOutputBitDepth: Int?,
        targetTrack: MediaTrack?, bundleID: String, activePlayersCount: Int, hasOtherAudioSource: Bool, generation: UInt64
    ) {
        let currentDeviceSampleRate = device.nominalSampleRate ?? previousSampleRate
        let bitDepthChanged = RateSwitchingPolicy.shouldApplyBitDepthChange(
            isEnabled: isBitDepthDetectionEnabledOnProcessQueue, reportedBitDepth: sourceFormat.bitDepth,
            currentBitDepth: currentOutputBitDepth ?? previousBitDepth, selectedBitDepth: Int(suitableFormat.mBitsPerChannel)
        )
        let formatChanged = (suitableFormat.mSampleRate != currentDeviceSampleRate) || bitDepthChanged
        let appliedBitDepth = DeviceFormatVerification.resolveAppliedBitDepth(
            isBitDepthDetectionEnabled: isBitDepthDetectionEnabledOnProcessQueue, sourceReportedBitDepth: sourceFormat.bitDepth,
            targetBitDepth: suitableFormat.mBitsPerChannel, readBackBitDepth: currentOutputBitDepth,
            currentOutputBitDepth: currentOutputBitDepth, previousBitDepth: previousBitDepth
        )

        let mode = DACSwitchPolicy.mode(enabled: isPauseBeforeSwitchEnabledOnProcessQueue, formatChanged: formatChanged, player: bundleID)
        if mode == .unchanged {
            if let currentTrack {
                recordConfirmedMatch(
                    track: currentTrack, deviceUID: device.uid, sampleRate: currentDeviceSampleRate ?? suitableFormat.mSampleRate,
                    bitDepth: appliedBitDepth, sourceSampleRate: sampleRate, sourceBitDepth: sourceFormat.bitDepth
                )
            }
            recordAudioQueueLogConsumption(for: bundleID, logDate: sourceFormat.date)
            RateSyncLog.switching.info("already at target format target=\(suitableFormat.mSampleRate, privacy: .public)Hz/\(suitableFormat.mBitsPerChannel, privacy: .public)bit (device at \(currentDeviceSampleRate ?? -1, privacy: .public)Hz/\(appliedBitDepth ?? -1, privacy: .public)bit), nothing to apply (left uncached)")
            return
        }

        let sampleRateMatchMode: SampleRateMatchMode = bundleID == PlayerProfile.appleMusic.bundleIdentifier
            ? AppleMusicFormatPolicy.sampleRateMatchMode(for: source, format: sourceFormat, expectedTrackID: targetTrack?.id, expectedTrackTitle: targetTrack?.title)
            : .ignore
        let boundID = (sampleRateMatchMode != .ignore && appleMusicState.rateBoundTrack?.generation == generation && appleMusicState.rateBoundTrack?.sampleRate == sourceFormat.sampleRate)
            ? appleMusicState.rateBoundTrack?.trackIdentifier : nil
        let expectedTrackIdentifier = boundID ?? confirmedPlayerTrackIdentifiers[bundleID] ?? latestPlayerRecords[bundleID]?.trackIdentifier

        let directWrite: () -> Void = { [weak self] in
            self?.applyConfirmedFormat(
                suitableFormat, to: device, sourceRate: sampleRate, sourceBitDepth: sourceFormat.bitDepth,
                sourceFormatDate: sourceFormat.date, bundleID: bundleID,
                expectedTrack: targetTrack, generation: generation
            )
        }
        let confirmWrite: (@escaping () -> Void) -> Void = { [weak self] writeAction in
            self?.confirmPlaybackBeforeFormatWrite(
                bundleID: bundleID, deviceID: deviceID, expectedTrack: targetTrack, generation: generation,
                sourceFormat: sourceFormat, expectedTrackIdentifier: expectedTrackIdentifier,
                sampleRateMatchMode: sampleRateMatchMode, write: writeAction
            )
        }

        guard mode == .pause, activePlayersCount == 1, !hasOtherAudioSource, let uid = device.uid, let track = targetTrack else {
            confirmWrite(directWrite)
            return
        }
        let change = DeviceFormatChange(device: device, format: suitableFormat, writesBitDepth: isBitDepthDetectionEnabledOnProcessQueue && sourceFormat.bitDepth != nil)
        let token = DACSwitchToken(
            track: track, generation: generation, player: bundleID, deviceUID: uid,
            sampleRate: suitableFormat.mSampleRate, bitDepth: change.writesBitDepth ? Int(suitableFormat.mBitsPerChannel) : nil
        )
        if dacHistory.canBegin(token, formatAlreadyApplied: change.isApplied()) {
            let beginPauseSwitch: () -> Void = { [weak self] in
                self?.beginDACSwitch(
                    token, change: change, scriptRate: source == .appleMusicCurrentTrack ? sampleRate : nil,
                    expectedTrackIdentifier: expectedTrackIdentifier, sampleRateMatchMode: sampleRateMatchMode,
                    onSkippedToDirectFallback: directWrite
                ) { [weak self] success in
                    self?.recordFormatWrite(
                        success, change: change, sourceRate: sampleRate, sourceBitDepth: sourceFormat.bitDepth,
                        currentOutputBitDepth: currentOutputBitDepth, generation: generation,
                        sourceLogDate: sourceFormat.date, bundleID: bundleID
                    )
                }
            }
            if authorizingDACProbe != nil { beginPauseSwitch() } else { confirmWrite(beginPauseSwitch) }
        } else if change.isApplied() {
            recordFormatWrite(
                true, change: change, sourceRate: sampleRate, sourceBitDepth: sourceFormat.bitDepth,
                currentOutputBitDepth: currentOutputBitDepth, generation: generation,
                sourceLogDate: sourceFormat.date, bundleID: bundleID
            )
        } else {
            confirmWrite(directWrite)
        }
    }

    func confirmPlaybackBeforeFormatWrite(
        bundleID: String, deviceID: AudioObjectID, expectedTrack: MediaTrack?, generation: UInt64,
        sourceFormat: CMPlayerStats, expectedTrackIdentifier: String? = nil,
        sampleRateMatchMode: SampleRateMatchMode = .ignore, write: @escaping () -> Void
    ) {
        let toAudio: ([PlaybackWriteConfirmationCoordinator.ProcessSnapshot]) -> [AudioProcessSnapshot] = {
            $0.map { AudioProcessSnapshot(pid: $0.pid, bundleIdentifier: $0.bundleIdentifier, isRunningOutput: $0.isRunningOutput, outputDeviceIDs: $0.outputDeviceIDs) }
        }
        let toCoordStatus: (PlayerPlaybackStatus) -> PlaybackWriteConfirmationCoordinator.PlaybackStatus = {
            switch $0 { case .playing: .playing; case .paused: .paused; case .stopped: .stopped; case .unknown: .unknown }
        }
        let coordMode: PlaybackWriteConfirmationCoordinator.RateMatchMode
        switch sampleRateMatchMode { case .ignore: coordMode = .ignore; case .requireExact: coordMode = .requireExact; case .rejectMismatchIfReported: coordMode = .rejectMismatchIfReported }

        let request = PlaybackWriteConfirmationCoordinator.Request(
            bundleID: bundleID, deviceID: deviceID, generation: generation,
            sourceSampleRate: sourceFormat.sampleRate, sourceBitDepth: sourceFormat.bitDepth,
            expectedTrackIdentifier: expectedTrackIdentifier, sampleRateMatchMode: coordMode,
            maxLiveAnswerAge: PlaybackWriteAuthorityPolicy.maxLiveAnswerAge, timeout: 4.5
        )
        let environment = PlaybackWriteConfirmationCoordinator.Environment(
            now: { ProcessInfo.processInfo.systemUptime },
            dispatchToQueue: { [weak self] in self?.processQueue.async(execute: $0) },
            scheduleAfter: { [weak self] delay, work in self?.processQueue.asyncAfter(deadline: .now() + delay, execute: work) },
            currentProcesses: { [weak self] in
                (self?.audioProcessMonitor.currentAudioProcesses() ?? []).map {
                    .init(pid: $0.pid, bundleIdentifier: $0.bundleIdentifier, isRunningOutput: $0.isRunningOutput, outputDeviceIDs: $0.outputDeviceIDs)
                }
            },
            registeredActivePlayers: { MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(processes: toAudio($0), controlledDeviceID: $1) },
            activeOutputPIDs: { PlaybackWriteAuthorityPolicy.activeOutputPIDs(in: toAudio($0), on: $1) },
            canWriteFormatForPlayer: { [weak self] player, activePlayers, snapshots, devID in
                self?.canWriteFormatForPlayer(player, activePlayers: activePlayers, processes: toAudio(snapshots), deviceID: devID) ?? false
            },
            currentQueryGeneration: { [weak self] in self?.arbitrationTracker.queryGeneration ?? 0 },
            isQueryResultValid: { [weak self] in self?.arbitrationTracker.isQueryResultValid(queryGen: $0) ?? false },
            isExpectedTrackCurrent: { [weak self] in self?.isExpectedTrackCurrent(expectedTrack, generation: generation) ?? false },
            controlledDeviceID: { [weak self] in self?.controlledOutputDevice?.id },
            resolvePlaybackStatus: { [weak self] player, activePIDs, hasOther, completion in
                guard let self else { completion(.unknown); return }
                self.playerPlaybackResolver.resolvePlaybackStatus(
                    for: player, activeProcessIDs: activePIDs, latestRecord: self.latestPlayerRecords[player],
                    hasOtherAudioSource: hasOther, requiresLiveEvidence: true
                ) { completion(toCoordStatus($0)) }
            },
            resolveDirectTrackPlaybackStatus: { [weak self] player, activePIDs, expectedID, expectedRate, matchMode, onDiscovered, completion in
                guard let self else { completion(.unknown); return }
                let mode: SampleRateMatchMode
                switch matchMode { case .ignore: mode = .ignore; case .requireExact: mode = .requireExact; case .rejectMismatchIfReported: mode = .rejectMismatchIfReported }
                self.playerPlaybackResolver.resolveDirectTrackPlaybackStatus(
                    for: player, activeProcessIDs: activePIDs, latestRecord: self.latestPlayerRecords[player],
                    expectedTrackIdentifier: expectedID, expectedSampleRate: expectedRate,
                    sampleRateMatchMode: mode, onDiscoveredAppleMusicTrackIdentifier: onDiscovered
                ) { completion(toCoordStatus($0)) }
            },
            onAuthorized: write,
            onDiscoveredTrackIdentifier: { [weak self] in self?.handleDiscoveredAppleMusicTrackIdentifier($0, expectedTrack: expectedTrack) },
            onRejected: { [weak self] rejectedBundleID, targetStatus, hasOtherAudioSource in
                guard let self else { return }
                RateSyncLog.switching.info("[PlaybackAuthority] rejected format write for \(rejectedBundleID, privacy: .public): targetStatus=\(String(describing: targetStatus), privacy: .public), hasOtherAudioSource=\(hasOtherAudioSource, privacy: .public)")
                let status: PlayerPlaybackStatus
                switch targetStatus { case .playing: status = .playing; case .paused: status = .paused; case .stopped: status = .stopped; case .unknown: status = .unknown }
                self.resolvedPlaybackStatuses[rejectedBundleID] = status
                self.arbitrationConfirmedSinglePlayer = nil
                self.arbitrationEvaluatedAt = nil
                self.invalidatePendingFormatWrites(reason: "single-player playback could not be verified before \(hasOtherAudioSource ? "mixed-output" : "single-player") format write")
            }
        )
        writeConfirmationCoordinator.confirm(request, environment: environment)
    }

    private func applyConfirmedFormat(
        _ suitableFormat: AudioStreamBasicDescription, to defaultDevice: AudioDevice,
        sourceRate sampleRate: Double, sourceBitDepth: Int?, sourceFormatDate: Date, bundleID: String,
        expectedTrack: MediaTrack?, generation: UInt64
    ) {
        let currentOutputBitDepth = coreAudioController.outputBitDepth(for: defaultDevice)
        let sampleRateChanged = suitableFormat.mSampleRate != (defaultDevice.nominalSampleRate ?? previousSampleRate)
        let bitDepthChanged = RateSwitchingPolicy.shouldApplyBitDepthChange(
            isEnabled: isBitDepthDetectionEnabledOnProcessQueue, reportedBitDepth: sourceBitDepth,
            currentBitDepth: currentOutputBitDepth ?? previousBitDepth, selectedBitDepth: Int(suitableFormat.mBitsPerChannel)
        )
        guard sampleRateChanged || bitDepthChanged else { return }

        if sourceBitDepth != nil {
            RateSyncLog.switching.info("APPLYING rate \(suitableFormat.mSampleRate, privacy: .public) Hz depth \(suitableFormat.mBitsPerChannel, privacy: .public)")
        } else {
            RateSyncLog.switching.info("APPLYING rate \(suitableFormat.mSampleRate, privacy: .public) Hz; bit depth unknown, preserving current depth")
        }

        let change = DeviceFormatChange(
            device: defaultDevice, format: suitableFormat,
            writesBitDepth: isBitDepthDetectionEnabledOnProcessQueue && sourceBitDepth != nil
        )
        coreAudioController.performDirectFormatWrite(
            change,
            isStillCurrent: { [weak self] in
                guard let self else { return false }
                return self.dacSwitch == nil && !self.isMultiPlayerConflictActiveOnProcessQueue
                    && !self.arbitrationTracker.isStabilizationScheduled
                    && self.isExpectedTrackCurrent(expectedTrack, generation: generation)
                    && self.controlledOutputDevice?.id == defaultDevice.id
            },
            completion: { [weak self] applied in
                self?.recordFormatWrite(
                    applied, change: change, sourceRate: sampleRate, sourceBitDepth: sourceBitDepth,
                    currentOutputBitDepth: currentOutputBitDepth, generation: generation,
                    sourceLogDate: sourceFormatDate, bundleID: bundleID
                )
            }
        )
    }
}
