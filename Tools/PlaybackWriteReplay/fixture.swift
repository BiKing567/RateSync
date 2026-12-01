import Foundation

typealias AudioObjectID = Int
enum PlayerPlaybackStatus { case playing, paused, stopped, unknown }
struct MediaTrack {}
struct CMPlayerStats { let sampleRate: Double; let bitDepth: Int }
struct AudioDevice { let id: AudioObjectID }
struct AudioProcess {
    let bundleIdentifier: String
    let pid: Int
    let isRunningOutput = true
    let outputDeviceIDs: Set<AudioObjectID> = [1]
}
let target = "com.apple.Music"
let peer = "com.spotify.client"
final class Clock {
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
final class Queue {
    let clock: Clock
    init(_ clock: Clock) { self.clock = clock }
    func asyncAfter(deadline: TimeInterval, execute: @escaping () -> Void) { clock.schedule(deadline, execute) }
}
final class SimGroup {
    var count = 0
    var callback: (() -> Void)?
    init(clock: Clock) {}
    func enter() { count += 1 }
    func leave() { count -= 1; if count == 0 { callback?() } }
    func notify(queue: Queue, execute: @escaping () -> Void) {
        callback = { queue.clock.schedule(queue.clock.time, execute) }
        if count == 0 { callback?() }
    }
}
final class Monitor {
    var processes: [AudioProcess]
    init(processes: [AudioProcess] = [AudioProcess(bundleIdentifier: target, pid: 101), AudioProcess(bundleIdentifier: peer, pid: 202)]) {
        self.processes = processes
    }
    func currentAudioProcesses() -> [AudioProcess] { processes }
}
enum SampleRateMatchMode: Equatable {
    case ignore
    case requireExact
    case rejectMismatchIfReported
}

enum MultiPlayerArbitrationPolicy {
    static func registeredPlayersWithActiveOutput(processes: [AudioProcess], controlledDeviceID: Int) -> Set<String> {
        Set(processes.filter { $0.isRunningOutput && $0.outputDeviceIDs.contains(controlledDeviceID) }.map(\.bundleIdentifier))
    }
}
enum PlaybackWriteAuthorityPolicy {
    static let maxLiveAnswerAge: TimeInterval = 0.35
    static func activeOutputPIDs(in processes: [AudioProcess], on device: Int) -> Set<Int> {
        Set(processes.filter { $0.isRunningOutput && $0.outputDeviceIDs.contains(device) }.map(\.pid))
    }
}
final class Resolver {
    let clock: Clock
    var targetPlaying = true
    var targetSameTrack = true
    var liveTrackID: String? = "track-1"
    var liveSampleRate: Double? = nil
    var nowPlayingOwner: String = target
    var usesDirectPlayerQuery = true
    var peerDelay: TimeInterval = 0.32
    var liveQueryCount = 0
    var directQueryCount = 0
    init(_ clock: Clock) { self.clock = clock }
    func resolvePlaybackStatus(for player: String, activeProcessIDs: Set<Int>, latestRecord: Int?, hasOtherAudioSource: Bool, requiresLiveEvidence: Bool, completion: @escaping (PlayerPlaybackStatus) -> Void) {
        liveQueryCount += 1
        clock.schedule(clock.time + (player == target ? 0.02 : peerDelay)) { [self] in
            completion(player == target ? (targetPlaying ? .playing : .paused) : .paused)
        }
    }
    func resolveDirectTrackPlaybackStatus(
        for player: String,
        activeProcessIDs: Set<Int>,
        latestRecord: Int?,
        expectedTrackIdentifier: String? = nil,
        expectedSampleRate: Double? = nil,
        sampleRateMatchMode: SampleRateMatchMode = .ignore,
        onDiscoveredAppleMusicTrackIdentifier: ((String) -> Void)? = nil,
        completion: @escaping (PlayerPlaybackStatus) -> Void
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
                onDiscoveredAppleMusicTrackIdentifier?(liveID)
                completion(.unknown)
                return
            }
            completion(.playing)
        }
    }
}
final class Tracker {
    let queryGeneration = 1
    func isQueryResultValid(queryGen: Int) -> Bool { queryGen == queryGeneration }
}
final class Replay {
    let clock = Clock()
    lazy var processQueue = Queue(clock)
    lazy var playerPlaybackResolver = Resolver(clock)
    let audioProcessMonitor: Monitor
    let arbitrationTracker = Tracker()
    let defaultOutputDevice: AudioDevice? = AudioDevice(id: 1)
    let selectedOutputDevice: AudioDevice? = nil
    var controlledOutputDevice: AudioDevice? { selectedOutputDevice ?? defaultOutputDevice }
    var latestPlayerRecords: [String: Int] = [:]
    var pendingFormatWriteCheck: (id: UUID, generation: UInt64, rate: Double, depth: Int)?
    var resolvedPlaybackStatuses: [String: PlayerPlaybackStatus] = [:]
    var arbitrationConfirmedSinglePlayer: String?
    var arbitrationEvaluatedAt: TimeInterval?
    var discoveredTrackIdentifiers: [String] = []
    var rateWrites: [Double] = []
    var depthWrites: [Int] = []
    var rate: Double
    var depth: Int
    init(
        processes: [AudioProcess] = [AudioProcess(bundleIdentifier: target, pid: 101), AudioProcess(bundleIdentifier: peer, pid: 202)],
        rate: Double = 44_100.0,
        depth: Int = 32
    ) {
        self.audioProcessMonitor = Monitor(processes: processes)
        self.rate = rate
        self.depth = depth
    }
    func canWriteFormatForPlayer(_ player: String, activePlayers: Set<String>, processes: [AudioProcess], deviceID: Int) -> Bool { activePlayers.contains(player) }
    func isExpectedTrackCurrent(_ track: MediaTrack?, generation: UInt64) -> Bool { true }
    func invalidatePendingFormatWrites(reason: String) { pendingFormatWriteCheck = nil }
    func handleDiscoveredAppleMusicTrackIdentifier(_ trackID: String, expectedTrack: MediaTrack?) {
        pendingFormatWriteCheck = nil
        discoveredTrackIdentifiers.append(trackID)
    }
    // PRODUCTION_METHOD
    func run(pausesAfterFirstReply: Bool) {
        if pausesAfterFirstReply { clock.schedule(0.105) { self.playerPlaybackResolver.targetPlaying = false } }
        confirmPlaybackBeforeFormatWrite(bundleID: target, deviceID: 1, expectedTrack: nil, generation: 1, sourceFormat: CMPlayerStats(sampleRate: 96_000, bitDepth: 24), expectedTrackIdentifier: "track-1") {
            self.rate = 96_000
            self.depth = 24
            self.rateWrites.append(self.rate)
            self.depthWrites.append(self.depth)
        }
        clock.run()
    }
}
let positive = Replay()
positive.run(pausesAfterFirstReply: false)
let positiveOK = positive.rateWrites == [96_000] && positive.depthWrites == [24]
print("positive: \(positiveOK ? "PASS" : "FAIL") rateWrites=\(positive.rateWrites) depthWrites=\(positive.depthWrites) final=\(positive.rate)/\(positive.depth)")
let negative = Replay()
negative.run(pausesAfterFirstReply: true)
let negativeOK = negative.rateWrites.isEmpty && negative.depthWrites.isEmpty && negative.rate == 44_100 && negative.depth == 32
print("negative: \(negativeOK ? "PASS" : "FAIL") rateWrites=\(negative.rateWrites) depthWrites=\(negative.depthWrites) final=\(negative.rate)/\(negative.depth)")
let soloPositive = Replay(processes: [AudioProcess(bundleIdentifier: target, pid: 101)], rate: 48_000, depth: 32)
soloPositive.arbitrationConfirmedSinglePlayer = target
soloPositive.arbitrationEvaluatedAt = 0
soloPositive.playerPlaybackResolver.targetPlaying = true
for _ in 0..<2 {
    soloPositive.confirmPlaybackBeforeFormatWrite(bundleID: target, deviceID: 1, expectedTrack: nil, generation: 1, sourceFormat: CMPlayerStats(sampleRate: 192_000, bitDepth: 24), expectedTrackIdentifier: "track-1") {
        soloPositive.rate = 192_000
        soloPositive.depth = 24
        soloPositive.rateWrites.append(soloPositive.rate)
        soloPositive.depthWrites.append(soloPositive.depth)
    }
}
soloPositive.clock.run()
let soloPositiveOK = soloPositive.playerPlaybackResolver.liveQueryCount == 1
    && soloPositive.playerPlaybackResolver.directQueryCount == 1
    && soloPositive.rateWrites == [192_000]
    && soloPositive.depthWrites == [24]
