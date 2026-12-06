import Foundation

private let target = "com.apple.Music"
private let peer = "com.spotify.client"
private let defaultDeviceID: UInt32 = 1
private let maxLiveAnswerAge: TimeInterval = 0.35

private func makeProcess(_ bundleIdentifier: String, pid: Int32) -> PlaybackWriteConfirmationCoordinator.ProcessSnapshot {
    PlaybackWriteConfirmationCoordinator.ProcessSnapshot(
        pid: pid,
        bundleIdentifier: bundleIdentifier,
        isRunningOutput: true,
        outputDeviceIDs: [defaultDeviceID]
    )
}

private final class Clock {
    var time: TimeInterval = 0
    var events: [(TimeInterval, Int, () -> Void)] = []
    var sequence = 0

    func schedule(_ time: TimeInterval, _ action: @escaping () -> Void) {
        sequence += 1
        events.append((time, sequence, action))
    }

    func run() {
        while !events.isEmpty {
            events.sort { ($0.0, $0.1) < ($1.0, $1.1) }
            let event = events.removeFirst()
            time = event.0
            event.2()
        }
    }
}

private final class Resolver {
    let clock: Clock
    var targetPlaying = true
    var targetSameTrack = true
    var liveTrackID: String? = "track-1"
    var liveSampleRate: Double?
    var nowPlayingOwner: String = target
    var usesDirectPlayerQuery = true
    var peerDelay: TimeInterval = 0.32
    var liveQueryCount = 0
    var directQueryCount = 0

    init(_ clock: Clock) { self.clock = clock }

    func resolvePlaybackStatus(
        for player: String,
        activeProcessIDs: Set<Int32>,
        hasOtherAudioSource: Bool,
        completion: @escaping (PlaybackWriteConfirmationCoordinator.PlaybackStatus) -> Void
    ) {
        liveQueryCount += 1
        clock.schedule(clock.time + (player == target ? 0.02 : peerDelay)) { [self] in
            completion(player == target ? (targetPlaying ? .playing : .paused) : .paused)
        }
    }

    func resolveDirectTrackPlaybackStatus(
        for player: String,
        activeProcessIDs: Set<Int32>,
        expectedTrackIdentifier: String?,
        expectedSampleRate: Double?,
        sampleRateMatchMode: PlaybackWriteConfirmationCoordinator.RateMatchMode,
        onDiscoveredTrackIdentifier: @escaping (String) -> Void,
        completion: @escaping (PlaybackWriteConfirmationCoordinator.PlaybackStatus) -> Void
    ) {
        directQueryCount += 1
        clock.schedule(clock.time + 0.02) { [self] in
            if !usesDirectPlayerQuery && nowPlayingOwner != player {
                completion(.unknown)
                return
            }
            guard targetPlaying else {
                completion(.paused)
                return
            }
            guard targetSameTrack else {
                completion(.unknown)
                return
            }
            if let expectedTrackIdentifier, liveTrackID != expectedTrackIdentifier {
                completion(.unknown)
                return
            }
            if let expectedSampleRate {
                switch sampleRateMatchMode {
                case .ignore:
                    break
                case .requireExact:
                    guard liveSampleRate == expectedSampleRate else {
                        completion(.unknown)
                        return
                    }
                case .rejectMismatchIfReported:
                    if let liveSampleRate, liveSampleRate != expectedSampleRate {
                        completion(.unknown)
                        return
                    }
                }
            }
            if player == target,
               expectedTrackIdentifier == nil,
               let liveID = liveTrackID,
               liveSampleRate == nil || sampleRateMatchMode == .ignore {
                onDiscoveredTrackIdentifier(liveID)
                completion(.unknown)
                return
            }
            completion(.playing)
        }
    }
}

private final class Replay {
    let clock = Clock()
    lazy var resolver = Resolver(clock)
    let coordinator = PlaybackWriteConfirmationCoordinator()
    var processes: [PlaybackWriteConfirmationCoordinator.ProcessSnapshot]
    var queryGeneration: UInt64 = 1
    var resolvedPlaybackStatuses: [String: PlaybackWriteConfirmationCoordinator.PlaybackStatus] = [:]
    var arbitrationConfirmedSinglePlayer: String?
    var arbitrationEvaluatedAt: TimeInterval?
    var discoveredTrackIdentifiers: [String] = []
    var rateWrites: [Double] = []
    var depthWrites: [Int] = []
    var rate: Double
    var depth: Int

