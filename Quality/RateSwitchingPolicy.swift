//
//  RateSwitchingPolicy.swift
//  RateSync
//

import CoreAudio
import CoreAudioTypes
import Foundation
import OSLog

/// The source of a candidate format determines how much evidence is needed
/// before changing the output device.
enum RateSource {
    case mediaRemoteProbe
    case appleMusicCurrentTrack
    case appleMusicFormatLog
    case decoderLog
    case audioQueueLog
    case staleAudioQueueLog
    case preset
}

struct RateGatePolicy {
    let boundary: TimeInterval
    let stability: TimeInterval
    let lockedOverride: TimeInterval

    static let standard = RateGatePolicy(boundary: 3.5, stability: 2.0, lockedOverride: 12.0)
    static let appleMusicFormat = RateGatePolicy(boundary: 1.0, stability: 0.6, lockedOverride: 2.0)
    static let audioQueue = RateGatePolicy(boundary: 0, stability: 0.6, lockedOverride: 0.6)
}

enum DACSwitchPolicy {
    enum Mode { case unchanged, direct, pause }

    static func mode(enabled: Bool, formatChanged: Bool, player: String?) -> Mode {
        guard formatChanged else { return .unchanged }
        let supported = player == PlayerProfile.appleMusic.bundleIdentifier
            || player == PlayerProfile.spotify.bundleIdentifier
        return enabled && supported ? .pause : .direct
    }

    // The playback worker verifies the live track identity and rate immediately
    // before pausing. A solo track change does not need a second rate query.
    static func allowsFastGate(
        enabled: Bool, initialSoloSwitch: Bool, player: String?, source: RateSource, rate: Double
    ) -> Bool {
        guard enabled, initialSoloSwitch, TrackFormatResolutionPolicy.validSampleRate(rate) != nil else { return false }
        if player == PlayerProfile.spotify.bundleIdentifier { return rate == PlayerProfile.spotify.fallbackSampleRate }
        return player == PlayerProfile.appleMusic.bundleIdentifier && source == .appleMusicCurrentTrack
    }

    static let playerEventTimeout: TimeInterval = 2.5
    static let confirmationPolls = 16
    static let confirmationInterval: TimeInterval = 0.05
    static let readbackRetries = 15
    static let readbackInterval: TimeInterval = 0.1
    static let commandDeadline = playerEventTimeout + Double(confirmationPolls) * confirmationInterval + 1
    static let terminationDeadline = 2 * commandDeadline + 3 * playerEventTimeout

    // Starts *after* pause confirmation; allows write, USB readbacks, settle delay, and restart.
    static func writeThroughRestartDeadline(settleDelay: TimeInterval) -> TimeInterval {
        1 + Double(readbackRetries) * readbackInterval + settleDelay + commandDeadline
    }

    static func shouldRetryReadback(accepted: Bool, applied: Bool, attempt: Int) -> Bool {
        accepted && !applied && attempt < readbackRetries
    }
}

/// The track, playback generation and physical format a pause is authorized for.
struct DACSwitchToken<Track: Hashable>: Hashable {
    let track: Track
    let generation: UInt64
    let player: String
    let deviceUID: String
    let sampleRate: Double
    let bitDepth: Int?

    func isCurrent(track: Track?, generation: UInt64, deviceUID: String?,
                   activePlayers: Set<String>, conflict: Bool) -> Bool {
        self.track == track && self.generation == generation && self.deviceUID == deviceUID
            && !conflict && activePlayers.isSubset(of: [player])
    }
}

/// Reserve before sending the first Apple event. Every exit before verified
/// readback keeps the reservation, including timeouts and unacknowledged pauses.
struct DACSwitchHistory<Track: Hashable> {
    private var generation: UInt64?
    private var attempts: Set<DACSwitchToken<Track>> = []
    private var resumed: (token: DACSwitchToken<Track>, at: Date)?

    func canBegin(_ token: DACSwitchToken<Track>, formatAlreadyApplied: Bool = false) -> Bool {
        guard !formatAlreadyApplied else { return false }
        return generation != token.generation || !attempts.contains(token)
    }

    mutating func begin(_ token: DACSwitchToken<Track>, formatAlreadyApplied: Bool) -> Bool {
        guard !formatAlreadyApplied else { return false }
        if generation != token.generation {
            attempts.removeAll()
            generation = token.generation
        }
        guard attempts.insert(token).inserted else { return false }
        resumed = nil
        return true
    }

    mutating func verifiedWrite(_ token: DACSwitchToken<Track>) {
        attempts.remove(token)
    }

    mutating func didResume(_ token: DACSwitchToken<Track>, at now: Date) {
        resumed = (token, now)
    }

    func awaitingPlaybackEcho(track: Track?, generation: UInt64, player: String?, deviceUID: String?, now: Date) -> Bool {
        guard let resumed, (0..<2).contains(now.timeIntervalSince(resumed.at)) else { return false }
        return resumed.token.track == track && resumed.token.generation == generation
            && resumed.token.player == player && resumed.token.deviceUID == deviceUID
    }

    mutating func consumesPlaybackEcho(
        track: Track, generation: UInt64, player: String?, deviceUID: String?, isPlaying: Bool?, now: Date
    ) -> Bool {
        guard awaitingPlaybackEcho(track: track, generation: generation, player: player, deviceUID: deviceUID, now: now) else {
            return false
        }
        if isPlaying == false { resumed = nil }
        return isPlaying == true
    }
}

struct DACSwitchState {
    enum Phase { case pausing, writing, settling, restarting, recovering, finished }
    enum Event: Equatable {
        case paused(String), uncertainPause(String), skipped, written(Bool), settled, played(Bool), timeout, cancelled
    }

    private(set) var phase: Phase = .pausing
    private(set) var playerTrackID: String?
    private var receivedPause = false

    var ownsPause: Bool { phase != .finished }

    mutating func consumesTrackEvent(isCurrent: Bool, isPlaying: Bool?) -> Bool {
        guard isCurrent, phase != .finished else { return false }
        if isPlaying == false {
            receivedPause = ownsPause
            return receivedPause
        }
        // After our pause notification, a new play before our restart belongs to the user.
        return !(receivedPause && isPlaying == true && phase != .restarting && phase != .recovering)
    }

    /// Returns false for out-of-order timers and completions.
    mutating func advance(_ event: Event, enabled: Bool = true) -> Bool {
        switch (phase, event) {
        case (.finished, _): return false
        case (_, .cancelled), (_, .skipped): phase = .finished
        case (.pausing, .paused(let id)):
            playerTrackID = id
            phase = enabled ? .writing : .recovering
        case (.pausing, .uncertainPause(let id)):
            playerTrackID = id
            phase = .recovering
        case (.writing, .written(let success)): phase = success ? .settling : .recovering
        case (.settling, .settled): phase = enabled ? .restarting : .recovering
        case (.restarting, .played(let success)): phase = success ? .finished : .recovering
        case (.recovering, .played): phase = .finished
        case (.pausing, .timeout), (.recovering, .timeout): phase = .finished
        case (_, .timeout): phase = .recovering
        default: return false
        }
        return true
    }
}

enum RateGateDecisionPolicy {
    struct CandidateTracking: Equatable {
        var rate: Float64
        var generation: UInt64
        var firstSeen: Date
    }

    static func updateCandidate(current: CandidateTracking?, rate: Float64, generation: UInt64, now: Date) -> CandidateTracking {
        if let current, current.rate == rate, current.generation == generation { return current }
        return CandidateTracking(rate: rate, generation: generation, firstSeen: now)
    }

    static func requiredPersistence(isLocked: Bool, policy: RateGatePolicy) -> TimeInterval {
        isLocked ? policy.lockedOverride : policy.stability
    }

    static func isBoundarySatisfied(sinceTrackChange: TimeInterval, policy: RateGatePolicy) -> Bool {
        sinceTrackChange >= policy.boundary
    }

    static func isStabilitySatisfied(candidateFirstSeen: Date?, now: Date, requiredPersistence: TimeInterval) -> Bool {
        guard let candidateFirstSeen else { return false }
        return now.timeIntervalSince(candidateFirstSeen) >= requiredPersistence
    }

    static func isConfirmed(
        sinceTrackChange: TimeInterval, candidateFirstSeen: Date?, now: Date, policy: RateGatePolicy, isLocked: Bool
    ) -> Bool {
        isBoundarySatisfied(sinceTrackChange: sinceTrackChange, policy: policy)
            && isStabilitySatisfied(candidateFirstSeen: candidateFirstSeen, now: now,
                                    requiredPersistence: requiredPersistence(isLocked: isLocked, policy: policy))
    }
}

enum RateSwitchingPolicy {
    static let maxPlausibleSampleRate: Double = 768_000
    static let maxPlausibleBitDepth: Int = 64