print("soloPositive: \(soloPositiveOK ? "PASS" : "FAIL") queries=\(soloPositive.playerPlaybackResolver.liveQueryCount) direct=\(soloPositive.playerPlaybackResolver.directQueryCount) rateWrites=\(soloPositive.rateWrites) depthWrites=\(soloPositive.depthWrites)")
let soloNegative = Replay(processes: [AudioProcess(bundleIdentifier: target, pid: 101)], rate: 48_000, depth: 32)
soloNegative.arbitrationConfirmedSinglePlayer = target
soloNegative.arbitrationEvaluatedAt = 0
soloNegative.playerPlaybackResolver.targetPlaying = false
soloNegative.confirmPlaybackBeforeFormatWrite(bundleID: target, deviceID: 1, expectedTrack: nil, generation: 1, sourceFormat: CMPlayerStats(sampleRate: 192_000, bitDepth: 24)) {
    soloNegative.rate = 192_000
    soloNegative.depth = 24
    soloNegative.rateWrites.append(soloNegative.rate)
    soloNegative.depthWrites.append(soloNegative.depth)
}
soloNegative.clock.run()
let soloNegativeOK = soloNegative.playerPlaybackResolver.liveQueryCount == 1
    && soloNegative.playerPlaybackResolver.directQueryCount == 0
    && soloNegative.rateWrites.isEmpty
    && soloNegative.depthWrites.isEmpty
    && soloNegative.rate == 48_000
    && soloNegative.depth == 32
    && soloNegative.arbitrationConfirmedSinglePlayer == nil
    && soloNegative.arbitrationEvaluatedAt == nil
