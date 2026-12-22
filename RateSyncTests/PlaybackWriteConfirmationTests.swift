import CoreAudio
import XCTest

final class PlaybackWriteConfirmationTests: XCTestCase {
    private let target = PlayerProfile.appleMusic.bundleIdentifier
    private let peer = PlayerProfile.spotify.bundleIdentifier
    private let deviceID: AudioObjectID = 1

    private final class VirtualClock {
        var time: TimeInterval = 0
        private var events: [(TimeInterval, Int, () -> Void)] = []
        private var sequence = 0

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

    private final class MockResolver {
        let clock: VirtualClock
        let target: String
        var targetPlaying = true
        var targetSameTrack = true
        var liveTrackID: String? = "track-1"
        var liveSampleRate: Double?
        var nowPlayingOwner: String
        var usesDirectPlayerQuery = true
        var peerDelay: TimeInterval = 0.32
        var liveQueryCount = 0
        var directQueryCount = 0

        init(clock: VirtualClock, target: String) {
            self.clock = clock
            self.target = target
            self.nowPlayingOwner = target
        }

        func resolvePlaybackStatus(
            for player: String,
            activeProcessIDs _: Set<Int32>,
            hasOtherAudioSource _: Bool,
            completion: @escaping (PlaybackWriteConfirmationCoordinator.PlaybackStatus) -> Void
        ) {
            liveQueryCount += 1
            clock.schedule(clock.time + (player == target ? 0.02 : peerDelay)) { [self] in
                completion(player == target ? (targetPlaying ? .playing : .paused) : .paused)
            }
        }

        func resolveDirectTrackPlaybackStatus(
            for player: String,
            activeProcessIDs _: Set<Int32>,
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

    private final class ConfirmationHarness {
        let clock = VirtualClock()
        let resolver: MockResolver
        let coordinator = PlaybackWriteConfirmationCoordinator()
        let target: String
        let deviceID: AudioObjectID
        var processes: [PlaybackWriteConfirmationCoordinator.ProcessSnapshot]
        var queryGeneration: UInt64 = 1
        var resolvedPlaybackStatuses: [String: PlaybackWriteConfirmationCoordinator.PlaybackStatus] = [:]
        var arbitrationConfirmedSinglePlayer: String?
        var arbitrationEvaluatedAt: TimeInterval?
        var discoveredTrackIdentifiers: [String] = []
        var rejections: [(bundleID: String, status: PlaybackWriteConfirmationCoordinator.PlaybackStatus, hasOtherAudioSource: Bool)] = []
        var rateWrites: [Double] = []
        var depthWrites: [Int] = []
        var rate: Double
        var depth: Int

        init(
            target: String,
            deviceID: AudioObjectID,
            processes: [PlaybackWriteConfirmationCoordinator.ProcessSnapshot],
            rate: Double = 44_100.0,
            depth: Int = 32
        ) {
            self.target = target
            self.deviceID = deviceID
            self.processes = processes
            self.rate = rate
            self.depth = depth
            self.resolver = MockResolver(clock: clock, target: target)
        }

        private static func audioSnapshots(
            from snapshots: [PlaybackWriteConfirmationCoordinator.ProcessSnapshot]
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
                deviceID: deviceID,
                generation: generation,
                sourceSampleRate: sampleRate,
                sourceBitDepth: bitDepth,
                expectedTrackIdentifier: expectedTrackIdentifier,
                sampleRateMatchMode: sampleRateMatchMode,
                maxLiveAnswerAge: PlaybackWriteAuthorityPolicy.maxLiveAnswerAge
            )
            let environment = PlaybackWriteConfirmationCoordinator.Environment(
                now: { [clock] in clock.time },
                dispatchToQueue: { [clock] action in clock.schedule(clock.time, action) },
                scheduleAfter: { [clock] delay, action in clock.schedule(clock.time + delay, action) },
                currentProcesses: { [weak self] in self?.processes ?? [] },
                registeredActivePlayers: { processes, controlledDeviceID in
                    MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(
                        processes: Self.audioSnapshots(from: processes),
                        controlledDeviceID: controlledDeviceID
                    )
                },
                activeOutputPIDs: { processes, controlledDeviceID in
                    PlaybackWriteAuthorityPolicy.activeOutputPIDs(
                        in: Self.audioSnapshots(from: processes),
                        on: controlledDeviceID
                    )
                },
                canWriteFormatForPlayer: { player, activePlayers, _, _ in activePlayers.contains(player) },
                currentQueryGeneration: { [weak self] in self?.queryGeneration ?? 0 },
                isQueryResultValid: { [weak self] gen in gen == self?.queryGeneration },
                isExpectedTrackCurrent: { true },
                controlledDeviceID: { [deviceID] in deviceID },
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
                onRejected: { [weak self] bundleID, targetStatus, hasOtherAudioSource in
                    guard let self else { return }
                    self.resolvedPlaybackStatuses[bundleID] = targetStatus
                    self.arbitrationConfirmedSinglePlayer = nil
                    self.arbitrationEvaluatedAt = nil
                    self.rejections.append((bundleID, targetStatus, hasOtherAudioSource))
                }
            )
            coordinator.confirm(request, environment: environment)
        }
    }