    init(
        processes: [PlaybackWriteConfirmationCoordinator.ProcessSnapshot] = [
            makeProcess(target, pid: 101),
            makeProcess(peer, pid: 202)
        ],
        rate: Double = 44_100.0,
        depth: Int = 32
    ) {
        self.processes = processes
        self.rate = rate
        self.depth = depth
    }

    func confirm(
        sampleRate: Double,
        bitDepth: Int? = 24,
        generation: UInt64 = 1,
        expectedTrackIdentifier: String? = nil,
        sampleRateMatchMode: PlaybackWriteConfirmationCoordinator.RateMatchMode = .ignore,
        recordDepth: Bool = true
    ) {
        let request = PlaybackWriteConfirmationCoordinator.Request(
            bundleID: target,
            deviceID: defaultDeviceID,
            generation: generation,
            sourceSampleRate: sampleRate,
            sourceBitDepth: bitDepth,
            expectedTrackIdentifier: expectedTrackIdentifier,
            sampleRateMatchMode: sampleRateMatchMode,
            maxLiveAnswerAge: maxLiveAnswerAge
        )
        let environment = PlaybackWriteConfirmationCoordinator.Environment(
            now: { [clock] in clock.time },
            dispatchToQueue: { [clock] action in clock.schedule(clock.time, action) },
            scheduleAfter: { [clock] delay, action in clock.schedule(clock.time + delay, action) },
            currentProcesses: { [weak self] in self?.processes ?? [] },
            registeredActivePlayers: { processes, deviceID in
                Set(processes.filter { $0.isRunningOutput && $0.outputDeviceIDs.contains(deviceID) }.compactMap(\.bundleIdentifier))
            },
            activeOutputPIDs: { processes, deviceID in
                Set(processes.filter { $0.isRunningOutput && $0.outputDeviceIDs.contains(deviceID) }.map(\.pid))
            },
            canWriteFormatForPlayer: { player, activePlayers, _, _ in activePlayers.contains(player) },
            currentQueryGeneration: { [weak self] in self?.queryGeneration ?? 0 },
            isQueryResultValid: { [weak self] gen in gen == self?.queryGeneration },
            isExpectedTrackCurrent: { true },
            controlledDeviceID: { defaultDeviceID },
            resolvePlaybackStatus: { [weak self] player, activeProcessIDs, hasOtherAudioSource, completion in
                self?.resolver.resolvePlaybackStatus(
                    for: player,
                    activeProcessIDs: activeProcessIDs,
                    hasOtherAudioSource: hasOtherAudioSource,
                    completion: completion
                )
            },
            resolveDirectTrackPlaybackStatus: { [weak self] player, activeProcessIDs, expectedTrackIdentifier, expectedSampleRate, sampleRateMatchMode, onDiscoveredTrackIdentifier, completion in
                self?.resolver.resolveDirectTrackPlaybackStatus(
                    for: player,
                    activeProcessIDs: activeProcessIDs,
                    expectedTrackIdentifier: expectedTrackIdentifier,
                    expectedSampleRate: expectedSampleRate,
                    sampleRateMatchMode: sampleRateMatchMode,
                    onDiscoveredTrackIdentifier: onDiscoveredTrackIdentifier,
                    completion: completion
                )
            },
            onAuthorized: { [weak self] in
                guard let self else { return }
                self.rate = sampleRate
                self.rateWrites.append(sampleRate)
                if recordDepth, let bitDepth {
                    self.depth = bitDepth
                    self.depthWrites.append(bitDepth)
                }
            },
            onDiscoveredTrackIdentifier: { [weak self] trackID in
                self?.discoveredTrackIdentifiers.append(trackID)
            },
            onRejected: { [weak self] bundleID, targetStatus, _ in
                guard let self else { return }
                self.resolvedPlaybackStatuses[bundleID] = targetStatus
                self.arbitrationConfirmedSinglePlayer = nil
                self.arbitrationEvaluatedAt = nil
            }
        )
        coordinator.confirm(request, environment: environment)
    }