print("soloNegative: \(soloNegativeOK ? "PASS" : "FAIL") queries=\(soloNegative.playerPlaybackResolver.liveQueryCount) direct=\(soloNegative.playerPlaybackResolver.directQueryCount) rateWrites=\(soloNegative.rateWrites) depthWrites=\(soloNegative.depthWrites) final=\(soloNegative.rate)/\(soloNegative.depth)")
let soloTrackChanged = Replay(processes: [AudioProcess(bundleIdentifier: target, pid: 101)], rate: 48_000, depth: 32)
soloTrackChanged.arbitrationConfirmedSinglePlayer = target
soloTrackChanged.arbitrationEvaluatedAt = 0
soloTrackChanged.playerPlaybackResolver.targetPlaying = true
soloTrackChanged.playerPlaybackResolver.targetSameTrack = false
soloTrackChanged.confirmPlaybackBeforeFormatWrite(bundleID: target, deviceID: 1, expectedTrack: nil, generation: 1, sourceFormat: CMPlayerStats(sampleRate: 96_000, bitDepth: 24)) {
    soloTrackChanged.rate = 96_000
    soloTrackChanged.depth = 24
    soloTrackChanged.rateWrites.append(soloTrackChanged.rate)
    soloTrackChanged.depthWrites.append(soloTrackChanged.depth)
}
soloTrackChanged.clock.run()
let soloTrackChangedOK = soloTrackChanged.playerPlaybackResolver.liveQueryCount == 1
    && soloTrackChanged.playerPlaybackResolver.directQueryCount == 1
    && soloTrackChanged.rateWrites.isEmpty
    && soloTrackChanged.depthWrites.isEmpty
    && soloTrackChanged.rate == 48_000
    && soloTrackChanged.depth == 32
    && soloTrackChanged.arbitrationConfirmedSinglePlayer == nil
    && soloTrackChanged.arbitrationEvaluatedAt == nil