    private func process(_ bundleID: String, pid: Int32) -> PlaybackWriteConfirmationCoordinator.ProcessSnapshot {
        PlaybackWriteConfirmationCoordinator.ProcessSnapshot(
            pid: pid,
            bundleIdentifier: bundleID,
            isRunningOutput: true,
            outputDeviceIDs: [deviceID]
        )
    }

    private func makeMixedHarness(rate: Double = 44_100, depth: Int = 32) -> ConfirmationHarness {
        ConfirmationHarness(
            target: target,
            deviceID: deviceID,
            processes: [process(target, pid: 101), process(peer, pid: 202)],
            rate: rate,
            depth: depth
        )
    }

    private func makeSoloHarness(
        rate: Double = 48_000,
        depth: Int = 32,
        configure: (ConfirmationHarness) -> Void = { _ in }
    ) -> ConfirmationHarness {
        let harness = ConfirmationHarness(
            target: target,
            deviceID: deviceID,
            processes: [process(target, pid: 101)],
            rate: rate,
            depth: depth
        )
        harness.arbitrationConfirmedSinglePlayer = target
        harness.arbitrationEvaluatedAt = 0
        harness.resolver.targetPlaying = true
        configure(harness)
        return harness
    }

    func testPositiveConfirmsAndAppliesFormatWrite() {
        let harness = makeMixedHarness()
        harness.confirm(sampleRate: 96_000, bitDepth: 24, expectedTrackIdentifier: "track-1")
        harness.clock.run()

        XCTAssertEqual(harness.rateWrites, [96_000])
        XCTAssertEqual(harness.depthWrites, [24])
        XCTAssertEqual(harness.rate, 96_000)
        XCTAssertEqual(harness.depth, 24)
        XCTAssertFalse(harness.coordinator.isCheckPending)
    }

    func testNegativeRejectsWhenTargetPausesAfterFirstReply() {
        let harness = makeMixedHarness()
        harness.clock.schedule(0.105) { harness.resolver.targetPlaying = false }
        harness.confirm(sampleRate: 96_000, bitDepth: 24, expectedTrackIdentifier: "track-1")
        harness.clock.run()

        XCTAssertTrue(harness.rateWrites.isEmpty)
        XCTAssertTrue(harness.depthWrites.isEmpty)
        XCTAssertEqual(harness.rate, 44_100)
        XCTAssertEqual(harness.depth, 32)
        XCTAssertFalse(harness.coordinator.isCheckPending)
    }