    func run(pausesAfterFirstReply: Bool) {
        if pausesAfterFirstReply {
            clock.schedule(0.105) { self.resolver.targetPlaying = false }
        }
        confirm(sampleRate: 96_000, bitDepth: 24, expectedTrackIdentifier: "track-1")
        clock.run()
    }

    static func solo(
        rate: Double = 48_000,
        depth: Int = 32,
        configure: (Replay) -> Void = { _ in }
    ) -> Replay {
        let replay = Replay(processes: [makeProcess(target, pid: 101)], rate: rate, depth: depth)
        replay.arbitrationConfirmedSinglePlayer = target
        replay.arbitrationEvaluatedAt = 0
        replay.resolver.targetPlaying = true
        configure(replay)
        return replay
    }
}

@main
struct PlaybackWriteReplayMain {
    static func main() {
        let positive = Replay()
        positive.run(pausesAfterFirstReply: false)
        let positiveOK = positive.rateWrites == [96_000] && positive.depthWrites == [24]
        print("positive: \(positiveOK ? "PASS" : "FAIL") rateWrites=\(positive.rateWrites) depthWrites=\(positive.depthWrites) final=\(positive.rate)/\(positive.depth)")

        let negative = Replay()
        negative.run(pausesAfterFirstReply: true)
        let negativeOK = negative.rateWrites.isEmpty && negative.depthWrites.isEmpty && negative.rate == 44_100 && negative.depth == 32
        print("negative: \(negativeOK ? "PASS" : "FAIL") rateWrites=\(negative.rateWrites) depthWrites=\(negative.depthWrites) final=\(negative.rate)/\(negative.depth)")

        let soloPositive = Replay.solo()
        for _ in 0..<2 {
            soloPositive.confirm(sampleRate: 192_000, bitDepth: 24, expectedTrackIdentifier: "track-1")
        }
        soloPositive.clock.run()
        let soloPositiveOK = soloPositive.resolver.liveQueryCount == 1
            && soloPositive.resolver.directQueryCount == 1
            && soloPositive.rateWrites == [192_000]
            && soloPositive.depthWrites == [24]
        print("soloPositive: \(soloPositiveOK ? "PASS" : "FAIL") queries=\(soloPositive.resolver.liveQueryCount) direct=\(soloPositive.resolver.directQueryCount) rateWrites=\(soloPositive.rateWrites) depthWrites=\(soloPositive.depthWrites)")

        let soloNegative = Replay.solo { $0.resolver.targetPlaying = false }
        soloNegative.confirm(sampleRate: 192_000, bitDepth: 24)
        soloNegative.clock.run()
        let soloNegativeOK = soloNegative.resolver.liveQueryCount == 1
            && soloNegative.resolver.directQueryCount == 0
            && soloNegative.rateWrites.isEmpty
            && soloNegative.depthWrites.isEmpty
            && soloNegative.rate == 48_000
            && soloNegative.depth == 32
            && soloNegative.arbitrationConfirmedSinglePlayer == nil
            && soloNegative.arbitrationEvaluatedAt == nil
        print("soloNegative: \(soloNegativeOK ? "PASS" : "FAIL") queries=\(soloNegative.resolver.liveQueryCount) direct=\(soloNegative.resolver.directQueryCount) rateWrites=\(soloNegative.rateWrites) depthWrites=\(soloNegative.depthWrites) final=\(soloNegative.rate)/\(soloNegative.depth)")

        let soloTrackChanged = Replay.solo { $0.resolver.targetSameTrack = false }
        soloTrackChanged.confirm(sampleRate: 96_000, bitDepth: 24)
        soloTrackChanged.clock.run()
        let soloTrackChangedOK = soloTrackChanged.resolver.liveQueryCount == 1
            && soloTrackChanged.resolver.directQueryCount == 1
            && soloTrackChanged.rateWrites.isEmpty
            && soloTrackChanged.depthWrites.isEmpty
            && soloTrackChanged.rate == 48_000
            && soloTrackChanged.depth == 32
            && soloTrackChanged.arbitrationConfirmedSinglePlayer == nil
            && soloTrackChanged.arbitrationEvaluatedAt == nil
        print("soloTrackChanged: \(soloTrackChangedOK ? "PASS" : "FAIL") queries=\(soloTrackChanged.resolver.liveQueryCount) direct=\(soloTrackChanged.resolver.directQueryCount) rateWrites=\(soloTrackChanged.rateWrites) depthWrites=\(soloTrackChanged.depthWrites) final=\(soloTrackChanged.rate)/\(soloTrackChanged.depth)")

        let mixedTrackChanged = Replay(rate: 48_000, depth: 32)
        mixedTrackChanged.arbitrationConfirmedSinglePlayer = target
        mixedTrackChanged.arbitrationEvaluatedAt = 0
        mixedTrackChanged.resolver.peerDelay = 0.01
        mixedTrackChanged.resolver.targetPlaying = true
        mixedTrackChanged.resolver.targetSameTrack = false
        mixedTrackChanged.confirm(sampleRate: 96_000, bitDepth: 24)
        mixedTrackChanged.clock.run()
        let mixedTrackChangedOK = mixedTrackChanged.resolver.directQueryCount == 1
            && mixedTrackChanged.rateWrites.isEmpty
            && mixedTrackChanged.depthWrites.isEmpty
            && mixedTrackChanged.rate == 48_000
            && mixedTrackChanged.depth == 32
        print("mixedTrackChanged: \(mixedTrackChangedOK ? "PASS" : "FAIL") direct=\(mixedTrackChanged.resolver.directQueryCount) rateWrites=\(mixedTrackChanged.rateWrites) depthWrites=\(mixedTrackChanged.depthWrites) final=\(mixedTrackChanged.rate)/\(mixedTrackChanged.depth)")

        let soloIdenticalMetadataChangedVersion = Replay.solo {
            $0.resolver.targetSameTrack = true
            $0.resolver.liveTrackID = "track-48k"
            $0.resolver.liveSampleRate = 48_000
        }
        soloIdenticalMetadataChangedVersion.confirm(
            sampleRate: 96_000,
            bitDepth: 24,
            expectedTrackIdentifier: "track-96k",
            sampleRateMatchMode: .requireExact
        )
        soloIdenticalMetadataChangedVersion.clock.run()
        let soloIdenticalMetadataChangedVersionOK = soloIdenticalMetadataChangedVersion.resolver.directQueryCount == 1
            && soloIdenticalMetadataChangedVersion.rateWrites.isEmpty
            && soloIdenticalMetadataChangedVersion.depthWrites.isEmpty
            && soloIdenticalMetadataChangedVersion.rate == 48_000
        print("soloIdenticalMetadataChangedVersion: \(soloIdenticalMetadataChangedVersionOK ? "PASS" : "FAIL") direct=\(soloIdenticalMetadataChangedVersion.resolver.directQueryCount) rateWrites=\(soloIdenticalMetadataChangedVersion.rateWrites) final=\(soloIdenticalMetadataChangedVersion.rate)")

        let otherOutputOwnsNowPlaying = Replay.solo {
            $0.resolver.usesDirectPlayerQuery = true
            $0.resolver.nowPlayingOwner = "tv.danmaku.bilianimex"
            $0.resolver.liveTrackID = "track-96k"
            $0.resolver.liveSampleRate = 96_000
        }
        otherOutputOwnsNowPlaying.confirm(
            sampleRate: 96_000,
            bitDepth: 24,
            expectedTrackIdentifier: "track-96k",
            sampleRateMatchMode: .requireExact
        )
        otherOutputOwnsNowPlaying.clock.run()
        let otherOutputOwnsNowPlayingOK = otherOutputOwnsNowPlaying.resolver.directQueryCount == 1
            && otherOutputOwnsNowPlaying.rateWrites == [96_000]
            && otherOutputOwnsNowPlaying.depthWrites == [24]
            && otherOutputOwnsNowPlaying.rate == 96_000
        print("otherOutputOwnsNowPlaying: \(otherOutputOwnsNowPlayingOK ? "PASS" : "FAIL") direct=\(otherOutputOwnsNowPlaying.resolver.directQueryCount) rateWrites=\(otherOutputOwnsNowPlaying.rateWrites) final=\(otherOutputOwnsNowPlaying.rate)")

        let decoderLogFallbackMismatch = Replay.solo(rate: 48_000, depth: 24) {
            $0.resolver.liveTrackID = "ID-B"
            $0.resolver.liveSampleRate = 48_000
        }
        decoderLogFallbackMismatch.confirm(
            sampleRate: 96_000,
            bitDepth: 24,
            sampleRateMatchMode: .rejectMismatchIfReported,
            recordDepth: false
        )
        decoderLogFallbackMismatch.clock.run()
        let decoderLogFallbackMismatchOK = decoderLogFallbackMismatch.resolver.directQueryCount == 1
            && decoderLogFallbackMismatch.rateWrites.isEmpty
            && decoderLogFallbackMismatch.rate == 48_000
        print("decoderLogFallbackMismatch: \(decoderLogFallbackMismatchOK ? "PASS" : "FAIL") direct=\(decoderLogFallbackMismatch.resolver.directQueryCount) rateWrites=\(decoderLogFallbackMismatch.rateWrites)")

        let decoderLogFallbackStillMissing = Replay.solo(rate: 48_000, depth: 24) {
            $0.resolver.liveTrackID = nil
            $0.resolver.liveSampleRate = nil
        }
        decoderLogFallbackStillMissing.confirm(
            sampleRate: 96_000,
            bitDepth: 24,
            sampleRateMatchMode: .rejectMismatchIfReported,
            recordDepth: false
        )
        decoderLogFallbackStillMissing.clock.run()
        let decoderLogFallbackStillMissingOK = decoderLogFallbackStillMissing.resolver.directQueryCount == 1
            && decoderLogFallbackStillMissing.rateWrites == [96_000]
            && decoderLogFallbackStillMissing.rate == 96_000
        print("decoderLogFallbackStillMissing: \(decoderLogFallbackStillMissingOK ? "PASS" : "FAIL") direct=\(decoderLogFallbackStillMissing.resolver.directQueryCount) rateWrites=\(decoderLogFallbackStillMissing.rateWrites)")

        let atmosFormatLogPreserved = Replay.solo(rate: 44_100, depth: 24) {
            $0.resolver.liveTrackID = "atmos-1"
            $0.resolver.liveSampleRate = 96_000
        }
        atmosFormatLogPreserved.confirm(
            sampleRate: 48_000,
            bitDepth: 24,
            expectedTrackIdentifier: "atmos-1",
            sampleRateMatchMode: .ignore,
            recordDepth: false
        )
        atmosFormatLogPreserved.clock.run()
        let atmosFormatLogPreservedOK = atmosFormatLogPreserved.resolver.directQueryCount == 1
            && atmosFormatLogPreserved.rateWrites == [48_000]
            && atmosFormatLogPreserved.rate == 48_000
        print("atmosFormatLogPreserved: \(atmosFormatLogPreservedOK ? "PASS" : "FAIL") direct=\(atmosFormatLogPreserved.resolver.directQueryCount) rateWrites=\(atmosFormatLogPreserved.rateWrites)")

        let pcmFormatLogMismatch = Replay.solo(rate: 48_000, depth: 24) {
            $0.resolver.liveTrackID = "ID-B"
            $0.resolver.liveSampleRate = 48_000
        }
        pcmFormatLogMismatch.confirm(
            sampleRate: 96_000,
            bitDepth: 24,
            sampleRateMatchMode: .rejectMismatchIfReported,
            recordDepth: false
        )
        pcmFormatLogMismatch.clock.run()
        let pcmFormatLogMismatchOK = pcmFormatLogMismatch.resolver.directQueryCount == 1
            && pcmFormatLogMismatch.rateWrites.isEmpty
            && pcmFormatLogMismatch.rate == 48_000
        print("pcmFormatLogMismatch: \(pcmFormatLogMismatchOK ? "PASS" : "FAIL") direct=\(pcmFormatLogMismatch.resolver.directQueryCount) rateWrites=\(pcmFormatLogMismatch.rateWrites)")

        let discoveredIDTriggersRecollection = Replay.solo(rate: 48_000, depth: 24) {
            $0.resolver.liveTrackID = "ID-B"
            $0.resolver.liveSampleRate = nil
        }
        discoveredIDTriggersRecollection.confirm(
            sampleRate: 96_000,
            bitDepth: 24,
            generation: 1,
            sampleRateMatchMode: .rejectMismatchIfReported,
            recordDepth: false
        )
        discoveredIDTriggersRecollection.clock.run()
        let firstRecollectionStopped = discoveredIDTriggersRecollection.rateWrites.isEmpty
            && discoveredIDTriggersRecollection.rate == 48_000
            && discoveredIDTriggersRecollection.discoveredTrackIdentifiers == ["ID-B"]
        discoveredIDTriggersRecollection.confirm(
            sampleRate: 88_200,
            bitDepth: 24,
            generation: 2,
            expectedTrackIdentifier: "ID-B",
            sampleRateMatchMode: .rejectMismatchIfReported,
            recordDepth: false
        )
        discoveredIDTriggersRecollection.clock.run()
        let discoveredIDTriggersRecollectionOK = firstRecollectionStopped
            && discoveredIDTriggersRecollection.rateWrites == [88_200]
            && discoveredIDTriggersRecollection.rate == 88_200
        print("discoveredIDTriggersRecollection: \(discoveredIDTriggersRecollectionOK ? "PASS" : "FAIL") discovered=\(discoveredIDTriggersRecollection.discoveredTrackIdentifiers) rateWrites=\(discoveredIDTriggersRecollection.rateWrites)")

        let atmosDiscoveredIDTriggersRecollection = Replay.solo(rate: 96_000, depth: 24) {
            $0.resolver.liveTrackID = "ID-B"
            $0.resolver.liveSampleRate = nil
        }
        atmosDiscoveredIDTriggersRecollection.confirm(
            sampleRate: 48_000,
            bitDepth: 24,
            sampleRateMatchMode: .ignore,
            recordDepth: false
        )
        atmosDiscoveredIDTriggersRecollection.clock.run()
        let atmosDiscoveredIDTriggersRecollectionOK = atmosDiscoveredIDTriggersRecollection.rateWrites.isEmpty
            && atmosDiscoveredIDTriggersRecollection.rate == 96_000
            && atmosDiscoveredIDTriggersRecollection.discoveredTrackIdentifiers == ["ID-B"]
        print("atmosDiscoveredIDTriggersRecollection: \(atmosDiscoveredIDTriggersRecollectionOK ? "PASS" : "FAIL") discovered=\(atmosDiscoveredIDTriggersRecollection.discoveredTrackIdentifiers) rateWrites=\(atmosDiscoveredIDTriggersRecollection.rateWrites)")

        let atmosDiscoveredIDWithLive96TriggersRecollection = Replay.solo(rate: 96_000, depth: 24) {
            $0.resolver.liveTrackID = "ID-B"
            $0.resolver.liveSampleRate = 96_000
        }
        atmosDiscoveredIDWithLive96TriggersRecollection.confirm(
            sampleRate: 48_000,
            bitDepth: 24,
            sampleRateMatchMode: .ignore,
            recordDepth: false
        )
        atmosDiscoveredIDWithLive96TriggersRecollection.clock.run()
        let atmosDiscoveredIDWithLive96TriggersRecollectionOK = atmosDiscoveredIDWithLive96TriggersRecollection.rateWrites.isEmpty
            && atmosDiscoveredIDWithLive96TriggersRecollection.rate == 96_000
            && atmosDiscoveredIDWithLive96TriggersRecollection.discoveredTrackIdentifiers == ["ID-B"]
        print("atmosDiscoveredIDWithLive96TriggersRecollection: \(atmosDiscoveredIDWithLive96TriggersRecollectionOK ? "PASS" : "FAIL") discovered=\(atmosDiscoveredIDWithLive96TriggersRecollection.discoveredTrackIdentifiers) rateWrites=\(atmosDiscoveredIDWithLive96TriggersRecollection.rateWrites)")

        let allPassed = [
            positiveOK,
            negativeOK,
            soloPositiveOK,
            soloNegativeOK,
            soloTrackChangedOK,
            mixedTrackChangedOK,
            soloIdenticalMetadataChangedVersionOK,
            otherOutputOwnsNowPlayingOK,
            decoderLogFallbackMismatchOK,
            decoderLogFallbackStillMissingOK,
            atmosFormatLogPreservedOK,
            pcmFormatLogMismatchOK,
            discoveredIDTriggersRecollectionOK,
            atmosDiscoveredIDTriggersRecollectionOK,
            atmosDiscoveredIDWithLive96TriggersRecollectionOK
        ].allSatisfy { $0 }
        if !allPassed { exit(1) }
    }
}