    static func gatePolicy(for source: RateSource) -> RateGatePolicy {
        switch source {
        case .audioQueueLog: .audioQueue
        case .appleMusicFormatLog: .appleMusicFormat
        case .staleAudioQueueLog, .mediaRemoteProbe, .appleMusicCurrentTrack, .decoderLog, .preset: .standard
        }
    }

    static func shouldApplyBitDepthChange(
        isEnabled: Bool, reportedBitDepth: Int?, currentBitDepth: Int?, selectedBitDepth: Int
    ) -> Bool {
        isEnabled && reportedBitDepth != nil && currentBitDepth != selectedBitDepth
    }

    static func shouldAcceptUnverifiedMediaRemoteFormat(expectedPID: pid_t?) -> Bool {
        expectedPID == nil
    }
}

/// Validates and merges independent sample-rate and bit-depth signals for non-Apple-Music players.
enum TrackFormatResolutionPolicy {
    struct BitDepthEvidence: Equatable {
        enum Source: Int, Comparable, Equatable {
            case sourceFormatLog = 1
            case mediaRemoteReport = 2
            static func < (lhs: Source, rhs: Source) -> Bool { lhs.rawValue < rhs.rawValue }
        }

        let bitDepth: Int
        let source: Source
        let date: Date
    }

    struct NonAppleMusicResolution {
        let stats: [CMPlayerStats]
        let source: RateSource
        let resolvedBitDepthEvidence: BitDepthEvidence?
        var resolvedBitDepth: Int? { resolvedBitDepthEvidence?.bitDepth }
    }

    static func validSampleRate(_ sampleRate: Double?) -> Double? {
        guard let sampleRate, sampleRate.isFinite, sampleRate > 0,
              sampleRate <= RateSwitchingPolicy.maxPlausibleSampleRate else { return nil }
        return sampleRate
    }

    static func validBitDepth(_ bitDepth: Int?) -> Int? {
        guard let bitDepth, bitDepth > 0, bitDepth <= RateSwitchingPolicy.maxPlausibleBitDepth else { return nil }
        return bitDepth
    }

    static func shouldPreferBitDepthEvidence(_ candidate: BitDepthEvidence, over existing: BitDepthEvidence?) -> Bool {
        guard let existing else { return true }
        return candidate.source != existing.source ? candidate.source > existing.source : candidate.date >= existing.date
    }

    static func resolveNonAppleMusic(
        mediaRemoteSampleRate: Double?,
        mediaRemoteBitDepth: Int?,
        logStats: [CMPlayerStats],
        cachedSampleRate: Double? = nil,
        cachedBitDepthEvidence: BitDepthEvidence? = nil,
        presetSampleRate: Double?,
        audioQueueSource: RateSource,
        defaultLogSource: RateSource,
        enableBitDepthDetection: Bool = true,
        now: Date = Date()
    ) -> NonAppleMusicResolution {
        let probeRate = validSampleRate(mediaRemoteSampleRate) ?? validSampleRate(cachedSampleRate)
        let probeDepth = validBitDepth(mediaRemoteBitDepth)
        let probeEvidence = probeDepth.map { BitDepthEvidence(bitDepth: $0, source: .mediaRemoteReport, date: now) }
        let liveLogEvidence = logStats
            .compactMap { stat in validBitDepth(stat.bitDepth).map { BitDepthEvidence(bitDepth: $0, source: .sourceFormatLog, date: stat.date) } }
            .max(by: { $0.date < $1.date })

        var bestBitDepth = enableBitDepthDetection
            ? cachedBitDepthEvidence.flatMap { validBitDepth($0.bitDepth) != nil ? $0 : nil }
            : nil
        if let liveLogEvidence, shouldPreferBitDepthEvidence(liveLogEvidence, over: bestBitDepth) { bestBitDepth = liveLogEvidence }
        if let probeEvidence, shouldPreferBitDepthEvidence(probeEvidence, over: bestBitDepth) { bestBitDepth = probeEvidence }
        let mergedBitDepth = enableBitDepthDetection ? bestBitDepth?.bitDepth : probeDepth
        let usesMediaRemoteBitDepth = enableBitDepthDetection ? bestBitDepth?.source == .mediaRemoteReport : probeDepth != nil

        if let probeRate {
            return NonAppleMusicResolution(
                stats: [CMPlayerStats(sampleRate: probeRate, bitDepth: mergedBitDepth, date: now)],
                source: .mediaRemoteProbe,
                resolvedBitDepthEvidence: bestBitDepth
            )
        }
        if let presetRate = validSampleRate(presetSampleRate) {
            let source: RateSource = usesMediaRemoteBitDepth ? .mediaRemoteProbe
                : (enableBitDepthDetection && liveLogEvidence != nil ? audioQueueSource : .preset)
            return NonAppleMusicResolution(
                stats: [CMPlayerStats(sampleRate: presetRate, bitDepth: mergedBitDepth, date: now)],
                source: source,
                resolvedBitDepthEvidence: bestBitDepth
            )
        }
        if let first = logStats.first, let logRate = validSampleRate(first.sampleRate) {
            var mergedStats = logStats
            mergedStats[0] = CMPlayerStats(
                sampleRate: logRate, bitDepth: mergedBitDepth, date: first.date,
                isAppleMusicFormat: first.isAppleMusicFormat, isDolbyAtmos: first.isDolbyAtmos,
                isSpatialAudio: first.isSpatialAudio, trackIdentifier: first.trackIdentifier
            )
            return NonAppleMusicResolution(
                stats: mergedStats,
                source: usesMediaRemoteBitDepth ? .mediaRemoteProbe : defaultLogSource,
                resolvedBitDepthEvidence: bestBitDepth
            )
        }
        return NonAppleMusicResolution(stats: [], source: defaultLogSource, resolvedBitDepthEvidence: bestBitDepth)
    }
}

/// Bounds MediaRemote and OSLog format probing per track or playback-resume window.
struct FormatProbeBudget: Equatable {
    static let maxMediaRemoteMissesPerWindow = 2
    static let maxLogProbesWithoutBitDepthPerWindow = 3
    static let probeCooldown: TimeInterval = 1.5

    private(set) var mediaRemoteMisses: Int = 0
    private(set) var lastMediaRemoteProbeAt: Date?
    private(set) var logProbesWithoutBitDepth: Int = 0
    private(set) var lastLogProbeAt: Date?
    private(set) var isPaused: Bool = false

    mutating func resetForNewWindow() {
        mediaRemoteMisses = 0
        lastMediaRemoteProbeAt = nil
        logProbesWithoutBitDepth = 0
        lastLogProbeAt = nil
        isPaused = false
    }

    mutating func setPaused(_ paused: Bool) {
        if paused {
            isPaused = true
        } else if isPaused {
            resetForNewWindow()
        }
    }

    func shouldProbeMediaRemote(now: Date, ignoreCooldown: Bool = false) -> Bool {
        guard !isPaused, mediaRemoteMisses < Self.maxMediaRemoteMissesPerWindow else { return false }
        if !ignoreCooldown, let lastMediaRemoteProbeAt, now.timeIntervalSince(lastMediaRemoteProbeAt) < Self.probeCooldown {
            return false
        }
        return true
    }

    mutating func recordMediaRemoteAttempt(hasSampleRate: Bool, hasBitDepth: Bool, now: Date) {
        lastMediaRemoteProbeAt = now
        mediaRemoteMisses = (hasSampleRate || hasBitDepth) ? 0 : (mediaRemoteMisses + 1)
    }

    func shouldProbeLogs(
        hasPresetSampleRate: Bool, hasMediaRemoteBitDepth: Bool, enableBitDepthDetection: Bool,
        now: Date, ignoreCooldown: Bool = false
    ) -> Bool {
        guard !isPaused else { return false }
        guard hasPresetSampleRate else { return true }
        guard enableBitDepthDetection, !hasMediaRemoteBitDepth,
              logProbesWithoutBitDepth < Self.maxLogProbesWithoutBitDepthPerWindow else { return false }
        if !ignoreCooldown, let lastLogProbeAt, now.timeIntervalSince(lastLogProbeAt) < Self.probeCooldown {
            return false
        }
        return true
    }

    mutating func recordLogAttempt(foundBitDepth: Bool, now: Date) {
        lastLogProbeAt = now
        logProbesWithoutBitDepth = foundBitDepth ? 0 : (logProbesWithoutBitDepth + 1)
    }
}

enum AppleMusicSampleRateQueryResult: Equatable {
    case sampleRate(Double), missingValue, notPlaying, unavailable

    var logLabel: String {
        switch self {
        case .sampleRate(let sampleRate): "sampleRate=\(sampleRate)"
        case .missingValue: "missing value"
        case .notPlaying: "not playing"
        case .unavailable: "unavailable"
        }
    }
}

enum AppleMusicSampleRateResolution: Equatable {
    case apply(Double), retry(after: TimeInterval), fallbackToLogs, noPlayback
}