print("soloTrackChanged: \(soloTrackChangedOK ? "PASS" : "FAIL") queries=\(soloTrackChanged.playerPlaybackResolver.liveQueryCount) direct=\(soloTrackChanged.playerPlaybackResolver.directQueryCount) rateWrites=\(soloTrackChanged.rateWrites) depthWrites=\(soloTrackChanged.depthWrites) final=\(soloTrackChanged.rate)/\(soloTrackChanged.depth)")
let mixedTrackChanged = Replay(rate: 48_000, depth: 32)
mixedTrackChanged.arbitrationConfirmedSinglePlayer = target
mixedTrackChanged.arbitrationEvaluatedAt = 0
mixedTrackChanged.playerPlaybackResolver.peerDelay = 0.01
mixedTrackChanged.playerPlaybackResolver.targetPlaying = true
mixedTrackChanged.playerPlaybackResolver.targetSameTrack = false
mixedTrackChanged.confirmPlaybackBeforeFormatWrite(bundleID: target, deviceID: 1, expectedTrack: nil, generation: 1, sourceFormat: CMPlayerStats(sampleRate: 96_000, bitDepth: 24)) {
    mixedTrackChanged.rate = 96_000
    mixedTrackChanged.depth = 24
    mixedTrackChanged.rateWrites.append(mixedTrackChanged.rate)
    mixedTrackChanged.depthWrites.append(mixedTrackChanged.depth)
}
mixedTrackChanged.clock.run()
let mixedTrackChangedOK = mixedTrackChanged.playerPlaybackResolver.directQueryCount == 1
    && mixedTrackChanged.rateWrites.isEmpty
    && mixedTrackChanged.depthWrites.isEmpty
    && mixedTrackChanged.rate == 48_000
    && mixedTrackChanged.depth == 32
print("mixedTrackChanged: \(mixedTrackChangedOK ? "PASS" : "FAIL") direct=\(mixedTrackChanged.playerPlaybackResolver.directQueryCount) rateWrites=\(mixedTrackChanged.rateWrites) depthWrites=\(mixedTrackChanged.depthWrites) final=\(mixedTrackChanged.rate)/\(mixedTrackChanged.depth)")
let soloIdenticalMetadataChangedVersion = Replay(processes: [AudioProcess(bundleIdentifier: target, pid: 101)], rate: 48_000, depth: 32)
soloIdenticalMetadataChangedVersion.arbitrationConfirmedSinglePlayer = target
soloIdenticalMetadataChangedVersion.arbitrationEvaluatedAt = 0
soloIdenticalMetadataChangedVersion.playerPlaybackResolver.targetPlaying = true
soloIdenticalMetadataChangedVersion.playerPlaybackResolver.targetSameTrack = true
soloIdenticalMetadataChangedVersion.playerPlaybackResolver.liveTrackID = "track-48k"
soloIdenticalMetadataChangedVersion.playerPlaybackResolver.liveSampleRate = 48_000
soloIdenticalMetadataChangedVersion.confirmPlaybackBeforeFormatWrite(
    bundleID: target,
    deviceID: 1,
    expectedTrack: nil,
    generation: 1,
    sourceFormat: CMPlayerStats(sampleRate: 96_000, bitDepth: 24),
    expectedTrackIdentifier: "track-96k",
    sampleRateMatchMode: .requireExact
) {
    soloIdenticalMetadataChangedVersion.rate = 96_000
    soloIdenticalMetadataChangedVersion.depth = 24
    soloIdenticalMetadataChangedVersion.rateWrites.append(soloIdenticalMetadataChangedVersion.rate)
    soloIdenticalMetadataChangedVersion.depthWrites.append(soloIdenticalMetadataChangedVersion.depth)
}
soloIdenticalMetadataChangedVersion.clock.run()
let soloIdenticalMetadataChangedVersionOK = soloIdenticalMetadataChangedVersion.playerPlaybackResolver.directQueryCount == 1
    && soloIdenticalMetadataChangedVersion.rateWrites.isEmpty
    && soloIdenticalMetadataChangedVersion.depthWrites.isEmpty
    && soloIdenticalMetadataChangedVersion.rate == 48_000