    func testSoloPositiveDeduplicatesConcurrentChecksAndAppliesFormatWrite() {
        let harness = makeSoloHarness()
        for _ in 0..<2 {
            harness.confirm(sampleRate: 192_000, bitDepth: 24, expectedTrackIdentifier: "track-1")
        }
        harness.clock.run()

        XCTAssertEqual(harness.resolver.liveQueryCount, 1)
        XCTAssertEqual(harness.resolver.directQueryCount, 1)
        XCTAssertEqual(harness.rateWrites, [192_000])
        XCTAssertEqual(harness.depthWrites, [24])
        XCTAssertFalse(harness.coordinator.isCheckPending)
    }

    func testSoloNegativeSkipsDirectQueryAndClearsArbitrationState() {
        let harness = makeSoloHarness { $0.resolver.targetPlaying = false }
        harness.confirm(sampleRate: 192_000, bitDepth: 24)
        harness.clock.run()

        XCTAssertEqual(harness.resolver.liveQueryCount, 1)
        XCTAssertEqual(harness.resolver.directQueryCount, 0)
        XCTAssertTrue(harness.rateWrites.isEmpty)
        XCTAssertTrue(harness.depthWrites.isEmpty)
        XCTAssertEqual(harness.rate, 48_000)
        XCTAssertEqual(harness.depth, 32)
        XCTAssertNil(harness.arbitrationConfirmedSinglePlayer)
        XCTAssertNil(harness.arbitrationEvaluatedAt)
        XCTAssertFalse(harness.coordinator.isCheckPending)
    }

    func testSoloTrackChangedRejectsAndClearsArbitrationState() {
        let harness = makeSoloHarness { $0.resolver.targetSameTrack = false }
        harness.confirm(sampleRate: 96_000, bitDepth: 24)
        harness.clock.run()

        XCTAssertEqual(harness.resolver.liveQueryCount, 1)
        XCTAssertEqual(harness.resolver.directQueryCount, 1)
        XCTAssertTrue(harness.rateWrites.isEmpty)
        XCTAssertTrue(harness.depthWrites.isEmpty)
        XCTAssertEqual(harness.rate, 48_000)
        XCTAssertEqual(harness.depth, 32)
        XCTAssertNil(harness.arbitrationConfirmedSinglePlayer)
        XCTAssertNil(harness.arbitrationEvaluatedAt)
        XCTAssertFalse(harness.coordinator.isCheckPending)
    }

    func testMixedTrackChangedRejectsBeforeApplyingFormatWrite() {
        let harness = makeMixedHarness(rate: 48_000, depth: 32)
        harness.arbitrationConfirmedSinglePlayer = target
        harness.arbitrationEvaluatedAt = 0
        harness.resolver.peerDelay = 0.01
        harness.resolver.targetPlaying = true
        harness.resolver.targetSameTrack = false
        harness.confirm(sampleRate: 96_000, bitDepth: 24)
        harness.clock.run()

        XCTAssertEqual(harness.resolver.directQueryCount, 1)
        XCTAssertTrue(harness.rateWrites.isEmpty)
        XCTAssertTrue(harness.depthWrites.isEmpty)
        XCTAssertEqual(harness.rate, 48_000)
        XCTAssertEqual(harness.depth, 32)
        XCTAssertFalse(harness.coordinator.isCheckPending)
    }

    func testSoloIdenticalMetadataChangedVersionRejectsOnExactRateMismatch() {
        let harness = makeSoloHarness {
            $0.resolver.targetSameTrack = true
            $0.resolver.liveTrackID = "track-48k"
            $0.resolver.liveSampleRate = 48_000
        }
        harness.confirm(
            sampleRate: 96_000,
            bitDepth: 24,
            expectedTrackIdentifier: "track-96k",
            sampleRateMatchMode: .requireExact
        )
        harness.clock.run()

        XCTAssertEqual(harness.resolver.directQueryCount, 1)
        XCTAssertTrue(harness.rateWrites.isEmpty)
        XCTAssertTrue(harness.depthWrites.isEmpty)
        XCTAssertEqual(harness.rate, 48_000)
        XCTAssertFalse(harness.coordinator.isCheckPending)
    }