enum AppleMusicSampleRatePolicy {
    static let maximumWait: TimeInterval = 6.0
    static let retryInterval: TimeInterval = 0.5

    static func resolution(for result: AppleMusicSampleRateQueryResult, elapsed: TimeInterval) -> AppleMusicSampleRateResolution {
        switch result {
        case .sampleRate(let rate):
            guard let validRate = TrackFormatResolutionPolicy.validSampleRate(rate) else { return .fallbackToLogs }
            return .apply(validRate)
        case .missingValue:
            let remaining = maximumWait - max(0, elapsed)
            return remaining > 0 ? .retry(after: min(retryInterval, remaining)) : .fallbackToLogs
        case .notPlaying: return .noPlayback
        case .unavailable: return .fallbackToLogs
        }
    }
}

enum AppleMusicSampleRateQueryPolicy {
    static func isCurrent(expectedQueryID: UInt64, currentQueryID: UInt64) -> Bool {
        expectedQueryID == currentQueryID
    }
}

enum AppleMusicFormatProbePolicy {
    static let refreshInterval: TimeInterval = 1.5
    static let maxProbeWindow: TimeInterval = 10.0

    static func retryDelay(after elapsed: TimeInterval, hasPriorityEvidence: Bool) -> TimeInterval? {
        guard !hasPriorityEvidence, elapsed.isFinite else { return nil }
        let remaining = AppleMusicSampleRatePolicy.maximumWait - max(0, elapsed)
        return remaining > 0 ? min(AppleMusicSampleRatePolicy.retryInterval, remaining) : nil
    }

    static func shouldSchedule(
        generation: UInt64, scheduledGeneration: UInt64?, completedGeneration: UInt64?,
        lastCompletedAt: Date?, now: Date, trackStartedAt: Date? = nil,
        sampleRateState: AppleMusicSampleRateState = .waiting
    ) -> Bool {
        if sampleRateState == .notPlaying || sampleRateState == .inactive { return false }
        guard scheduledGeneration != generation else { return false }
        guard completedGeneration == generation else { return true }
        if let trackStartedAt, now.timeIntervalSince(trackStartedAt) > maxProbeWindow { return false }
        return lastCompletedAt.map { now.timeIntervalSince($0) >= refreshInterval } ?? true
    }
}

enum AppleMusicPlaybackRecoveryPolicy {
    static let retryInterval: TimeInterval = 3.0
    static let maxResumeChecks: Int = 2

    static func retryDelay(hasCurrentTrack: Bool, isTrackLocked: Bool = false, attempts: Int = 0) -> TimeInterval? {
        guard hasCurrentTrack, !isTrackLocked, attempts < maxResumeChecks else { return nil }
        return retryInterval
    }
}

enum AppleMusicCurrentTrackRateAction: Equatable {
    case applyCurrentTrackRate, applyPriorityFormat, waitForAtmosProbe, fallbackToLogs
}

enum AppleMusicSampleRateState: Equatable {
    case inactive, waiting, querying, resolved(Double), fallbackToLogs, notPlaying
}

enum AppleMusicCurrentTrackRatePolicy {
    static let revalidationInterval: TimeInterval = 2.0
    static let maxRevalidationWindow: TimeInterval = 8.0
    static let recoveryProbeInterval: TimeInterval = 2.5
    static let maxRecoveryAttempts: Int = 2

    static func shouldRevalidate(
        lastQueriedAt: Date?, now: Date, trackStartedAt: Date? = nil, isTrackLocked: Bool = false
    ) -> Bool {
        if isTrackLocked, let trackStartedAt, now.timeIntervalSince(trackStartedAt) > maxRevalidationWindow { return false }
        return lastQueriedAt.map { now.timeIntervalSince($0) >= revalidationInterval } ?? true
    }

    static func shouldPreserveCurrentTrackRateOnFallback(hasKnownCurrentTrackRate: Bool) -> Bool {
        hasKnownCurrentTrackRate
    }

    static func shouldScheduleRecoveryProbe(
        state: AppleMusicSampleRateState, hasKnownCurrentTrackRate: Bool, attempts: Int
    ) -> Bool {
        if case .fallbackToLogs = state, !hasKnownCurrentTrackRate, attempts < maxRecoveryAttempts { return true }
        return false
    }

    static func action(
        hasCurrentTrackRate: Bool, hasPriorityEvidence: Bool, atmosProbeCompleted: Bool
    ) -> AppleMusicCurrentTrackRateAction {
        if hasPriorityEvidence { return .applyPriorityFormat }
        if hasCurrentTrackRate { return .applyCurrentTrackRate }
        return atmosProbeCompleted ? .fallbackToLogs : .waitForAtmosProbe
    }
}

enum TrackRequestPolicy {
    static func isCurrent(expectedGeneration: UInt64, currentGeneration: UInt64) -> Bool {
        expectedGeneration == currentGeneration
    }
}

enum SteadyStatePollingPolicy {
    static let settlingWindow: TimeInterval = 8.0

    struct ConfirmedDeviceMatch: Equatable {
        let deviceUID: String?
        let sampleRate: Float64
        let bitDepth: Int?
        let sourceSampleRate: Float64?

        init(deviceUID: String?, sampleRate: Float64, bitDepth: Int? = nil, sourceSampleRate: Float64? = nil) {
            self.deviceUID = deviceUID
            self.sampleRate = sampleRate
            self.bitDepth = bitDepth
            self.sourceSampleRate = sourceSampleRate
        }
    }

    static func isDeviceMatched(
        lockedSampleRate: Float64?, lockedBitDepth: Int? = nil, lockedDeviceUID: String? = nil,
        confirmedMatch: ConfirmedDeviceMatch? = nil, currentDeviceUID: String?,
        currentDeviceSampleRate: Float64?, currentDeviceBitDepth: Int? = nil,
        enableBitDepthDetection: Bool = false
    ) -> Bool {
        let expectedSampleRate: Float64
        let expectedBitDepth: Int?
        let expectedDeviceUID: String?

        if let confirmedMatch {
            (expectedSampleRate, expectedBitDepth, expectedDeviceUID) = (confirmedMatch.sampleRate, confirmedMatch.bitDepth, confirmedMatch.deviceUID)
        } else if let lockedSampleRate {
            (expectedSampleRate, expectedBitDepth, expectedDeviceUID) = (lockedSampleRate, lockedBitDepth, lockedDeviceUID)
        } else {
            return false
        }

        if let expectedDeviceUID, expectedDeviceUID != currentDeviceUID { return false }
        guard let currentDeviceSampleRate, currentDeviceSampleRate == expectedSampleRate else { return false }
        if enableBitDepthDetection, let expectedBitDepth, let currentDeviceBitDepth, currentDeviceBitDepth != expectedBitDepth {
            return false
        }
        return true
    }

    static func shouldPollTrack(
        hasCurrentTrack: Bool, isTrackLocked: Bool, isDeviceMatched: Bool? = nil,
        hasPendingCandidate: Bool, appleMusicState: AppleMusicSampleRateState,
        trackStartedAt: Date?, now: Date, isPlaybackPaused: Bool = false
    ) -> Bool {
        guard hasCurrentTrack, !isPlaybackPaused, appleMusicState != .notPlaying else { return false }
        if (isDeviceMatched ?? isTrackLocked) && !hasPendingCandidate {
            return trackStartedAt.map { now.timeIntervalSince($0) <= settlingWindow } ?? false
        }
        return true
    }
}

/// Coalesces rapid or backlogged track-change and clear events into a single slot
/// while preserving causal ordering between `enqueue(_:)` and `enqueueClear()`.
final class PendingTrackEventCoalescer<Event> {
    enum Action {
        case event(Event), clear, clearThenEvent(Event), resetArbitration, resetArbitrationThenEvent(Event)

        var event: Event? {
            switch self {
            case .event(let event), .clearThenEvent(let event), .resetArbitrationThenEvent(let event): event
            case .clear, .resetArbitration: nil
            }
        }

        var includesClear: Bool {
            switch self {
            case .clear, .clearThenEvent: true
            case .event, .resetArbitration, .resetArbitrationThenEvent: false
            }
        }

        var includesResetArbitration: Bool {
            switch self {
            case .resetArbitration, .resetArbitrationThenEvent: true
            case .event, .clear, .clearThenEvent: false
            }
        }
    }

    private let lock = NSLock()
    private var pending: Action?
    private var isDrainScheduled = false

    func enqueue(
        _ event: Event,
        shouldOverwrite: ((Event, Event) -> Bool)? = nil,
        merge: ((Event, Event) -> Event)? = nil
    ) -> Bool {
        lock.withLock {
            let next: Event
            if let existing = pending?.event {
                if let shouldOverwrite, !shouldOverwrite(existing, event) { return false }
                next = merge?(existing, event) ?? event
            } else {
                next = event
            }
            if pending?.includesClear == true {
                pending = .clearThenEvent(next)
            } else if pending?.includesResetArbitration == true {
                pending = .resetArbitrationThenEvent(next)
            } else {
                pending = .event(next)
            }
            return markDrainIfNeededLocked()
        }
    }