print("soloIdenticalMetadataChangedVersion: \(soloIdenticalMetadataChangedVersionOK ? "PASS" : "FAIL") direct=\(soloIdenticalMetadataChangedVersion.playerPlaybackResolver.directQueryCount) rateWrites=\(soloIdenticalMetadataChangedVersion.rateWrites) final=\(soloIdenticalMetadataChangedVersion.rate)")
let otherOutputOwnsNowPlaying = Replay(processes: [AudioProcess(bundleIdentifier: target, pid: 101)], rate: 48_000, depth: 32)
otherOutputOwnsNowPlaying.arbitrationConfirmedSinglePlayer = target
otherOutputOwnsNowPlaying.arbitrationEvaluatedAt = 0
otherOutputOwnsNowPlaying.playerPlaybackResolver.targetPlaying = true
otherOutputOwnsNowPlaying.playerPlaybackResolver.usesDirectPlayerQuery = true
otherOutputOwnsNowPlaying.playerPlaybackResolver.nowPlayingOwner = "tv.danmaku.bilianimex"
otherOutputOwnsNowPlaying.playerPlaybackResolver.liveTrackID = "track-96k"
otherOutputOwnsNowPlaying.playerPlaybackResolver.liveSampleRate = 96_000
otherOutputOwnsNowPlaying.confirmPlaybackBeforeFormatWrite(
    bundleID: target,
    deviceID: 1,
    expectedTrack: nil,
    generation: 1,
    sourceFormat: CMPlayerStats(sampleRate: 96_000, bitDepth: 24),
    expectedTrackIdentifier: "track-96k",
    sampleRateMatchMode: .requireExact
) {
    otherOutputOwnsNowPlaying.rate = 96_000
    otherOutputOwnsNowPlaying.depth = 24
    otherOutputOwnsNowPlaying.rateWrites.append(otherOutputOwnsNowPlaying.rate)
    otherOutputOwnsNowPlaying.depthWrites.append(otherOutputOwnsNowPlaying.depth)
}
otherOutputOwnsNowPlaying.clock.run()
let otherOutputOwnsNowPlayingOK = otherOutputOwnsNowPlaying.playerPlaybackResolver.directQueryCount == 1
    && otherOutputOwnsNowPlaying.rateWrites == [96_000]
    && otherOutputOwnsNowPlaying.depthWrites == [24]
    && otherOutputOwnsNowPlaying.rate == 96_000
print("otherOutputOwnsNowPlaying: \(otherOutputOwnsNowPlayingOK ? "PASS" : "FAIL") direct=\(otherOutputOwnsNowPlaying.playerPlaybackResolver.directQueryCount) rateWrites=\(otherOutputOwnsNowPlaying.rateWrites) final=\(otherOutputOwnsNowPlaying.rate)")
let decoderLogFallbackMismatch = Replay(processes: [AudioProcess(bundleIdentifier: target, pid: 101)], rate: 48_000, depth: 24)
decoderLogFallbackMismatch.arbitrationConfirmedSinglePlayer = target
decoderLogFallbackMismatch.arbitrationEvaluatedAt = 0
decoderLogFallbackMismatch.playerPlaybackResolver.targetPlaying = true
decoderLogFallbackMismatch.playerPlaybackResolver.liveTrackID = "ID-B"
decoderLogFallbackMismatch.playerPlaybackResolver.liveSampleRate = 48_000
decoderLogFallbackMismatch.confirmPlaybackBeforeFormatWrite(
    bundleID: target,
    deviceID: 1,
    expectedTrack: nil,
    generation: 1,
    sourceFormat: CMPlayerStats(sampleRate: 96_000, bitDepth: 24),
    expectedTrackIdentifier: nil,
    sampleRateMatchMode: .rejectMismatchIfReported
) {
    decoderLogFallbackMismatch.rate = 96_000
    decoderLogFallbackMismatch.rateWrites.append(96_000)
}
decoderLogFallbackMismatch.clock.run()
let decoderLogFallbackMismatchOK = decoderLogFallbackMismatch.playerPlaybackResolver.directQueryCount == 1
    && decoderLogFallbackMismatch.rateWrites.isEmpty
    && decoderLogFallbackMismatch.rate == 48_000