    func testOtherOutputOwnsNowPlayingStillAllowsDirectPlayerQueryWrite() {
        let harness = makeSoloHarness {
            $0.resolver.usesDirectPlayerQuery = true
            $0.resolver.nowPlayingOwner = "tv.danmaku.bilianimex"
            $0.resolver.liveTrackID = "track-96k"
            $0.resolver.liveSampleRate = 96_000
        }
        harness.confirm(
            sampleRate: 96_000,
            bitDepth: 24,
            expectedTrackIdentifier: "track-96k",
            sampleRateMatchMode: .requireExact
        )
        harness.clock.run()

        XCTAssertEqual(harness.resolver.directQueryCount, 1)
        XCTAssertEqual(harness.rateWrites, [96_000])
        XCTAssertEqual(harness.depthWrites, [24])
        XCTAssertEqual(harness.rate, 96_000)
        XCTAssertFalse(harness.coordinator.isCheckPending)
    }

    func testDecoderLogFallbackMismatchRejectsWhenReportedRateDiffers() {
        let harness = makeSoloHarness(rate: 48_000, depth: 24) {
            $0.resolver.liveTrackID = "ID-B"
            $0.resolver.liveSampleRate = 48_000
        }
        harness.confirm(
            sampleRate: 96_000,
            bitDepth: 24,
            sampleRateMatchMode: .rejectMismatchIfReported,
            recordDepth: false
        )
        harness.clock.run()

        XCTAssertEqual(harness.resolver.directQueryCount, 1)
        XCTAssertTrue(harness.rateWrites.isEmpty)
        XCTAssertEqual(harness.rate, 48_000)
        XCTAssertFalse(harness.coordinator.isCheckPending)
    }

    func testDecoderLogFallbackStillMissingAllowsWriteWhenNoTrackOrRateAvailable() {
        let harness = makeSoloHarness(rate: 48_000, depth: 24) {
            $0.resolver.liveTrackID = nil
            $0.resolver.liveSampleRate = nil
        }
        harness.confirm(
            sampleRate: 96_000,
            bitDepth: 24,
            sampleRateMatchMode: .rejectMismatchIfReported,
            recordDepth: false
        )
        harness.clock.run()

        XCTAssertEqual(harness.resolver.directQueryCount, 1)
        XCTAssertEqual(harness.rateWrites, [96_000])
        XCTAssertEqual(harness.rate, 96_000)
        XCTAssertFalse(harness.coordinator.isCheckPending)
    }

    func testAtmosFormatLogPreservedAllowsWriteWhenSampleRateMatchIgnored() {
        let harness = makeSoloHarness(rate: 44_100, depth: 24) {
            $0.resolver.liveTrackID = "atmos-1"
            $0.resolver.liveSampleRate = 96_000
        }
        harness.confirm(
            sampleRate: 48_000,
            bitDepth: 24,
            expectedTrackIdentifier: "atmos-1",
            sampleRateMatchMode: .ignore,
            recordDepth: false
        )
        harness.clock.run()

        XCTAssertEqual(harness.resolver.directQueryCount, 1)
        XCTAssertEqual(harness.rateWrites, [48_000])
        XCTAssertEqual(harness.rate, 48_000)
        XCTAssertFalse(harness.coordinator.isCheckPending)
    }

    func testPCMFormatLogMismatchRejectsWhenReportedRateDiffers() {
        let harness = makeSoloHarness(rate: 48_000, depth: 24) {
            $0.resolver.liveTrackID = "ID-B"
            $0.resolver.liveSampleRate = 48_000
        }
        harness.confirm(
            sampleRate: 96_000,
            bitDepth: 24,
            sampleRateMatchMode: .rejectMismatchIfReported,
            recordDepth: false
        )
        harness.clock.run()

        XCTAssertEqual(harness.resolver.directQueryCount, 1)
        XCTAssertTrue(harness.rateWrites.isEmpty)
        XCTAssertEqual(harness.rate, 48_000)
        XCTAssertFalse(harness.coordinator.isCheckPending)
    }