    @discardableResult
    func enqueueClear() -> Bool {
        lock.withLock {
            pending = .clear
            return markDrainIfNeededLocked()
        }
    }

    @discardableResult
    func enqueueResetArbitration() -> Bool {
        lock.withLock {
            switch pending {
            case nil: pending = .resetArbitration
            case .event(let event): pending = .resetArbitrationThenEvent(event)
            case .clear, .clearThenEvent, .resetArbitration, .resetArbitrationThenEvent: break
            }
            return markDrainIfNeededLocked()
        }
    }

    func takeNextAction() -> Action? {
        lock.withLock {
            guard let next = pending else {
                isDrainScheduled = false
                return nil
            }
            pending = nil
            return next
        }
    }

    func takeNext() -> Event? { takeNextAction()?.event }
    func clear() { _ = enqueueClear() }

    private func markDrainIfNeededLocked() -> Bool {
        if isDrainScheduled { return false }
        isDrainScheduled = true
        return true
    }
}

enum MenuSelectionState {
    static func isSelected(selectedIdentifier: String?, optionIdentifier: String?) -> Bool {
        selectedIdentifier == optionIdentifier
    }
}

enum AppleMusicFormatPolicy {
    static func shouldReplaceCachedFormat(
        currentIsPriorityFormat: Bool, incomingIsPriorityFormat: Bool,
        currentIsAttributedToTrack: Bool = true, incomingIsNewer: Bool = false
    ) -> Bool {
        incomingIsPriorityFormat || !currentIsPriorityFormat || (!currentIsAttributedToTrack && incomingIsNewer)
    }

    static func canOverrideConfirmedTrackRate(
        formatEvidence: CMPlayerStats?, expectedTrackID: String? = nil, expectedTrackTitle: String? = nil,
        trackStartedAt: Date?, isAttributedToCurrentTrack: Bool = false
    ) -> Bool {
        guard let formatEvidence, formatEvidence.isPriorityAppleMusicFormat else { return false }
        if let trackStartedAt, formatEvidence.date < trackStartedAt { return false }
        return isAttributedToCurrentTrack || formatEvidence.isAttributed(trackID: expectedTrackID, title: expectedTrackTitle)
    }

    enum LiveVerificationOutcome: Equatable {
        case authorized, rejected, requiresEvidenceRecollection(discoveredTrackID: String)
    }

    static func sampleRateMatchMode(
        for source: RateSource, format: CMPlayerStats, expectedTrackID: String? = nil, expectedTrackTitle: String? = nil
    ) -> SampleRateMatchMode {
        if source == .appleMusicCurrentTrack { return .requireExact }
        if format.isPriorityAppleMusicFormat && !format.isMismatched(trackID: expectedTrackID, title: expectedTrackTitle) {
            return .ignore
        }
        return .rejectMismatchIfReported
    }

    static func verifyLiveWriteCandidate(
        expected: PlayerTrackIdentity, live: PlayerTrackIdentity, sampleRateMatchMode: SampleRateMatchMode
    ) -> LiveVerificationOutcome {
        guard PlayerTrackIdentity.matches(expected: expected, live: live, sampleRateMatchMode: sampleRateMatchMode) else {
            return .rejected
        }
        if expected.playerTrackID == nil, let discoveredTrackID = live.playerTrackID,
           live.sampleRate == nil || sampleRateMatchMode == .ignore {
            return .requiresEvidenceRecollection(discoveredTrackID: discoveredTrackID)
        }
        return .authorized
    }

    private static func isEvidenceWithinWindow(
        _ stat: CMPlayerStats, expectedTrackID: String?, expectedTrackTitle: String?,
        matchedBoundary: Date?, unattributedBoundary: Date?
    ) -> Bool {
        switch stat.attribution(trackID: expectedTrackID, title: expectedTrackTitle) {
        case .mismatched: false
        case .matched: matchedBoundary.map { stat.date >= $0 } ?? true
        case .unattributed: unattributedBoundary.map { stat.date >= $0 } ?? true
        }
    }

    private static func validEvidenceRate(
        _ evidence: CMPlayerStats?, expectedTrackID: String?, expectedTrackTitle: String?
    ) -> Double? {
        guard let evidence, !evidence.isMismatched(trackID: expectedTrackID, title: expectedTrackTitle) else { return nil }
        return TrackFormatResolutionPolicy.validSampleRate(evidence.sampleRate)
    }

    static func filterFallbackLogs(
        _ rawStats: [CMPlayerStats], expectedTrackID: String? = nil, expectedTrackTitle: String? = nil,
        trackStartedAt: Date?, toleranceThreshold: Date?
    ) -> [CMPlayerStats] {
        let matchedBoundary = toleranceThreshold ?? trackStartedAt
        return rawStats.filter { stat in
            let unattributedBoundary = (stat.isAppleMusicFormat ? trackStartedAt : nil) ?? toleranceThreshold ?? trackStartedAt
            return isEvidenceWithinWindow(
                stat, expectedTrackID: expectedTrackID, expectedTrackTitle: expectedTrackTitle,
                matchedBoundary: matchedBoundary, unattributedBoundary: unattributedBoundary
            )
        }
    }

    static func effectiveSampleRate(
        scriptRate: Double?, decoderEvidence: CMPlayerStats?, formatEvidence: CMPlayerStats?,
        trackStartedAt: Date? = nil, expectedTrackID: String? = nil, expectedTrackTitle: String? = nil,
        isFormatAttributedToCurrentTrack: Bool = false, decoderToleranceThreshold: Date? = nil
    ) -> Double? {
        let validScriptRate = TrackFormatResolutionPolicy.validSampleRate(scriptRate)
        let validDecoderRate = validEvidenceRate(decoderEvidence, expectedTrackID: expectedTrackID, expectedTrackTitle: expectedTrackTitle)
        let validFormatRate = validEvidenceRate(formatEvidence, expectedTrackID: expectedTrackID, expectedTrackTitle: expectedTrackTitle)

        let isAttributedFormat = isFormatAttributedToCurrentTrack
            || (formatEvidence?.isAttributed(trackID: expectedTrackID, title: expectedTrackTitle) == true)
        let isStalePreTrackFormat = !isAttributedFormat && trackStartedAt.flatMap { start in
            formatEvidence.map { $0.date < start }
        } ?? false

        if canOverrideConfirmedTrackRate(
            formatEvidence: formatEvidence, expectedTrackID: expectedTrackID, expectedTrackTitle: expectedTrackTitle,
            trackStartedAt: trackStartedAt, isAttributedToCurrentTrack: isFormatAttributedToCurrentTrack
        ), let validFormatRate {
            return validFormatRate
        }
        if let validScriptRate { return validScriptRate }

        let decoderBoundary = decoderToleranceThreshold ?? trackStartedAt
        let isStalePreTrackDecoder = decoderBoundary.flatMap { boundary in
            decoderEvidence.map { $0.date < boundary }
        } ?? false

        if let validFormatRate, let formatEvidence, !isStalePreTrackFormat {
            if let validDecoderRate, let decoderEvidence, !isStalePreTrackDecoder {
                return formatEvidence.date >= decoderEvidence.date ? validFormatRate : validDecoderRate
            }
            return validFormatRate
        }
        if let validDecoderRate, !isStalePreTrackDecoder { return validDecoderRate }
        return nil
    }

    static func preferredFallbackEvidence(
        formatEvidence: CMPlayerStats?, decoderEvidence: CMPlayerStats?,
        expectedTrackID: String? = nil, expectedTrackTitle: String? = nil,
        trackStartedAt: Date? = nil, decoderToleranceThreshold: Date? = nil
    ) -> (stat: CMPlayerStats, source: RateSource)? {
        let boundary = decoderToleranceThreshold ?? trackStartedAt
        let validFormat = formatEvidence.flatMap {
            isEvidenceWithinWindow($0, expectedTrackID: expectedTrackID, expectedTrackTitle: expectedTrackTitle,
                                   matchedBoundary: boundary, unattributedBoundary: trackStartedAt) ? $0 : nil
        }
        let validDecoder = decoderEvidence.flatMap {
            isEvidenceWithinWindow($0, expectedTrackID: expectedTrackID, expectedTrackTitle: expectedTrackTitle,
                                   matchedBoundary: boundary, unattributedBoundary: boundary) ? $0 : nil
        }

        if let validFormat, let validDecoder {
            let formatMatched = validFormat.isAttributed(trackID: expectedTrackID, title: expectedTrackTitle)
            let decoderMatched = validDecoder.isAttributed(trackID: expectedTrackID, title: expectedTrackTitle)
            if formatMatched != decoderMatched {
                return formatMatched ? (validFormat, .appleMusicFormatLog) : (validDecoder, .decoderLog)
            }
            return validDecoder.date > validFormat.date ? (validDecoder, .decoderLog) : (validFormat, .appleMusicFormatLog)
        }
        if let validFormat { return (validFormat, .appleMusicFormatLog) }
        if let validDecoder { return (validDecoder, .decoderLog) }
        return nil
    }