print("decoderLogFallbackMismatch: \(decoderLogFallbackMismatchOK ? "PASS" : "FAIL") direct=\(decoderLogFallbackMismatch.playerPlaybackResolver.directQueryCount) rateWrites=\(decoderLogFallbackMismatch.rateWrites)")
let decoderLogFallbackStillMissing = Replay(processes: [AudioProcess(bundleIdentifier: target, pid: 101)], rate: 48_000, depth: 24)
decoderLogFallbackStillMissing.arbitrationConfirmedSinglePlayer = target
decoderLogFallbackStillMissing.arbitrationEvaluatedAt = 0
decoderLogFallbackStillMissing.playerPlaybackResolver.targetPlaying = true
decoderLogFallbackStillMissing.playerPlaybackResolver.liveTrackID = nil
decoderLogFallbackStillMissing.playerPlaybackResolver.liveSampleRate = nil
decoderLogFallbackStillMissing.confirmPlaybackBeforeFormatWrite(
    bundleID: target,
    deviceID: 1,
    expectedTrack: nil,
    generation: 1,
    sourceFormat: CMPlayerStats(sampleRate: 96_000, bitDepth: 24),
    expectedTrackIdentifier: nil,
    sampleRateMatchMode: .rejectMismatchIfReported
) {
    decoderLogFallbackStillMissing.rate = 96_000
    decoderLogFallbackStillMissing.rateWrites.append(96_000)
}
decoderLogFallbackStillMissing.clock.run()
let decoderLogFallbackStillMissingOK = decoderLogFallbackStillMissing.playerPlaybackResolver.directQueryCount == 1
    && decoderLogFallbackStillMissing.rateWrites == [96_000]
    && decoderLogFallbackStillMissing.rate == 96_000
print("decoderLogFallbackStillMissing: \(decoderLogFallbackStillMissingOK ? "PASS" : "FAIL") direct=\(decoderLogFallbackStillMissing.playerPlaybackResolver.directQueryCount) rateWrites=\(decoderLogFallbackStillMissing.rateWrites)")
let atmosFormatLogPreserved = Replay(processes: [AudioProcess(bundleIdentifier: target, pid: 101)], rate: 44_100, depth: 24)
atmosFormatLogPreserved.arbitrationConfirmedSinglePlayer = target
atmosFormatLogPreserved.arbitrationEvaluatedAt = 0
atmosFormatLogPreserved.playerPlaybackResolver.targetPlaying = true
atmosFormatLogPreserved.playerPlaybackResolver.liveTrackID = "atmos-1"
atmosFormatLogPreserved.playerPlaybackResolver.liveSampleRate = 96_000
atmosFormatLogPreserved.confirmPlaybackBeforeFormatWrite(
    bundleID: target,
    deviceID: 1,
    expectedTrack: nil,
    generation: 1,
    sourceFormat: CMPlayerStats(sampleRate: 48_000, bitDepth: 24),
    expectedTrackIdentifier: "atmos-1",
    sampleRateMatchMode: .ignore
) {
    atmosFormatLogPreserved.rate = 48_000
    atmosFormatLogPreserved.rateWrites.append(48_000)
}
atmosFormatLogPreserved.clock.run()
let atmosFormatLogPreservedOK = atmosFormatLogPreserved.playerPlaybackResolver.directQueryCount == 1
    && atmosFormatLogPreserved.rateWrites == [48_000]
    && atmosFormatLogPreserved.rate == 48_000
print("atmosFormatLogPreserved: \(atmosFormatLogPreservedOK ? "PASS" : "FAIL") direct=\(atmosFormatLogPreserved.playerPlaybackResolver.directQueryCount) rateWrites=\(atmosFormatLogPreserved.rateWrites)")
let pcmFormatLogMismatch = Replay(processes: [AudioProcess(bundleIdentifier: target, pid: 101)], rate: 48_000, depth: 24)
pcmFormatLogMismatch.arbitrationConfirmedSinglePlayer = target
pcmFormatLogMismatch.arbitrationEvaluatedAt = 0
pcmFormatLogMismatch.playerPlaybackResolver.targetPlaying = true
pcmFormatLogMismatch.playerPlaybackResolver.liveTrackID = "ID-B"
pcmFormatLogMismatch.playerPlaybackResolver.liveSampleRate = 48_000
pcmFormatLogMismatch.confirmPlaybackBeforeFormatWrite(
    bundleID: target,
    deviceID: 1,
    expectedTrack: nil,
    generation: 1,
    sourceFormat: CMPlayerStats(sampleRate: 96_000, bitDepth: 24),
    expectedTrackIdentifier: nil,
    sampleRateMatchMode: .rejectMismatchIfReported
) {
    pcmFormatLogMismatch.rate = 96_000
    pcmFormatLogMismatch.rateWrites.append(96_000)
}
pcmFormatLogMismatch.clock.run()
let pcmFormatLogMismatchOK = pcmFormatLogMismatch.playerPlaybackResolver.directQueryCount == 1
    && pcmFormatLogMismatch.rateWrites.isEmpty
    && pcmFormatLogMismatch.rate == 48_000