    func testDiscoveredIDTriggersRecollectionThenConfirmsMatchingTrack() {
        let harness = makeSoloHarness(rate: 48_000, depth: 24) {
            $0.resolver.liveTrackID = "ID-B"
            $0.resolver.liveSampleRate = nil
        }
        harness.confirm(
            sampleRate: 96_000,
            bitDepth: 24,
            generation: 1,
            sampleRateMatchMode: .rejectMismatchIfReported,
            recordDepth: false
        )
        harness.clock.run()

        XCTAssertTrue(harness.rateWrites.isEmpty)
        XCTAssertEqual(harness.rate, 48_000)
        XCTAssertEqual(harness.discoveredTrackIdentifiers, ["ID-B"])

        harness.confirm(
            sampleRate: 88_200,
            bitDepth: 24,
            generation: 2,
            expectedTrackIdentifier: "ID-B",
            sampleRateMatchMode: .rejectMismatchIfReported,
            recordDepth: false
        )
        harness.clock.run()

        XCTAssertEqual(harness.rateWrites, [88_200])
        XCTAssertEqual(harness.rate, 88_200)
        XCTAssertFalse(harness.coordinator.isCheckPending)
    }

    func testAtmosDiscoveredIDTriggersRecollectionWithoutWrite() {
        let harness = makeSoloHarness(rate: 96_000, depth: 24) {
            $0.resolver.liveTrackID = "ID-B"
            $0.resolver.liveSampleRate = nil
        }
        harness.confirm(
            sampleRate: 48_000,
            bitDepth: 24,
            sampleRateMatchMode: .ignore,
            recordDepth: false
        )
        harness.clock.run()

        XCTAssertTrue(harness.rateWrites.isEmpty)
        XCTAssertEqual(harness.rate, 96_000)
        XCTAssertEqual(harness.discoveredTrackIdentifiers, ["ID-B"])
        XCTAssertFalse(harness.coordinator.isCheckPending)
    }

    func testAtmosDiscoveredIDWithLive96TriggersRecollectionWithoutWrite() {
        let harness = makeSoloHarness(rate: 96_000, depth: 24) {
            $0.resolver.liveTrackID = "ID-B"
            $0.resolver.liveSampleRate = 96_000
        }
        harness.confirm(
            sampleRate: 48_000,
            bitDepth: 24,
            sampleRateMatchMode: .ignore,
            recordDepth: false
        )
        harness.clock.run()

        XCTAssertTrue(harness.rateWrites.isEmpty)
        XCTAssertEqual(harness.rate, 96_000)
        XCTAssertEqual(harness.discoveredTrackIdentifiers, ["ID-B"])
        XCTAssertFalse(harness.coordinator.isCheckPending)
    }

    func testTimeoutRejectsOnceAndIgnoresLateBatchReplies() {
        let harness = makeMixedHarness()
        harness.resolver.peerDelay = 3.0
        harness.confirm(sampleRate: 96_000, bitDepth: 24, expectedTrackIdentifier: "track-1")
        harness.clock.run()

        XCTAssertTrue(harness.rateWrites.isEmpty)
        XCTAssertTrue(harness.depthWrites.isEmpty)
        XCTAssertEqual(harness.rate, 44_100)
        XCTAssertEqual(harness.depth, 32)
        XCTAssertFalse(harness.coordinator.isCheckPending)
        XCTAssertEqual(harness.rejections.count, 1)
        XCTAssertEqual(harness.rejections.first?.bundleID, target)
        XCTAssertEqual(harness.rejections.first?.status, .unknown)
        XCTAssertEqual(harness.rejections.first?.hasOtherAudioSource, true)
    }
}