    static func bitDepthEvidence(
        formatEvidence: CMPlayerStats?, fallbackEvidence: CMPlayerStats? = nil, decoderEvidence: CMPlayerStats? = nil,
        targetSampleRate: Double? = nil, expectedTrackID: String? = nil, expectedTrackTitle: String? = nil
    ) -> Int? {
        let candidates = [formatEvidence, decoderEvidence, fallbackEvidence].compactMap { stat -> CMPlayerStats? in
            guard let stat, stat.bitDepth != nil,
                  !stat.isMismatched(trackID: expectedTrackID, title: expectedTrackTitle) else { return nil }
            if let targetSampleRate, abs(stat.sampleRate - targetSampleRate) >= 1.0 { return nil }
            return stat
        }
        return candidates.max { lhs, rhs in
            let lhsAttr = lhs.isAttributed(trackID: expectedTrackID, title: expectedTrackTitle)
            let rhsAttr = rhs.isAttributed(trackID: expectedTrackID, title: expectedTrackTitle)
            return lhsAttr != rhsAttr ? (!lhsAttr && rhsAttr) : (lhs.date < rhs.date)
        }?.bitDepth
    }
}

/// Selects the device format closest to the format reported by the player.
enum AudioFormatSelector {
    static func selectBestBitDepth(from availableDepths: [UInt32], targetDepth: Int32) -> UInt32? {
        let accommodating = availableDepths.filter { Int32($0) >= targetDepth }
        return accommodating.min() ?? availableDepths.max()
    }

    static func nearestFormat(
        sampleRate: Float64, bitDepth: Int32, supportedSampleRates: [Float64],
        formats: [AudioStreamBasicDescription], preferSampleRateMultiples: Bool, preferredChannels: UInt32? = nil
    ) -> AudioStreamBasicDescription? {
        guard let closestRate = supportedSampleRates.min(by: { abs($0 - sampleRate) < abs($1 - sampleRate) }) else {
            return nil
        }
        var targetRate = closestRate
        if preferSampleRateMultiples, closestRate != sampleRate, supportedSampleRates.contains(sampleRate / 2) {
            targetRate = sampleRate / 2
        }

        let eligibleFormats = formats.contains { $0.mFormatID != 0 }
            ? formats.filter { $0.mFormatID == kAudioFormatLinearPCM } : formats
        let formatsAtTargetRate = eligibleFormats.filter { $0.mSampleRate == targetRate }
        let channelMatchedFormats: [AudioStreamBasicDescription] = {
            if let preferredChannels, preferredChannels > 0 {
                let exact = formatsAtTargetRate.filter { $0.mChannelsPerFrame == preferredChannels }
                if !exact.isEmpty { return exact }
            }
            let stereo = formatsAtTargetRate.filter { $0.mChannelsPerFrame == 2 }
            return stereo.isEmpty ? formatsAtTargetRate : stereo
        }()

        guard let bestBitDepth = selectBestBitDepth(from: channelMatchedFormats.map(\.mBitsPerChannel), targetDepth: bitDepth) else {
            return nil
        }
        return channelMatchedFormats.first { $0.mSampleRate == targetRate && $0.mBitsPerChannel == bestBitDepth }
    }

    static func expandRangedFormats(
        _ rangedFormats: [AudioStreamRangedDescription], supportedSampleRates: [Float64]
    ) -> [AudioStreamBasicDescription] {
        var results = [AudioStreamBasicDescription]()
        for ranged in rangedFormats {
            guard ranged.mFormat.mFormatID == 0 || ranged.mFormat.mFormatID == kAudioFormatLinearPCM else { continue }
            var coveredRates = Set<Double>()
            if ranged.mFormat.mSampleRate > 0 {
                results.append(ranged.mFormat)
                coveredRates.insert(ranged.mFormat.mSampleRate)
            }
            let minRate = ranged.mSampleRateRange.mMinimum
            let maxRate = ranged.mSampleRateRange.mMaximum
            if minRate > 0 && maxRate >= minRate {
                for supportedRate in supportedSampleRates
                where supportedRate >= minRate && supportedRate <= maxRate && !coveredRates.contains(supportedRate) {
                    var concrete = ranged.mFormat
                    concrete.mSampleRate = supportedRate
                    results.append(concrete)
                    coveredRates.insert(supportedRate)
                }
            }
        }
        return results
    }
}

/// Manages cache key generation, TTL validation, and eviction for parsed log statistics.
enum LogStatsCachePolicy {
    static let defaultTTL: TimeInterval = 0.8
    static let maxEntries: Int = 16

    static func audioQueueCacheKey(process: String, generation: UInt64, since: Date?) -> String {
        let sinceKey = since.map { String(Int64(($0.timeIntervalSince1970 * 1000).rounded())) } ?? "all"
        return "aq:\(process):\(generation):\(sinceKey)"
    }

    static func appleMusicCacheKey(process: String) -> String { "am:\(process)" }

    static func prune(
        _ cache: inout [String: (stats: [CMPlayerStats], at: Date)],
        currentGeneration: UInt64, now: Date = Date(), ttl: TimeInterval = defaultTTL, maxEntries: Int = maxEntries
    ) {
        let currentGenPrefix = ":\(currentGeneration):"
        cache = cache.filter { key, value in
            guard now.timeIntervalSince(value.at) < ttl else { return false }
            return !key.hasPrefix("aq:") || key.contains(currentGenPrefix)
        }
        if cache.count > maxEntries { cache.removeAll() }
    }
}

/// Selects a safe lookback window for AudioQueue logs written while the next
/// track was being prebuffered, without re-consuming logs already applied to
/// the previous track.
enum AudioQueueLogBoundaryPolicy {
    static let prebufferedLookbackWindow: TimeInterval = 15.0

    static func prebufferedFallbackSince(
        trackChangeBoundary: Date?,
        previousTrackConsumedLogDate: Date?,
        previousTrackStartedAt: Date? = nil,
        maxLookback: TimeInterval = prebufferedLookbackWindow
    ) -> Date? {
        guard let trackChangeBoundary else { return nil }
        let earliest = trackChangeBoundary.addingTimeInterval(-maxLookback)
        var candidate = earliest
        if let previousTrackStartedAt {
            candidate = max(candidate, previousTrackStartedAt)
        }
        if let previousTrackConsumedLogDate {
            let afterPrevious = previousTrackConsumedLogDate.addingTimeInterval(0.001)
            candidate = max(candidate, afterPrevious)
        }
        guard candidate < trackChangeBoundary else { return nil }
        return candidate
    }
}

enum ActiveCoreAudioOutputPolicy {
    static func hasActiveOutput(
        in processes: [AudioProcessSnapshot],
        on deviceID: AudioObjectID?,
        pid: pid_t?,
        bundleIdentifier: String?
    ) -> Bool {
        guard let deviceID else { return false }
        return processes.contains { process in
            guard process.isRunningOutput, process.outputDeviceIDs.contains(deviceID) else { return false }
            if let pid, process.pid == pid { return true }
            return bundleIdentifier.map { process.bundleIdentifier == $0 } ?? false
        }
    }
}

enum PlayerTrackInfoPolicy {
    static func isTransientTransitionPause(
        isPlaying: Bool?,
        isSameSong: Bool,
        shouldAccept: Bool,
        bundleIdentifier: String,
        hasActiveCoreAudioOutput: Bool
    ) -> Bool {
        isPlaying == false
            && !isSameSong
            && shouldAccept
            && bundleIdentifier != PlayerProfile.appleMusic.bundleIdentifier
            && hasActiveCoreAudioOutput
    }

    static func shouldPauseForStopEvent(isPlaying: Bool?, isTransientTransitionPause: Bool) -> Bool {
        isPlaying == false && !isTransientTransitionPause
    }
}

enum DeviceFormatVerification {
    static func isSampleRateApplied(targetRate: Float64, nominalRate: Float64?, rateSetOk: Bool) -> Bool {
        guard rateSetOk, let nominalRate else { return false }
        return abs(nominalRate - targetRate) < 1.0
    }

    static func isPhysicalFormatApplied(
        targetRate: Float64, targetBitDepth: UInt32,
        streamPhysicalFormat: AudioStreamBasicDescription?, nominalRate: Float64?
    ) -> Bool {
        guard let streamPhysicalFormat,
              abs(streamPhysicalFormat.mSampleRate - targetRate) < 1.0,
              streamPhysicalFormat.mBitsPerChannel == targetBitDepth else { return false }
        if let nominalRate, abs(nominalRate - targetRate) >= 1.0 { return false }
        return true
    }