print("pcmFormatLogMismatch: \(pcmFormatLogMismatchOK ? "PASS" : "FAIL") direct=\(pcmFormatLogMismatch.playerPlaybackResolver.directQueryCount) rateWrites=\(pcmFormatLogMismatch.rateWrites)")
let discoveredIDTriggersRecollection = Replay(processes: [AudioProcess(bundleIdentifier: target, pid: 101)], rate: 48_000, depth: 24)
discoveredIDTriggersRecollection.arbitrationConfirmedSinglePlayer = target
discoveredIDTriggersRecollection.arbitrationEvaluatedAt = 0
discoveredIDTriggersRecollection.playerPlaybackResolver.targetPlaying = true
discoveredIDTriggersRecollection.playerPlaybackResolver.liveTrackID = "ID-B"
discoveredIDTriggersRecollection.playerPlaybackResolver.liveSampleRate = nil
discoveredIDTriggersRecollection.confirmPlaybackBeforeFormatWrite(
    bundleID: target,
    deviceID: 1,
    expectedTrack: nil,
    generation: 1,
    sourceFormat: CMPlayerStats(sampleRate: 96_000, bitDepth: 24),
    expectedTrackIdentifier: nil,
    sampleRateMatchMode: .rejectMismatchIfReported
) {
    discoveredIDTriggersRecollection.rate = 96_000
    discoveredIDTriggersRecollection.rateWrites.append(96_000)
}
discoveredIDTriggersRecollection.clock.run()
let firstRecollectionStopped = discoveredIDTriggersRecollection.rateWrites.isEmpty
    && discoveredIDTriggersRecollection.rate == 48_000
    && discoveredIDTriggersRecollection.discoveredTrackIdentifiers == ["ID-B"]
discoveredIDTriggersRecollection.confirmPlaybackBeforeFormatWrite(
    bundleID: target,
    deviceID: 1,
    expectedTrack: nil,
    generation: 2,
    sourceFormat: CMPlayerStats(sampleRate: 88_200, bitDepth: 24),
    expectedTrackIdentifier: "ID-B",
    sampleRateMatchMode: .rejectMismatchIfReported
) {
    discoveredIDTriggersRecollection.rate = 88_200
    discoveredIDTriggersRecollection.rateWrites.append(88_200)
}
discoveredIDTriggersRecollection.clock.run()
let discoveredIDTriggersRecollectionOK = firstRecollectionStopped
    && discoveredIDTriggersRecollection.rateWrites == [88_200]
    && discoveredIDTriggersRecollection.rate == 88_200