    struct FallbackFormatState: Equatable {
        let sampleRate: Float64?
        let bitDepth: Int?
        var hasConfirmedSampleRate: Bool { sampleRate != nil }
    }

    static func fallbackStateOnFailure(
        nominalRate: Float64?, streamPhysicalFormat: AudioStreamBasicDescription?,
        currentOutputBitDepth: Int?, previousSampleRate: Float64?, previousBitDepth: Int?
    ) -> FallbackFormatState {
        let positiveRate: (Float64?) -> Float64? = { $0.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } }
        let fallbackRate = positiveRate(nominalRate)
            ?? positiveRate(streamPhysicalFormat?.mSampleRate)
            ?? positiveRate(previousSampleRate)
        let validStreamDepth = streamPhysicalFormat.map { Int($0.mBitsPerChannel) }.flatMap { $0 > 0 ? $0 : nil }
        return FallbackFormatState(sampleRate: fallbackRate, bitDepth: validStreamDepth ?? currentOutputBitDepth ?? previousBitDepth)
    }

    static func resolveAppliedBitDepth(
        isBitDepthDetectionEnabled: Bool, sourceReportedBitDepth: Int?, targetBitDepth: UInt32,
        readBackBitDepth: Int?, currentOutputBitDepth: Int?, previousBitDepth: Int?
    ) -> Int? {
        if isBitDepthDetectionEnabled && sourceReportedBitDepth != nil {
            return readBackBitDepth ?? Int(targetBitDepth)
        }
        return readBackBitDepth ?? currentOutputBitDepth ?? previousBitDepth
    }
}

// MARK: - Multi-Player Arbitration

enum PlayerPlaybackStatus: Equatable {
    case playing, paused, stopped, unknown
}

enum PlaybackWriteAuthorityPolicy {
    static let maxEvaluationAge: TimeInterval = 6
    static let maxLiveAnswerAge: TimeInterval = 0.35

    static func activeOutputPIDs(in processes: [AudioProcessSnapshot], on deviceID: AudioObjectID) -> Set<pid_t> {
        Set(processes.lazy.filter { $0.isRunningOutput && $0.outputDeviceIDs.contains(deviceID) }.map(\.pid))
    }

    static func isEvaluationCurrent(
        evaluatedAt: Date?, evaluatedOutputPIDs: Set<pid_t>, activeOutputPIDs: Set<pid_t>, now: Date = Date()
    ) -> Bool {
        guard let evaluatedAt, evaluatedOutputPIDs == activeOutputPIDs else { return false }
        let age = now.timeIntervalSince(evaluatedAt)
        return age >= 0 && age < maxEvaluationAge
    }

    static func canWrite(
        targetBundleIdentifier: String?, activePlayers: Set<String>, evaluatedPlayers: Set<String>,
        confirmedSinglePlayer: String?, isArbitrationPending: Bool, playbackStatus: PlayerPlaybackStatus
    ) -> Bool {
        guard let targetBundleIdentifier, activePlayers == evaluatedPlayers,
              activePlayers.contains(targetBundleIdentifier), confirmedSinglePlayer == targetBundleIdentifier,
              !isArbitrationPending, playbackStatus == .playing else { return false }
        return true
    }

    static func needsPollingQuery(
        activePlayers: Set<String>, evaluatedPlayers: Set<String>,
        statuses: [String: PlayerPlaybackStatus], isPending: Bool, isEvaluationCurrent: Bool = true
    ) -> Bool {
        guard !isPending else { return false }
        return activePlayers != evaluatedPlayers
            || (!activePlayers.isEmpty && !isEvaluationCurrent)
            || activePlayers.contains { (statuses[$0] ?? .unknown) == .unknown }
    }
}

enum MediaRemoteFormatSnapshotPolicy {
    static func readStableSnapshot(
        readPID: @escaping (@escaping (Int32) -> Void) -> Void,
        readInfo: @escaping (@escaping ([String: Any]?) -> Void) -> Void,
        completion: @escaping ((pid: pid_t, info: [String: Any])?) -> Void
    ) {
        readPID { before in
            guard before > 0 else { completion(nil); return }
            readInfo { info in
                guard let info else { completion(nil); return }
                readPID { after in
                    completion(before == after ? (pid_t(before), info) : nil)
                }
            }
        }
    }

    static func playbackRate(_ number: NSNumber?) -> Double? {
        guard let rate = number?.doubleValue, rate.isFinite, rate >= 0 else { return nil }
        return rate
    }

    static func accepts(
        expectedPID: pid_t?, expectedBundleIdentifier: String?,
        activePIDBefore: pid_t?, activePIDAfter: pid_t?, activeBundleIdentifier: String?
    ) -> Bool {
        guard let activePIDBefore, let activePIDAfter,
              activePIDBefore > 0, activePIDAfter > 0, activePIDBefore == activePIDAfter else { return false }
        if let expectedPID, activePIDBefore != expectedPID { return false }
        if let expectedBundleIdentifier, activeBundleIdentifier != expectedBundleIdentifier { return false }
        return true
    }
}

// MARK: - Playback Record Validator

enum PlayerPlaybackRecordValidator {
    static let defaultMaxFreshness: TimeInterval = 15.0

    static func isValid(
        recordPID: pid_t?, recordTimestamp: Date, activeProcessPIDs: Set<pid_t>,
        appProcessID: pid_t, appLaunchDate: Date?, now: Date = Date(), maxFreshness: TimeInterval = defaultMaxFreshness
    ) -> Bool {
        guard let effectivePID = recordPID,
              activeProcessPIDs.contains(effectivePID) || effectivePID == appProcessID else { return false }
        if let launchDate = appLaunchDate, recordTimestamp < launchDate { return false }
        let age = now.timeIntervalSince(recordTimestamp)
        return age >= -1.0 && age <= maxFreshness
    }

    static func recentStatus(isFresh: Bool, isPlaying: Bool?, hasOtherAudioSource: Bool) -> PlayerPlaybackStatus? {
        guard isFresh, let isPlaying else { return nil }
        if !isPlaying { return .paused }
        return hasOtherAudioSource ? nil : .playing
    }

    static func statusFromLiveSnapshot(
        recordBundleIdentifier: String, recordPID: pid_t, recordIsPlaying: Bool?, recordTimestamp: Date,
        liveBundleIdentifier: String?, livePID: pid_t?, liveIsPlaying: Bool?,
        isSameTrack: Bool, requiresLiveEvidence: Bool = false,
        now: Date = Date(), maxFreshness: TimeInterval = defaultMaxFreshness
    ) -> PlayerPlaybackStatus {
        // A verified playing peer does not undo this process's explicit pause.
        let age = now.timeIntervalSince(recordTimestamp)
        if !requiresLiveEvidence, recordIsPlaying == false, age >= -1.0, age <= maxFreshness,
           let peer = liveBundleIdentifier, peer != recordBundleIdentifier,
           MultiPlayerArbitrationPolicy.registeredBundleIdentifiers.contains(peer),
           let livePID, livePID > 0, livePID != recordPID, liveIsPlaying == true {
            return .paused
        }
        guard liveBundleIdentifier == recordBundleIdentifier, livePID == recordPID, let liveIsPlaying else {
            return .unknown
        }
        if !liveIsPlaying { return .paused }
        return isSameTrack ? .playing : .unknown
    }
}

enum SampleRateMatchMode: Equatable {
    case ignore, requireExact, rejectMismatchIfReported
}

struct PlayerTrackIdentity: Equatable {
    let playerTrackID: String?
    let title: String?
    let artist: String?
    let album: String?
    let durationMicros: Double?
    let sampleRate: Double?

    init(
        playerTrackID: String? = nil, title: String? = nil, artist: String? = nil,
        album: String? = nil, durationMicros: Double? = nil, sampleRate: Double? = nil
    ) {
        self.playerTrackID = Self.normalized(playerTrackID)
        self.title = Self.normalized(title)
        self.artist = Self.normalized(artist)
        self.album = Self.normalized(album)
        self.durationMicros = durationMicros
        self.sampleRate = sampleRate
    }