print("discoveredIDTriggersRecollection: \(discoveredIDTriggersRecollectionOK ? "PASS" : "FAIL") discovered=\(discoveredIDTriggersRecollection.discoveredTrackIdentifiers) rateWrites=\(discoveredIDTriggersRecollection.rateWrites)")
let atmosDiscoveredIDTriggersRecollection = Replay(processes: [AudioProcess(bundleIdentifier: target, pid: 101)], rate: 96_000, depth: 24)
atmosDiscoveredIDTriggersRecollection.arbitrationConfirmedSinglePlayer = target
atmosDiscoveredIDTriggersRecollection.arbitrationEvaluatedAt = 0
atmosDiscoveredIDTriggersRecollection.playerPlaybackResolver.targetPlaying = true
atmosDiscoveredIDTriggersRecollection.playerPlaybackResolver.liveTrackID = "ID-B"
atmosDiscoveredIDTriggersRecollection.playerPlaybackResolver.liveSampleRate = nil
atmosDiscoveredIDTriggersRecollection.confirmPlaybackBeforeFormatWrite(
    bundleID: target,
    deviceID: 1,
    expectedTrack: nil,
    generation: 1,
    sourceFormat: CMPlayerStats(sampleRate: 48_000, bitDepth: 24),
    expectedTrackIdentifier: nil,
    sampleRateMatchMode: .ignore
) {
    atmosDiscoveredIDTriggersRecollection.rate = 48_000
    atmosDiscoveredIDTriggersRecollection.rateWrites.append(48_000)
}
atmosDiscoveredIDTriggersRecollection.clock.run()
let atmosDiscoveredIDTriggersRecollectionOK = atmosDiscoveredIDTriggersRecollection.rateWrites.isEmpty
    && atmosDiscoveredIDTriggersRecollection.rate == 96_000
    && atmosDiscoveredIDTriggersRecollection.discoveredTrackIdentifiers == ["ID-B"]
print("atmosDiscoveredIDTriggersRecollection: \(atmosDiscoveredIDTriggersRecollectionOK ? "PASS" : "FAIL") discovered=\(atmosDiscoveredIDTriggersRecollection.discoveredTrackIdentifiers) rateWrites=\(atmosDiscoveredIDTriggersRecollection.rateWrites)")
let atmosDiscoveredIDWithLive96TriggersRecollection = Replay(processes: [AudioProcess(bundleIdentifier: target, pid: 101)], rate: 96_000, depth: 24)
atmosDiscoveredIDWithLive96TriggersRecollection.arbitrationConfirmedSinglePlayer = target
atmosDiscoveredIDWithLive96TriggersRecollection.arbitrationEvaluatedAt = 0
atmosDiscoveredIDWithLive96TriggersRecollection.playerPlaybackResolver.targetPlaying = true
atmosDiscoveredIDWithLive96TriggersRecollection.playerPlaybackResolver.liveTrackID = "ID-B"
atmosDiscoveredIDWithLive96TriggersRecollection.playerPlaybackResolver.liveSampleRate = 96_000
atmosDiscoveredIDWithLive96TriggersRecollection.confirmPlaybackBeforeFormatWrite(
    bundleID: target,
    deviceID: 1,
    expectedTrack: nil,
    generation: 1,
    sourceFormat: CMPlayerStats(sampleRate: 48_000, bitDepth: 24),
    expectedTrackIdentifier: nil,
    sampleRateMatchMode: .ignore
) {
    atmosDiscoveredIDWithLive96TriggersRecollection.rate = 48_000
    atmosDiscoveredIDWithLive96TriggersRecollection.rateWrites.append(48_000)
}
atmosDiscoveredIDWithLive96TriggersRecollection.clock.run()
let atmosDiscoveredIDWithLive96TriggersRecollectionOK = atmosDiscoveredIDWithLive96TriggersRecollection.rateWrites.isEmpty
    && atmosDiscoveredIDWithLive96TriggersRecollection.rate == 96_000
    && atmosDiscoveredIDWithLive96TriggersRecollection.discoveredTrackIdentifiers == ["ID-B"]
print("atmosDiscoveredIDWithLive96TriggersRecollection: \(atmosDiscoveredIDWithLive96TriggersRecollectionOK ? "PASS" : "FAIL") discovered=\(atmosDiscoveredIDWithLive96TriggersRecollection.discoveredTrackIdentifiers) rateWrites=\(atmosDiscoveredIDWithLive96TriggersRecollection.rateWrites)")
if !positiveOK || !negativeOK || !soloPositiveOK || !soloNegativeOK || !soloTrackChangedOK || !mixedTrackChangedOK || !soloIdenticalMetadataChangedVersionOK || !otherOutputOwnsNowPlayingOK || !decoderLogFallbackMismatchOK || !decoderLogFallbackStillMissingOK || !atmosFormatLogPreservedOK || !pcmFormatLogMismatchOK || !discoveredIDTriggersRecollectionOK || !atmosDiscoveredIDTriggersRecollectionOK || !atmosDiscoveredIDWithLive96TriggersRecollectionOK { exit(1) }