    private static func normalized(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    static func matches(expected: PlayerTrackIdentity, live: PlayerTrackIdentity, requiresMatchingSampleRate: Bool) -> Bool {
        matches(expected: expected, live: live, sampleRateMatchMode: requiresMatchingSampleRate ? .requireExact : .ignore)
    }

    static func matches(
        expected: PlayerTrackIdentity, live: PlayerTrackIdentity, sampleRateMatchMode: SampleRateMatchMode = .ignore
    ) -> Bool {
        if let expectedID = expected.playerTrackID, live.playerTrackID != expectedID { return false }
        guard expected.title != nil else { return false }
        let hasLiveMetadata = live.title != nil || live.artist != nil || live.album != nil
        if hasLiveMetadata {
            guard live.title == expected.title, live.artist == expected.artist, live.album == expected.album else { return false }
        } else if expected.playerTrackID == nil {
            return false
        }
        if expected.playerTrackID == nil,
           let expectedDuration = expected.durationMicros, expectedDuration > 0,
           let liveDuration = live.durationMicros, liveDuration > 0,
           abs(expectedDuration - liveDuration) > 1_000_000 {
            return false
        }
        if let expectedRate = expected.sampleRate {
            switch sampleRateMatchMode {
            case .ignore: break
            case .requireExact: if live.sampleRate != expectedRate { return false }
            case .rejectMismatchIfReported: if let liveRate = live.sampleRate, liveRate != expectedRate { return false }
            }
        }
        return true
    }
}

enum AppleMusicPlaybackStateReadResult: Equatable {
    case playing(sampleRate: Double?, trackIdentifier: String? = nil, title: String? = nil, artist: String? = nil, album: String? = nil)
    case notPlaying
    case unavailable
}

struct SpotifyPlaybackStateSnapshot: Equatable {
    let status: PlayerPlaybackStatus
    let trackIdentifier: String?
    let title: String?
    let artist: String?
    let album: String?
}

enum PlayerAppleScriptOutputParser {
    private static func normalizedField(_ fields: [String], at index: Int) -> String? {
        guard index < fields.count else { return nil }
        let text = fields[index].trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    static func parseAppleMusicPlaybackState(_ output: String) -> AppleMusicPlaybackStateReadResult {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "not playing" { return .notPlaying }

        let fields = output.trimmingCharacters(in: .newlines).components(separatedBy: "\u{1F}")
        if fields.first == "playing" {
            let rateField = fields.count > 1 ? fields[1].trimmingCharacters(in: .whitespacesAndNewlines) : "missing value"
            let sampleRate: Double?
            if rateField.isEmpty || rateField == "missing value" {
                sampleRate = nil
            } else if let valid = TrackFormatResolutionPolicy.validSampleRate(Double(rateField)) {
                sampleRate = valid
            } else {
                return .unavailable
            }
            return .playing(
                sampleRate: sampleRate,
                trackIdentifier: normalizedField(fields, at: 2),
                title: normalizedField(fields, at: 3),
                artist: normalizedField(fields, at: 4),
                album: normalizedField(fields, at: 5)
            )
        }

        if trimmed == "missing value" { return .playing(sampleRate: nil) }
        guard let sampleRate = TrackFormatResolutionPolicy.validSampleRate(Double(trimmed)) else { return .unavailable }
        return .playing(sampleRate: sampleRate)
    }

    static func parseSpotifyPlaybackState(_ output: String) -> SpotifyPlaybackStateSnapshot? {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        let fields = output.trimmingCharacters(in: .newlines).components(separatedBy: "\u{1F}")
        switch fields.first?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "" {
        case "playing":
            return SpotifyPlaybackStateSnapshot(
                status: .playing,
                trackIdentifier: normalizedField(fields, at: 1),
                title: normalizedField(fields, at: 2),
                artist: normalizedField(fields, at: 3),
                album: normalizedField(fields, at: 4)
            )
        case "paused": return SpotifyPlaybackStateSnapshot(status: .paused, trackIdentifier: nil, title: nil, artist: nil, album: nil)
        case "stopped": return SpotifyPlaybackStateSnapshot(status: .stopped, trackIdentifier: nil, title: nil, artist: nil, album: nil)
        default: return nil
        }
    }
}

struct PlayerPlaybackRecordSnapshot: Equatable {
    let bundleIdentifier: String
    let isPlaying: Bool?
    let processID: pid_t?
    let recordedAt: Date

    init(bundleIdentifier: String, isPlaying: Bool?, processID: pid_t? = nil, recordedAt: Date = Date()) {
        self.bundleIdentifier = bundleIdentifier
        self.isPlaying = isPlaying
        self.processID = processID
        self.recordedAt = recordedAt
    }
}

/// Manages arbitration query generations, conflict stabilization state versioning,
/// confirmed playing player sets, and conflict execution guards.
final class MultiPlayerArbitrationTracker {
    private(set) var queryGeneration: UInt64 = 0
    private(set) var stateVersion: UInt64 = 0
    private(set) var isStabilizationScheduled: Bool = false
    private(set) var scheduledStateVersion: UInt64?
    private(set) var scheduledTargetRate: Double?
    private(set) var scheduledPlayers: Set<String> = []
    private(set) var scheduledAt: Date?
    private(set) var lastKnownActivePlayers: Set<String> = []
    var isConflictActive: Bool = false

    @discardableResult
    func beginQuery() -> UInt64 {
        queryGeneration &+= 1
        return queryGeneration
    }

    func isQueryResultValid(queryGen: UInt64) -> Bool { queryGen == queryGeneration }

    @discardableResult
    func updateActiveOutputPlayers(_ players: Set<String>) -> Bool {
        guard players != lastKnownActivePlayers else { return false }
        lastKnownActivePlayers = players
        if isStabilizationScheduled {
            cancelStabilization(reason: "active players changed from \(scheduledPlayers) to \(players)")
        }
        return true
    }

    func scheduleStabilization(targetRate: Double, players: Set<String> = [], now: Date = Date()) -> (shouldSchedule: Bool, version: UInt64) {
        if isConflictActive { return (false, stateVersion) }
        if isStabilizationScheduled {
            if players.isEmpty || players == scheduledPlayers {
                return (false, scheduledStateVersion ?? stateVersion)
            }
            cancelStabilization(reason: "player members changed during stabilization")
        }
        stateVersion &+= 1
        isStabilizationScheduled = true
        scheduledStateVersion = stateVersion
        scheduledTargetRate = targetRate
        scheduledPlayers = players
        scheduledAt = now
        return (true, stateVersion)
    }

    func cancelStabilization(reason: String = "") {
        if isStabilizationScheduled { stateVersion &+= 1 }
        clearScheduledState()
    }

    func handleEmptyProcesses() {
        queryGeneration &+= 1
        stateVersion &+= 1
        clearScheduledState()
        lastKnownActivePlayers = []
        isConflictActive = false
    }

    func canCommitStabilization(
        timerVersion: UInt64, activeOutputPlayers: Set<String>, records: [String: PlayerPlaybackRecordSnapshot]? = nil
    ) -> Bool {
        guard isStabilizationScheduled, scheduledStateVersion == timerVersion,
              stateVersion == timerVersion, activeOutputPlayers.count >= 2 else { return false }
        if !scheduledPlayers.isEmpty, activeOutputPlayers != scheduledPlayers { return false }

        if let records {
            let playersToCheck = scheduledPlayers.isEmpty ? activeOutputPlayers : scheduledPlayers
            for player in playersToCheck {
                if let record = records[player], record.isPlaying == false {
                    guard let scheduledAt, record.recordedAt <= scheduledAt else { return false }
                }
            }
        }
        return true
    }

    @discardableResult
    func endStabilizationTimer(timerVersion: UInt64) -> Bool {
        guard isStabilizationScheduled, stateVersion == timerVersion else { return false }
        clearScheduledState(clearTargetRate: false)
        return true
    }

    @discardableResult
    func commitStabilization(timerVersion: UInt64) -> Bool {
        guard endStabilizationTimer(timerVersion: timerVersion) else { return false }
        markConflictActive()
        return true
    }

    func markConflictActive() { isConflictActive = true }

    func resetConflict() {
        isConflictActive = false
        clearScheduledState()
    }

    private func clearScheduledState(clearTargetRate: Bool = true) {
        isStabilizationScheduled = false
        scheduledStateVersion = nil
        if clearTargetRate { scheduledTargetRate = nil }
        scheduledPlayers = []
        scheduledAt = nil
    }
}

struct AudioProcessSnapshot: Equatable {
    let pid: pid_t
    let bundleIdentifier: String?
    let isRunningOutput: Bool
    let outputDeviceIDs: [AudioObjectID]
}

struct PlaybackOutputSnapshot: Equatable {
    struct OutputProcess: Hashable {
        let pid: pid_t
        let bundleIdentifier: String?
    }

    let deviceID: AudioObjectID
    let processes: Set<OutputProcess>

    init(deviceID: AudioObjectID, processes: [AudioProcessSnapshot]) {
        self.deviceID = deviceID
        self.processes = Set(processes.lazy
            .filter { process in
                process.isRunningOutput && process.outputDeviceIDs.contains(deviceID)
            }
            .map { process in
                OutputProcess(pid: process.pid, bundleIdentifier: process.bundleIdentifier)
            })
    }
}

enum MultiPlayerArbitrationAction: Equatable {
    case keepCurrent(reason: String)
    case singlePlayer(bundleIdentifier: String, isTransitionFromMultiPlayer: Bool)
    case multiPlayerConflict(targetRate: Double, isSupportedByDevice: Bool)
}

enum MultiPlayerArbitrationPolicy {
    static let registeredBundleIdentifiers: Set<String> = [
        "com.apple.Music", "com.spotify.client", "com.netease.163music", "com.tencent.QQMusicMac", "org.cogx.cog"
    ]

    static func registeredPlayersWithActiveOutput(
        processes: [AudioProcessSnapshot], controlledDeviceID: AudioObjectID?
    ) -> Set<String> {
        guard let controlledDeviceID else { return [] }
        return Set(processes.compactMap { proc in
            guard proc.isRunningOutput,
                  let bundleID = proc.bundleIdentifier,
                  registeredBundleIdentifiers.contains(bundleID),
                  proc.outputDeviceIDs.contains(controlledDeviceID) else { return nil }
            return bundleID
        })
    }

    static func shouldAcceptTrackEvent(
        forControlledDeviceID controlledDeviceID: AudioObjectID?, playerBundleIdentifier: String, processes: [AudioProcessSnapshot]
    ) -> Bool {
        registeredPlayersWithActiveOutput(processes: processes, controlledDeviceID: controlledDeviceID)
            .contains(playerBundleIdentifier)
    }

    static func evaluate(
        activeOutputPlayers: Set<String>, playbackStatuses: [String: PlayerPlaybackStatus],
        supportedSampleRates: [Double], previousWasMultiPlayer: Bool
    ) -> MultiPlayerArbitrationAction {
        var playingPlayers = Set<String>()
        for player in activeOutputPlayers {
            switch playbackStatuses[player] ?? .unknown {
            case .playing: playingPlayers.insert(player)
            case .paused, .stopped: break
            case .unknown: return .keepCurrent(reason: "Playback state for \(player) cannot be determined")
            }
        }
        if playingPlayers.isEmpty {
            return .keepCurrent(reason: "No registered player is currently playing")
        } else if playingPlayers.count == 1, let single = playingPlayers.first {
            return .singlePlayer(bundleIdentifier: single, isTransitionFromMultiPlayer: previousWasMultiPlayer)
        } else {
            return .multiPlayerConflict(targetRate: 48_000, isSupportedByDevice: supportedSampleRates.contains(48_000))
        }
    }
}

enum OutputDeviceSelectionPolicy {
    struct CandidateDevice: Equatable {
        let id: AudioObjectID
        let uid: String?
    }

    struct ReconciliationResult: Equatable {
        let selectedDeviceID: AudioObjectID?
        let didChange: Bool
    }

    static func reconcile(
        savedDeviceUID: String?, currentSelectedID: AudioObjectID?, availableDevices: [CandidateDevice]
    ) -> ReconciliationResult {
        guard let savedDeviceUID, !savedDeviceUID.isEmpty,
              let matched = availableDevices.first(where: { $0.uid == savedDeviceUID }) else {
            return ReconciliationResult(selectedDeviceID: nil, didChange: currentSelectedID != nil)
        }
        return ReconciliationResult(selectedDeviceID: matched.id, didChange: currentSelectedID != matched.id)
    }
}

enum UpdateChannel: String, CaseIterable {
    case stable, beta

    var allowedSparkleChannels: Set<String> {
        self == .beta ? [UpdateChannelPolicy.betaChannelIdentifier] : []
    }
}

enum UpdateChannelPolicy {
    static let betaChannelIdentifier = "beta"
    static let infoPlistChannelKey = "RateSyncUpdateChannel"
    static let userDefaultsKey = "com.biking.RateSync-Key-UpdateChannel"

    static var compiledDefaultChannel: String? {
        #if RATESYNC_BETA_CHANNEL
        return betaChannelIdentifier
        #else
        return nil
        #endif
    }

    static func parseChannel(_ rawValue: String?) -> UpdateChannel? {
        guard let normalized = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else { return nil }
        return UpdateChannel(rawValue: normalized)
    }

    static func defaultChannel(
        compiledAsBeta: Bool = (compiledDefaultChannel == betaChannelIdentifier),
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> UpdateChannel {
        (compiledAsBeta || parseChannel(infoDictionary?[infoPlistChannelKey] as? String) == .beta) ? .beta : .stable
    }

    static func resolvedChannel(
        persistedRawValue: String? = UserDefaults.standard.string(forKey: userDefaultsKey),
        compiledAsBeta: Bool = (compiledDefaultChannel == betaChannelIdentifier),
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> UpdateChannel {
        parseChannel(persistedRawValue) ?? defaultChannel(compiledAsBeta: compiledAsBeta, infoDictionary: infoDictionary)
    }

    static func allowedChannels(
        persistedRawValue: String? = UserDefaults.standard.string(forKey: userDefaultsKey),
        compiledAsBeta: Bool = (compiledDefaultChannel == betaChannelIdentifier),
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> Set<String> {
        resolvedChannel(persistedRawValue: persistedRawValue, compiledAsBeta: compiledAsBeta, infoDictionary: infoDictionary)
            .allowedSparkleChannels
    }
}

enum UserScriptValidator {
    /// A script must be an executable, regular file owned by the current user
    /// with no symlink in its path or group/world write bits.
    static func isValid(at path: String) -> Bool {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            RateSyncLog.switching.error("[Script] rejected: not found or is directory \(path, privacy: .public)")
            return false
        }
        guard fileManager.isExecutableFile(atPath: path) else {
            RateSyncLog.switching.error("[Script] rejected: not executable \(path, privacy: .public)")
            return false
        }
        let url = URL(fileURLWithPath: path)
        if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            RateSyncLog.switching.error("[Script] rejected: symlink \(path, privacy: .public)")
            return false
        }
        let resolved = url.resolvingSymlinksInPath().path
        guard resolved == url.standardized.path else {
            RateSyncLog.switching.error("[Script] rejected: intermediate symlink \(path, privacy: .public) -> \(resolved, privacy: .public)")
            return false
        }
        guard let attributes = try? fileManager.attributesOfItem(atPath: path),
              (attributes[.type] as? FileAttributeType) == .typeRegular,
              let owner = attributes[.ownerAccountName] as? String else {
            RateSyncLog.switching.error("[Script] rejected: not a regular owned file \(path, privacy: .public)")
            return false
        }
        if let permissions = attributes[.posixPermissions] as? Int, (permissions & 0o022) != 0 {
            RateSyncLog.switching.error("[Script] rejected: group/world writable \(path, privacy: .public)")
            return false
        }
        let currentUser = NSUserName()
        guard owner == currentUser else {
            RateSyncLog.switching.error("[Script] rejected: owner \(owner, privacy: .public) != \(currentUser, privacy: .public)")
            return false
        }
        return true
    }
}

// MARK: - System Access & Signal Probe Policies

enum SystemAccessStatus: Equatable {
    case full
    case standardUser(canReadOSLog: Bool)
    case unknown(canReadOSLog: Bool)

    var isOSLogAvailable: Bool {
        switch self {
        case .full: true
        case .standardUser(let canRead), .unknown(let canRead): canRead
        }
    }

    var isDegraded: Bool { !isOSLogAvailable }
}

enum SystemAccessPolicy {
    static func resolve(isAdminResult: Result<Bool, Error>, canOpenLocalLogStore: Bool) -> SystemAccessStatus {
        switch isAdminResult {
        case .success(true): canOpenLocalLogStore ? .full : .unknown(canReadOSLog: false)
        case .success(false): .standardUser(canReadOSLog: canOpenLocalLogStore)
        case .failure: .unknown(canReadOSLog: canOpenLocalLogStore)
        }
    }

    static func shouldQueryOSLog(
        isOSLogAvailable: Bool,
        consecutiveStoreFailures: Int,
        maxConsecutiveFailures: Int = 2,
        osLogGrantedAtLaunch: Bool = true,
        lastFailureAt: Date? = nil,
        now: Date = Date(),
        recoveryCooldown: TimeInterval = 45
    ) -> Bool {
        guard osLogGrantedAtLaunch else { return false }
        if isOSLogAvailable && consecutiveStoreFailures < maxConsecutiveFailures {
            return true
        }
        guard consecutiveStoreFailures >= maxConsecutiveFailures,
              let lastFailureAt,
              recoveryCooldown.isFinite,
              recoveryCooldown >= 0 else {
            return false
        }
        return now.timeIntervalSince(lastFailureAt) >= recoveryCooldown
    }
}

enum SignalProbeArbitrationPolicy {
    static func effectiveStatus(baseStatus: PlayerPlaybackStatus, signalVerdict: SignalProbeVerdict?) -> PlayerPlaybackStatus {
        (baseStatus == .unknown && signalVerdict == .sustainedAudible) ? .playing : baseStatus
    }
}
