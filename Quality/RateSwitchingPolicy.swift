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
    case appleMusicPriority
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
    // Includes a bounded player reply and asynchronous pause confirmation.
    static let commandDeadline = playerEventTimeout + Double(confirmationPolls) * confirmationInterval + 1

    // Allow an in-flight command, a recovery, and a final read/set/verify of
    // the saved volume before the application's last-resort logout deadline.
    static let terminationDeadline = 2 * commandDeadline + 3 * playerEventTimeout

    // Starts *after* pause confirmation. Leave time for the write, all USB
    // readbacks, the selected settle delay and a complete restart command.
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
        if generation != token.generation {
            return true
        }
        return !attempts.contains(token)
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

    func awaitingPlaybackEcho(track: Track?, generation: UInt64, player: String?, deviceUID: String?,
                              now: Date) -> Bool {
        guard let resumed, (0..<2).contains(now.timeIntervalSince(resumed.at)) else { return false }
        return resumed.token.track == track && resumed.token.generation == generation
            && resumed.token.player == player && resumed.token.deviceUID == deviceUID
    }

    mutating func consumesPlaybackEcho(track: Track, generation: UInt64, player: String?, deviceUID: String?,
                                       isPlaying: Bool?, now: Date) -> Bool {
        guard awaitingPlaybackEcho(track: track, generation: generation, player: player,
                                   deviceUID: deviceUID, now: now) else { return false }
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

    var ownsPause: Bool {
        phase != .finished
    }

    mutating func consumesTrackEvent(isCurrent: Bool, isPlaying: Bool?) -> Bool {
        guard isCurrent, phase != .finished else { return false }
        if isPlaying == false {
            receivedPause = ownsPause
            return receivedPause
        }
        // After our pause notification, a new play before our restart belongs
        // to the user. Relinquish ownership even if they immediately pause again.
        return !(receivedPause && isPlaying == true && phase != .restarting && phase != .recovering)
    }

    /// Returns false for out-of-order timers and completions. A failed write
    /// or an uncertain command restores playback at its existing position.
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

    static func updateCandidate(
        current: CandidateTracking?,
        rate: Float64,
        generation: UInt64,
        now: Date
    ) -> CandidateTracking {
        if let current, current.rate == rate, current.generation == generation {
            return current
        }
        return CandidateTracking(rate: rate, generation: generation, firstSeen: now)
    }

    static func requiredPersistence(isLocked: Bool, policy: RateGatePolicy) -> TimeInterval {
        isLocked ? policy.lockedOverride : policy.stability
    }

    static func isBoundarySatisfied(sinceTrackChange: TimeInterval, policy: RateGatePolicy) -> Bool {
        sinceTrackChange >= policy.boundary
    }

    static func isStabilitySatisfied(
        candidateFirstSeen: Date?,
        now: Date,
        requiredPersistence: TimeInterval
    ) -> Bool {
        guard let candidateFirstSeen else { return false }
        return now.timeIntervalSince(candidateFirstSeen) >= requiredPersistence
    }

    static func isConfirmed(
        sinceTrackChange: TimeInterval,
        candidateFirstSeen: Date?,
        now: Date,
        policy: RateGatePolicy,
        isLocked: Bool
    ) -> Bool {
        let boundarySatisfied = isBoundarySatisfied(sinceTrackChange: sinceTrackChange, policy: policy)
        let persistence = requiredPersistence(isLocked: isLocked, policy: policy)
        let stabilitySatisfied = isStabilitySatisfied(
            candidateFirstSeen: candidateFirstSeen,
            now: now,
            requiredPersistence: persistence
        )
        return boundarySatisfied && stabilitySatisfied
    }
}

enum RateSwitchingPolicy {
    static let maxPlausibleSampleRate: Double = 768_000
    static let maxPlausibleBitDepth: Int = 64

    static func gatePolicy(for source: RateSource) -> RateGatePolicy {
        switch source {
        case .audioQueueLog:
            return .audioQueue
        case .appleMusicFormatLog:
            return .appleMusicFormat
        case .staleAudioQueueLog, .mediaRemoteProbe, .appleMusicPriority, .appleMusicCurrentTrack, .decoderLog, .preset:
            return .standard
        }
    }

    static func shouldApplyBitDepthChange(
        isEnabled: Bool,
        reportedBitDepth: Int?,
        currentBitDepth: Int?,
        selectedBitDepth: Int
    ) -> Bool {
        isEnabled && reportedBitDepth != nil && currentBitDepth != selectedBitDepth
    }

    static func shouldAcceptUnverifiedMediaRemoteFormat(expectedPID: pid_t?) -> Bool {
        expectedPID == nil
    }
}

/// Validates and merges independent sample-rate and bit-depth signals for
/// non-Apple-Music players (such as Spotify's 44.1 kHz preset paired with
/// per-track bit-depth detection).
enum TrackFormatResolutionPolicy {
    struct BitDepthEvidence: Equatable {
        enum Source: Int, Comparable, Equatable {
            case sourceFormatLog = 1
            case mediaRemoteReport = 2

            static func < (lhs: Source, rhs: Source) -> Bool {
                lhs.rawValue < rhs.rawValue
            }
        }

        let bitDepth: Int
        let source: Source
        let date: Date
    }

    struct NonAppleMusicResolution {
        let stats: [CMPlayerStats]
        let source: RateSource
        let resolvedBitDepthEvidence: BitDepthEvidence?

        var resolvedBitDepth: Int? {
            resolvedBitDepthEvidence?.bitDepth
        }
    }

    static func validSampleRate(_ sampleRate: Double?) -> Double? {
        guard let sampleRate,
              sampleRate.isFinite,
              sampleRate > 0,
              sampleRate <= RateSwitchingPolicy.maxPlausibleSampleRate else {
            return nil
        }
        return sampleRate
    }

    static func validBitDepth(_ bitDepth: Int?) -> Int? {
        guard let bitDepth,
              bitDepth > 0,
              bitDepth <= RateSwitchingPolicy.maxPlausibleBitDepth else {
            return nil
        }
        return bitDepth
    }

    static func shouldPreferBitDepthEvidence(
        _ candidate: BitDepthEvidence,
        over existing: BitDepthEvidence?
    ) -> Bool {
        guard let existing else { return true }
        if candidate.source != existing.source {
            return candidate.source > existing.source
        }
        return candidate.date >= existing.date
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
        let probeEvidence = probeDepth.map {
            BitDepthEvidence(bitDepth: $0, source: .mediaRemoteReport, date: now)
        }
        let liveLogEvidence = logStats
            .compactMap { stat -> BitDepthEvidence? in
                guard let bitDepth = validBitDepth(stat.bitDepth) else { return nil }
                return BitDepthEvidence(bitDepth: bitDepth, source: .sourceFormatLog, date: stat.date)
            }
            .max(by: { $0.date < $1.date })

        var bestBitDepth = enableBitDepthDetection
            ? cachedBitDepthEvidence.flatMap { validBitDepth($0.bitDepth) != nil ? $0 : nil }
            : nil
        if let liveLogEvidence, shouldPreferBitDepthEvidence(liveLogEvidence, over: bestBitDepth) {
            bestBitDepth = liveLogEvidence
        }
        if let probeEvidence, shouldPreferBitDepthEvidence(probeEvidence, over: bestBitDepth) {
            bestBitDepth = probeEvidence
        }
        let mergedBitDepth = enableBitDepthDetection ? bestBitDepth?.bitDepth : probeDepth

        if let probeRate {
            let stat = CMPlayerStats(sampleRate: probeRate, bitDepth: mergedBitDepth, date: now)
            return NonAppleMusicResolution(
                stats: [stat],
                source: .mediaRemoteProbe,
                resolvedBitDepthEvidence: bestBitDepth
            )
        }

        if let presetRate = validSampleRate(presetSampleRate) {
            let source: RateSource
            if enableBitDepthDetection, bestBitDepth?.source == .mediaRemoteReport {
                source = .mediaRemoteProbe
            } else if enableBitDepthDetection, liveLogEvidence != nil {
                source = audioQueueSource
            } else if !enableBitDepthDetection, probeDepth != nil {
                source = .mediaRemoteProbe
            } else {
                source = .preset
            }
            let stat = CMPlayerStats(sampleRate: presetRate, bitDepth: mergedBitDepth, date: now)
            return NonAppleMusicResolution(
                stats: [stat],
                source: source,
                resolvedBitDepthEvidence: bestBitDepth
            )
        }

        if let first = logStats.first,
           let logRate = validSampleRate(first.sampleRate) {
            var mergedStats = logStats
            mergedStats[0] = CMPlayerStats(
                sampleRate: logRate,
                bitDepth: mergedBitDepth,
                date: first.date,
                isAppleMusicFormat: first.isAppleMusicFormat,
                isDolbyAtmos: first.isDolbyAtmos,
                isSpatialAudio: first.isSpatialAudio,
                trackIdentifier: first.trackIdentifier
            )
            let source: RateSource = (enableBitDepthDetection && bestBitDepth?.source == .mediaRemoteReport)
                || (!enableBitDepthDetection && probeDepth != nil)
                ? .mediaRemoteProbe
                : defaultLogSource
            return NonAppleMusicResolution(
                stats: mergedStats,
                source: source,
                resolvedBitDepthEvidence: bestBitDepth
            )
        }

        return NonAppleMusicResolution(
            stats: [],
            source: defaultLogSource,
            resolvedBitDepthEvidence: bestBitDepth
        )
    }
}

/// Bounds MediaRemote and OSLog format probing per track or playback-resume
/// window so missing fields do not permanently blacklist an app across tracks,
/// while avoiding unbounded polling and OSLog queries when bit depth is unknown.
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
        guard !isPaused else { return false }
        guard mediaRemoteMisses < Self.maxMediaRemoteMissesPerWindow else { return false }
        if !ignoreCooldown,
           let lastMediaRemoteProbeAt,
           now.timeIntervalSince(lastMediaRemoteProbeAt) < Self.probeCooldown {
            return false
        }
        return true
    }

    mutating func recordMediaRemoteAttempt(hasSampleRate: Bool, hasBitDepth: Bool, now: Date) {
        lastMediaRemoteProbeAt = now
        if hasSampleRate || hasBitDepth {
            mediaRemoteMisses = 0
        } else {
            mediaRemoteMisses += 1
        }
    }

    func shouldProbeLogs(
        hasPresetSampleRate: Bool,
        hasMediaRemoteBitDepth: Bool,
        enableBitDepthDetection: Bool,
        now: Date,
        ignoreCooldown: Bool = false
    ) -> Bool {
        guard !isPaused else { return false }
        guard hasPresetSampleRate else {
            return true
        }
        guard enableBitDepthDetection, !hasMediaRemoteBitDepth else {
            return false
        }
        guard logProbesWithoutBitDepth < Self.maxLogProbesWithoutBitDepthPerWindow else {
            return false
        }
        if !ignoreCooldown,
           let lastLogProbeAt,
           now.timeIntervalSince(lastLogProbeAt) < Self.probeCooldown {
            return false
        }
        return true
    }

    mutating func recordLogAttempt(foundBitDepth: Bool, now: Date) {
        lastLogProbeAt = now
        if foundBitDepth {
            logProbesWithoutBitDepth = 0
        } else {
            logProbesWithoutBitDepth += 1
        }
    }
}

enum AppleMusicSampleRateQueryResult: Equatable {
    case sampleRate(Double)
    case missingValue
    case notPlaying
    case unavailable

    var logLabel: String {
        switch self {
        case .sampleRate(let sampleRate): return "sampleRate=\(sampleRate)"
        case .missingValue: return "missing value"
        case .notPlaying: return "not playing"
        case .unavailable: return "unavailable"
        }
    }
}

enum AppleMusicSampleRateResolution: Equatable {
    case apply(Double)
    case retry(after: TimeInterval)
    case fallbackToLogs
    case noPlayback
}

enum AppleMusicSampleRatePolicy {
    static let maximumWait: TimeInterval = 6.0
    static let retryInterval: TimeInterval = 0.5

    static func resolution(
        for result: AppleMusicSampleRateQueryResult,
        elapsed: TimeInterval
    ) -> AppleMusicSampleRateResolution {
        switch result {
        case .sampleRate(let rate):
            guard rate.isFinite, rate > 0, rate <= RateSwitchingPolicy.maxPlausibleSampleRate else {
                return .fallbackToLogs
            }
            return .apply(rate)
        case .missingValue:
            let remaining = maximumWait - max(0, elapsed)
            guard remaining > 0 else { return .fallbackToLogs }
            return .retry(after: min(retryInterval, remaining))
        case .notPlaying:
            return .noPlayback
        case .unavailable:
            return .fallbackToLogs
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
        guard remaining > 0 else { return nil }
        return min(AppleMusicSampleRatePolicy.retryInterval, remaining)
    }

    /// The initial probe is bounded by the six-second current-track window,
    /// but a decoder line can arrive after that probe completed. Allow a
    /// cooldown-limited follow-up scan for the same playback generation within
    /// `maxProbeWindow`, while skipping scans when paused or inactive.
    static func shouldSchedule(
        generation: UInt64,
        scheduledGeneration: UInt64?,
        completedGeneration: UInt64?,
        lastCompletedAt: Date?,
        now: Date,
        trackStartedAt: Date? = nil,
        sampleRateState: AppleMusicSampleRateState = .waiting
    ) -> Bool {
        if sampleRateState == .notPlaying || sampleRateState == .inactive {
            return false
        }
        guard scheduledGeneration != generation else { return false }
        guard completedGeneration == generation else { return true }
        if let trackStartedAt, now.timeIntervalSince(trackStartedAt) > maxProbeWindow {
            return false
        }
        guard let lastCompletedAt else { return true }
        return now.timeIntervalSince(lastCompletedAt) >= refreshInterval
    }
}

enum AppleMusicPlaybackRecoveryPolicy {
    static let retryInterval: TimeInterval = 3.0
    static let maxResumeChecks: Int = 2

    /// A paused player can keep the same Now Playing track snapshot. Keep a
    /// bounded recheck for unlocked tracks so a quick pause/resume right after
    /// track change is caught, without polling indefinitely while paused.
    static func retryDelay(
        hasCurrentTrack: Bool,
        isTrackLocked: Bool = false,
        attempts: Int = 0
    ) -> TimeInterval? {
        guard hasCurrentTrack, !isTrackLocked, attempts < maxResumeChecks else {
            return nil
        }
        return retryInterval
    }
}

enum AppleMusicCurrentTrackRateAction: Equatable {
    case applyCurrentTrackRate
    case applyPriorityFormat
    case waitForAtmosProbe
    case fallbackToLogs
}

enum AppleMusicSampleRateState: Equatable {
    case inactive
    case waiting
    case querying
    case resolved(Double)
    case fallbackToLogs
    case notPlaying
}

enum AppleMusicCurrentTrackRatePolicy {
    /// Music can briefly expose the previous/rendering variant's rate while a
    /// high-resolution track is settling. Recheck the same track after this
    /// short cooldown instead of treating the first valid value as final.
    static let revalidationInterval: TimeInterval = 2.0
    static let maxRevalidationWindow: TimeInterval = 8.0
    static let recoveryProbeInterval: TimeInterval = 2.5
    static let maxRecoveryAttempts: Int = 2

    static func shouldRevalidate(
        lastQueriedAt: Date?,
        now: Date,
        trackStartedAt: Date? = nil,
        isTrackLocked: Bool = false
    ) -> Bool {
        if isTrackLocked,
           let trackStartedAt,
           now.timeIntervalSince(trackStartedAt) > maxRevalidationWindow {
            return false
        }
        guard let lastQueriedAt else { return true }
        return now.timeIntervalSince(lastQueriedAt) >= revalidationInterval
    }

    static func shouldPreserveCurrentTrackRateOnFallback(
        hasKnownCurrentTrackRate: Bool
    ) -> Bool {
        hasKnownCurrentTrackRate
    }

    static func shouldScheduleRecoveryProbe(
        state: AppleMusicSampleRateState,
        hasKnownCurrentTrackRate: Bool,
        attempts: Int
    ) -> Bool {
        if case .fallbackToLogs = state, !hasKnownCurrentTrackRate, attempts < maxRecoveryAttempts {
            return true
        }
        return false
    }

    static func action(
        hasCurrentTrackRate: Bool,
        hasPriorityEvidence: Bool,
        atmosProbeCompleted: Bool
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

        init(
            deviceUID: String?,
            sampleRate: Float64,
            bitDepth: Int? = nil,
            sourceSampleRate: Float64? = nil
        ) {
            self.deviceUID = deviceUID
            self.sampleRate = sampleRate
            self.bitDepth = bitDepth
            self.sourceSampleRate = sourceSampleRate
        }
    }

    /// Returns whether the active output device currently matches the format
    /// already confirmed for the current track (either via a completed switch
    /// in `lockedSampleRate` or an equal-rate confirmation in `confirmedMatch`).
    static func isDeviceMatched(
        lockedSampleRate: Float64?,
        lockedBitDepth: Int? = nil,
        lockedDeviceUID: String? = nil,
        confirmedMatch: ConfirmedDeviceMatch? = nil,
        currentDeviceUID: String?,
        currentDeviceSampleRate: Float64?,
        currentDeviceBitDepth: Int? = nil,
        enableBitDepthDetection: Bool = false
    ) -> Bool {
        let expectedSampleRate: Float64
        let expectedBitDepth: Int?
        let expectedDeviceUID: String?

        if let confirmedMatch {
            expectedSampleRate = confirmedMatch.sampleRate
            expectedBitDepth = confirmedMatch.bitDepth
            expectedDeviceUID = confirmedMatch.deviceUID
        } else if let lockedSampleRate {
            expectedSampleRate = lockedSampleRate
            expectedBitDepth = lockedBitDepth
            expectedDeviceUID = lockedDeviceUID
        } else {
            return false
        }

        if let expectedDeviceUID, let currentDeviceUID, expectedDeviceUID != currentDeviceUID {
            return false
        } else if expectedDeviceUID != nil && currentDeviceUID == nil {
            return false
        }

        guard let currentDeviceSampleRate,
              currentDeviceSampleRate == expectedSampleRate else {
            return false
        }

        if enableBitDepthDetection,
           let expectedBitDepth,
           let currentDeviceBitDepth,
           currentDeviceBitDepth != expectedBitDepth {
            return false
        }

        return true
    }

    /// Determines whether the periodic safety-net poll (`startPolling`) needs to run
    /// the full detection pipeline for the current track.
    ///
    /// - When Apple Music is paused (`.notPlaying`), periodic polling is skipped so
    ///   AppleScript and OSLogStore are not repeatedly queried while paused.
    /// - Once the current track has a confirmed device match on the active output device,
    ///   no pending candidate is waiting for confirmation, and the initial settling window
    ///   has elapsed, periodic polling skips in O(1) without querying AppleScript or OSLogStore.
    static func shouldPollTrack(
        hasCurrentTrack: Bool,
        isTrackLocked: Bool,
        isDeviceMatched: Bool? = nil,
        hasPendingCandidate: Bool,
        appleMusicState: AppleMusicSampleRateState,
        trackStartedAt: Date?,
        now: Date,
        isPlaybackPaused: Bool = false
    ) -> Bool {
        guard hasCurrentTrack else { return false }
        if isPlaybackPaused || appleMusicState == .notPlaying {
            return false
        }
        let settledOnDevice = isDeviceMatched ?? isTrackLocked
        if settledOnDevice && !hasPendingCandidate {
            if let trackStartedAt {
                return now.timeIntervalSince(trackStartedAt) <= settlingWindow
            }
            return false
        }
        return true
    }
}

/// Coalesces rapid or backlogged track-change and clear events into a single slot
/// while preserving causal ordering between `enqueue(_:)` and `enqueueClear()`.
///
/// When the serial switching queue is busy (e.g. during an `OSLogStore` scan),
/// newly arriving `TrackInfo` events (each carrying ~1–4 MiB of artwork) overwrite
/// `pending` under a lock and immediately release the superseded event instead of
/// accumulating N separate closures in the GCD queue.
final class PendingTrackEventCoalescer<Event> {
    enum Action {
        case event(Event)
        case clear
        case clearThenEvent(Event)
        case resetArbitration
        case resetArbitrationThenEvent(Event)

        var event: Event? {
            switch self {
            case .event(let event), .clearThenEvent(let event), .resetArbitrationThenEvent(let event):
                return event
            case .clear, .resetArbitration:
                return nil
            }
        }

        var includesClear: Bool {
            switch self {
            case .clear, .clearThenEvent:
                return true
            case .event, .resetArbitration, .resetArbitrationThenEvent:
                return false
            }
        }

        var includesResetArbitration: Bool {
            switch self {
            case .resetArbitration, .resetArbitrationThenEvent:
                return true
            case .event, .clear, .clearThenEvent:
                return false
            }
        }
    }

    private let lock = NSLock()
    private var pending: Action?
    private var isDrainScheduled = false

    /// Stores only the latest event, immediately releasing any superseded event.
    /// Preserves causal ordering if a clear occurred prior to this event while queued.
    /// When `shouldOverwrite` is provided and an existing event is pending, calls it under the lock;
    /// if it returns `false`, the new event is rejected without overwriting.
    /// When `merge` is provided and an existing event is pending, it merges existing state into the new event.
    /// Returns `true` if the caller should schedule a drain block on the target queue.
    func enqueue(
        _ event: Event,
        shouldOverwrite: ((Event, Event) -> Bool)? = nil,
        merge: ((Event, Event) -> Event)? = nil
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        if let existing = pending?.event {
            if let shouldOverwrite, !shouldOverwrite(existing, event) {
                return false
            }
            let merged = merge?(existing, event) ?? event
            switch pending {
            case .event:
                pending = .event(merged)
            case .clearThenEvent:
                pending = .clearThenEvent(merged)
            case .resetArbitrationThenEvent:
                pending = .resetArbitrationThenEvent(merged)
            default:
                pending = .event(merged)
            }
        } else {
            switch pending {
            case nil, .event:
                pending = .event(event)
            case .clear, .clearThenEvent:
                pending = .clearThenEvent(event)
            case .resetArbitration, .resetArbitrationThenEvent:
                pending = .resetArbitrationThenEvent(event)
            }
        }
        if isDrainScheduled {
            return false
        }
        isDrainScheduled = true
        return true
    }

    /// Enqueues a clear action, immediately releasing any pending event that arrived before it.
    /// Returns `true` if the caller should schedule a drain block on the target queue.
    @discardableResult
    func enqueueClear() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        pending = .clear
        if isDrainScheduled {
            return false
        }
        isDrainScheduled = true
        return true
    }

    /// Enqueues a reset of player arbitration state without clearing the now-playing track on output devices.
    /// If an event is pending, preserves it so it is processed under the fresh arbitration state.
    /// Returns `true` if the caller should schedule a drain block on the target queue.
    @discardableResult
    func enqueueResetArbitration() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        switch pending {
        case nil:
            pending = .resetArbitration
        case .event(let event):
            pending = .resetArbitrationThenEvent(event)
        case .clear, .clearThenEvent:
            // Explicit clear already resets arbitration and clears the track
            break
        case .resetArbitration, .resetArbitrationThenEvent:
            break
        }
        if isDrainScheduled {
            return false
        }
        isDrainScheduled = true
        return true
    }

    /// Atomically pops the next coalesced action (including whether a clear preceded the latest event).
    /// Keeps `isDrainScheduled = true` while items remain so incoming events coalesce into the active drain loop;
    /// resets `isDrainScheduled = false` only when the queue is drained and returns `nil`.
    func takeNextAction() -> Action? {
        lock.lock()
        defer { lock.unlock() }
        guard let next = pending else {
            isDrainScheduled = false
            return nil
        }
        pending = nil
        return next
    }

    /// Convenience for callers/tests that only inspect the latest pending event.
    func takeNext() -> Event? {
        takeNextAction()?.event
    }

    func clear() {
        _ = enqueueClear()
    }
}

enum PlayerTakeoverPolicy {
    static let defaultActivityWindow: TimeInterval = 15

    enum ActivePlayerRelation {
        case candidate
        case current
        case unknown
    }

    static func priorityIndex(
        for bundleIdentifier: String?,
        priority: [String]
    ) -> Int {
        guard let bundleIdentifier,
              let index = priority.firstIndex(of: bundleIdentifier) else {
            return priority.count
        }
        return index
    }

    /// Determines whether a newly observed source may replace the current
    /// source when the user selected automatic monitoring. A higher-priority
    /// source may take over immediately; a lower-priority source must wait
    /// until the current source has gone quiet long enough.
    static func shouldAccept(
        candidateBundleIdentifier: String?,
        currentBundleIdentifier: String?,
        currentLastSeenAt: Date?,
        now: Date,
        priority: [String],
        activityWindow: TimeInterval = defaultActivityWindow
    ) -> Bool {
        guard candidateBundleIdentifier != currentBundleIdentifier else { return true }
        guard currentBundleIdentifier != nil else { return true }

        let candidateIndex = priorityIndex(for: candidateBundleIdentifier, priority: priority)
        let currentIndex = priorityIndex(for: currentBundleIdentifier, priority: priority)
        if candidateIndex < currentIndex {
            return true
        }

        guard let currentLastSeenAt else { return true }
        return now.timeIntervalSince(currentLastSeenAt) > activityWindow
    }

    static func shouldAcceptAfterActivePlayerCheck(
        activePlayerRelation: ActivePlayerRelation,
        candidateBundleIdentifier: String?,
        currentBundleIdentifier: String?,
        currentLastSeenAt: Date?,
        now: Date,
        priority: [String],
        activityWindow: TimeInterval = defaultActivityWindow
    ) -> Bool {
        switch activePlayerRelation {
        case .candidate:
            return shouldAccept(
                candidateBundleIdentifier: candidateBundleIdentifier,
                currentBundleIdentifier: currentBundleIdentifier,
                currentLastSeenAt: currentLastSeenAt,
                now: now,
                priority: priority,
                activityWindow: activityWindow
            )
        case .current:
            return false
        case .unknown:
            return shouldAccept(
                candidateBundleIdentifier: candidateBundleIdentifier,
                currentBundleIdentifier: currentBundleIdentifier,
                currentLastSeenAt: currentLastSeenAt,
                now: now,
                priority: priority,
                activityWindow: activityWindow
            )
        }
    }
}

enum MenuSelectionState {
    static func effectiveSelectedIdentifier(
        selectedIdentifier: String?,
        temporaryLockIdentifier: String?
    ) -> String? {
        temporaryLockIdentifier ?? selectedIdentifier
    }

    static func isSelected(
        selectedIdentifier: String?,
        optionIdentifier: String?
    ) -> Bool {
        selectedIdentifier == optionIdentifier
    }
}

enum MonitoredSourceDecision: Equatable {
    case deliver
    case ignore

    static func decide(
        monitoredBundleIdentifier: String?,
        incomingBundleIdentifier: String?
    ) -> Self {
        guard let monitoredBundleIdentifier else { return .deliver }
        return incomingBundleIdentifier == monitoredBundleIdentifier ? .deliver : .ignore
    }
}

enum SourceIdentityPolicy {
    static func effectiveBundleIdentifier(
        reportedBundleIdentifier: String?,
        resolvedBundleIdentifier: String?,
        preferredBundleIdentifier: String?
    ) -> String? {
        if let preferredBundleIdentifier,
           reportedBundleIdentifier.map(PlayerProfile.registeredBundleIdentifiers.contains) == true,
           reportedBundleIdentifier != preferredBundleIdentifier,
           resolvedBundleIdentifier == preferredBundleIdentifier {
            return resolvedBundleIdentifier
        }
        if let reportedBundleIdentifier, let resolvedBundleIdentifier,
           reportedBundleIdentifier != resolvedBundleIdentifier { return nil }
        return reportedBundleIdentifier ?? resolvedBundleIdentifier
    }
}

enum MenuLabelPolicy {
    static func playerPriorityTitle(index: Int, localizedName: String) -> String {
        "\(index). \(localizedName)"
    }
}

enum AppleMusicPriorityPolicy {
    static func shouldPrioritize(
        monitoredBundleIdentifier: String?,
        sourceBundleIdentifier: String?,
        priority: [String] = PlayerProfile.defaultPriorityBundleIdentifiers,
        temporarySourceLockBundleIdentifier: String? = nil
    ) -> Bool {
        monitoredBundleIdentifier == nil
            && temporarySourceLockBundleIdentifier == nil
            && sourceBundleIdentifier != PlayerProfile.appleMusic.bundleIdentifier
            && priority.first == PlayerProfile.appleMusic.bundleIdentifier
    }
}

enum AppleMusicFormatPolicy {
    enum Resolution: Equatable {
        case logEvidence
        case cachedFallback
        case requestAppleScript
        case noFormat
    }

    static func shouldUseAppleScriptFallback(
        hasKnownFormat: Bool,
        hasAttemptedFallback: Bool = false
    ) -> Bool {
        !hasKnownFormat && !hasAttemptedFallback
    }

    static func resolution(
        hasLogEvidence: Bool,
        hasLogStats: Bool,
        hasCachedFallback: Bool,
        hasAttemptedFallback: Bool,
        isPlaying: Bool
    ) -> Resolution {
        if hasLogEvidence {
            return .logEvidence
        }
        if hasCachedFallback {
            return .cachedFallback
        }
        if !hasLogStats, isPlaying, !hasAttemptedFallback {
            return .requestAppleScript
        }
        return .noFormat
    }

    static func shouldReplaceCachedFormat(
        currentIsPriorityFormat: Bool,
        incomingIsPriorityFormat: Bool,
        currentIsAttributedToTrack: Bool = true,
        incomingIsNewer: Bool = false
    ) -> Bool {
        if incomingIsPriorityFormat {
            return true
        }
        if !currentIsPriorityFormat {
            return true
        }
        return !currentIsAttributedToTrack && incomingIsNewer
    }

    /// Priority format evidence (Dolby Atmos / Spatial Audio) may only bypass AppleScript or
    /// override a confirmed current-track sample rate when it is fresh for the current track
    /// AND explicitly attributed to the current playback track.
    static func canOverrideConfirmedTrackRate(
        formatEvidence: CMPlayerStats?,
        expectedTrackID: String? = nil,
        expectedTrackTitle: String? = nil,
        trackStartedAt: Date?,
        isAttributedToCurrentTrack: Bool = false
    ) -> Bool {
        guard let formatEvidence, formatEvidence.isPriorityAppleMusicFormat else {
            return false
        }
        if let trackStartedAt, formatEvidence.date < trackStartedAt {
            return false
        }
        return isAttributedToCurrentTrack
            || formatEvidence.isAttributed(trackID: expectedTrackID, title: expectedTrackTitle)
    }

    enum LiveVerificationOutcome: Equatable {
        case authorized
        case rejected
        case requiresEvidenceRecollection(discoveredTrackID: String)
    }

    /// Determines how strictly the final live Apple Music playback check must match
    /// the candidate sample rate.
    ///
    /// - Confirmed AppleScript current-track rates require an exact live sample-rate match.
    /// - Priority Atmos / Spatial Audio logs that are not mismatched with the current track
    ///   use their own rendering sample rate (e.g. 48 kHz even when the track property is 96 kHz),
    ///   so live sample-rate comparison is ignored.
    /// - Ordinary PCM format logs and decoder logs must obey any live sample rate reported
    ///   by Apple Music (`.rejectMismatchIfReported`).
    static func sampleRateMatchMode(
        for source: RateSource,
        format: CMPlayerStats,
        expectedTrackID: String? = nil,
        expectedTrackTitle: String? = nil
    ) -> SampleRateMatchMode {
        if source == .appleMusicCurrentTrack {
            return .requireExact
        }
        if format.isPriorityAppleMusicFormat
            && !format.isMismatched(trackID: expectedTrackID, title: expectedTrackTitle) {
            return .ignore
        }
        return .rejectMismatchIfReported
    }

    /// Evaluates Apple Music's live playback identity against a pending write candidate.
    ///
    /// When the candidate had no bound track ID (`expected.playerTrackID == nil`),
    /// live verification discovers a track ID for the first time (`live.playerTrackID != nil`),
    /// and either live verification has no sample rate (`live.sampleRate == nil`) or
    /// `sampleRateMatchMode == .ignore` (Atmos/spatial candidates), the old candidate cannot be
    /// trusted to belong to the newly identified track. Keep the DAC unchanged and re-collect
    /// evidence for that track ID.
    static func verifyLiveWriteCandidate(
        expected: PlayerTrackIdentity,
        live: PlayerTrackIdentity,
        sampleRateMatchMode: SampleRateMatchMode
    ) -> LiveVerificationOutcome {
        guard PlayerTrackIdentity.matches(
            expected: expected,
            live: live,
            sampleRateMatchMode: sampleRateMatchMode
        ) else {
            return .rejected
        }
        if expected.playerTrackID == nil,
           let discoveredTrackID = live.playerTrackID,
           live.sampleRate == nil || sampleRateMatchMode == .ignore {
            return .requiresEvidenceRecollection(discoveredTrackID: discoveredTrackID)
        }
        return .authorized
    }

    /// Filters parsed Apple Music console logs for fallback resolution.
    ///
    /// - Explicitly mismatched logs (carrying a non-private identifier for another track) are always rejected.
    /// - Unattributed high-level format logs (`isAppleMusicFormat` with no identifier or `<private>`) must not
    ///   predate `trackStartedAt`, preventing stale Atmos/format logs from a previous track's tail from entering.
    /// - Decoder logs (`!isAppleMusicFormat`) and explicitly matched format logs may use `toleranceThreshold`
    ///   (`lastTrackChangeDate`, slightly before the MediaRemote notification arrival time) because
    ///   a new track often begins decoding slightly before the track-change notification arrives.
    static func filterFallbackLogs(
        _ rawStats: [CMPlayerStats],
        expectedTrackID: String? = nil,
        expectedTrackTitle: String? = nil,
        trackStartedAt: Date?,
        toleranceThreshold: Date?
    ) -> [CMPlayerStats] {
        rawStats.filter { stat in
            switch stat.attribution(trackID: expectedTrackID, title: expectedTrackTitle) {
            case .mismatched:
                return false
            case .matched:
                if let toleranceThreshold {
                    return stat.date >= toleranceThreshold
                }
                if let trackStartedAt {
                    return stat.date >= trackStartedAt
                }
                return true
            case .unattributed:
                if stat.isAppleMusicFormat, let trackStartedAt {
                    return stat.date >= trackStartedAt
                }
                if let toleranceThreshold {
                    return stat.date >= toleranceThreshold
                }
                if let trackStartedAt {
                    return stat.date >= trackStartedAt
                }
                return true
            }
        }
    }

    /// Determines the effective sample rate for an Apple Music track.
    ///
    /// Confirmed current-track queries from AppleScript take precedence over unattributed log evidence.
    /// Priority format logs (Dolby Atmos / Spatial Audio) may only override a confirmed `scriptRate`
    /// when they are both fresh and attributed to the current track.
    ///
    /// Freshness & provenance validation:
    /// - Attributed priority format evidence (Dolby Atmos / Spatial Audio) dictates the spatial rendering rate.
    /// - Confirmed AppleScript current-track query rate takes precedence over unattributed Atmos or decoder logs.
    /// - Evidence carrying a known mismatched track identifier is always excluded.
    /// - When the current-track query is unavailable (nil or non-positive), fallback to fresh log evidence:
    ///   - If both formatEvidence and decoderEvidence are valid for the current window, the newer one takes precedence.
    ///   - Decoder evidence may use `decoderToleranceThreshold` (`lastTrackChangeDate`) when provided so
    ///     pre-notification decoding of the new track is not lost.
    static func effectiveSampleRate(
        scriptRate: Double?,
        decoderEvidence: CMPlayerStats?,
        formatEvidence: CMPlayerStats?,
        trackStartedAt: Date? = nil,
        expectedTrackID: String? = nil,
        expectedTrackTitle: String? = nil,
        isFormatAttributedToCurrentTrack: Bool = false,
        decoderToleranceThreshold: Date? = nil
    ) -> Double? {
        let validScriptRate: Double? = {
            guard let rate = scriptRate,
                  rate.isFinite,
                  rate > 0,
                  rate <= RateSwitchingPolicy.maxPlausibleSampleRate else {
                return nil
            }
            return rate
        }()
        let validDecoderRate: Double? = {
            guard let decoderEvidence,
                  !decoderEvidence.isMismatched(trackID: expectedTrackID, title: expectedTrackTitle),
                  let rate = Optional(decoderEvidence.sampleRate),
                  rate.isFinite,
                  rate > 0,
                  rate <= RateSwitchingPolicy.maxPlausibleSampleRate else {
                return nil
            }
            return rate
        }()
        let validFormatRate: Double? = {
            guard let formatEvidence,
                  !formatEvidence.isMismatched(trackID: expectedTrackID, title: expectedTrackTitle),
                  let rate = Optional(formatEvidence.sampleRate),
                  rate.isFinite,
                  rate > 0,
                  rate <= RateSwitchingPolicy.maxPlausibleSampleRate else {
                return nil
            }
            return rate
        }()

        let isAttributedFormat = isFormatAttributedToCurrentTrack
            || (formatEvidence?.isAttributed(trackID: expectedTrackID, title: expectedTrackTitle) == true)

        let isStalePreTrackFormat: Bool = {
            if isAttributedFormat { return false }
            guard let trackStartedAt = trackStartedAt, let formatEvidence = formatEvidence else { return false }
            return formatEvidence.date < trackStartedAt
        }()

        // 1. Fresh priority formats (Dolby Atmos / Spatial Audio) attributed to the current track take precedence.
        if canOverrideConfirmedTrackRate(
            formatEvidence: formatEvidence,
            expectedTrackID: expectedTrackID,
            expectedTrackTitle: expectedTrackTitle,
            trackStartedAt: trackStartedAt,
            isAttributedToCurrentTrack: isFormatAttributedToCurrentTrack
        ), let formatRate = validFormatRate {
            return formatRate
        }

        // 2. Confirmed current-track query takes precedence over unattributed logs or stale pre-track logs.
        if let scriptRate = validScriptRate {
            return scriptRate
        }

        // 3. Fallback when current-track query is unavailable.
        let decoderBoundary = decoderToleranceThreshold ?? trackStartedAt
        let isStalePreTrackDecoder: Bool = {
            guard let decoderBoundary, let decoderEvidence else { return false }
            return decoderEvidence.date < decoderBoundary
        }()

        if let formatRate = validFormatRate,
           let formatEvidence = formatEvidence,
           !isStalePreTrackFormat {
            if let decoderRate = validDecoderRate,
               let decoderEvidence = decoderEvidence,
               !isStalePreTrackDecoder {
                return formatEvidence.date >= decoderEvidence.date ? formatRate : decoderRate
            }
            return formatRate
        }

        if let decoderRate = validDecoderRate,
           !isStalePreTrackDecoder {
            return decoderRate
        }

        return nil
    }

    /// Selects the preferred log evidence and its `RateSource` during Apple Music log fallback.
    ///
    /// - Explicitly mismatched logs (`.mismatched`) are always rejected.
    /// - Unattributed format logs predating `trackStartedAt` are rejected.
    /// - Explicitly matched evidence takes precedence over unattributed evidence; otherwise the newer log wins.
    static func preferredFallbackEvidence(
        formatEvidence: CMPlayerStats?,
        decoderEvidence: CMPlayerStats?,
        expectedTrackID: String? = nil,
        expectedTrackTitle: String? = nil,
        trackStartedAt: Date? = nil,
        decoderToleranceThreshold: Date? = nil
    ) -> (stat: CMPlayerStats, source: RateSource)? {
        let validFormat: CMPlayerStats? = {
            guard let formatEvidence else { return nil }
            switch formatEvidence.attribution(trackID: expectedTrackID, title: expectedTrackTitle) {
            case .mismatched:
                return nil
            case .matched:
                if let boundary = decoderToleranceThreshold ?? trackStartedAt, formatEvidence.date < boundary {
                    return nil
                }
                return formatEvidence
            case .unattributed:
                if let trackStartedAt, formatEvidence.date < trackStartedAt {
                    return nil
                }
                return formatEvidence
            }
        }()

        let validDecoder: CMPlayerStats? = {
            guard let decoderEvidence else { return nil }
            guard !decoderEvidence.isMismatched(trackID: expectedTrackID, title: expectedTrackTitle) else {
                return nil
            }
            if let boundary = decoderToleranceThreshold ?? trackStartedAt, decoderEvidence.date < boundary {
                return nil
            }
            return decoderEvidence
        }()

        if let validFormat, let validDecoder {
            let formatMatched = validFormat.isAttributed(trackID: expectedTrackID, title: expectedTrackTitle)
            let decoderMatched = validDecoder.isAttributed(trackID: expectedTrackID, title: expectedTrackTitle)
            if formatMatched && !decoderMatched {
                return (validFormat, .appleMusicFormatLog)
            }
            if decoderMatched && !formatMatched {
                return (validDecoder, .decoderLog)
            }
            if validDecoder.date > validFormat.date {
                return (validDecoder, .decoderLog)
            }
            return (validFormat, .appleMusicFormatLog)
        }

        if let validFormat {
            return (validFormat, .appleMusicFormatLog)
        }
        if let validDecoder {
            return (validDecoder, .decoderLog)
        }
        return nil
    }

    static func bitDepthEvidence(
        formatEvidence: CMPlayerStats?,
        fallbackEvidence: CMPlayerStats?,
        decoderEvidence: CMPlayerStats? = nil,
        targetSampleRate: Double? = nil,
        expectedTrackID: String? = nil,
        expectedTrackTitle: String? = nil
    ) -> Int? {
        let candidates = [formatEvidence, decoderEvidence, fallbackEvidence].compactMap { stat -> CMPlayerStats? in
            guard let stat, stat.bitDepth != nil else { return nil }
            guard !stat.isMismatched(trackID: expectedTrackID, title: expectedTrackTitle) else { return nil }
            if let targetSampleRate, abs(stat.sampleRate - targetSampleRate) >= 1.0 {
                return nil
            }
            return stat
        }

        guard !candidates.isEmpty else { return nil }

        let bestCandidate = candidates.max { lhs, rhs in
            let lhsAttributed = lhs.isAttributed(trackID: expectedTrackID, title: expectedTrackTitle)
            let rhsAttributed = rhs.isAttributed(trackID: expectedTrackID, title: expectedTrackTitle)
            if lhsAttributed != rhsAttributed {
                return !lhsAttributed && rhsAttributed
            }
            return lhs.date < rhs.date
        }

        return bestCandidate?.bitDepth
    }
}

/// Selects the device format closest to the format reported by the player.
/// This is deliberately stateless so the matching policy can be tested apart
/// from CoreAudio and the event-driven switching pipeline.
enum AudioFormatSelector {
    /// Selects the best bit depth from available depths for a target depth.
    /// Prefers the smallest bit depth that can accommodate the target depth (lossless containment).
    /// If all available depths are smaller than the target depth, picks the highest available depth.
    static func selectBestBitDepth(
        from availableDepths: [UInt32],
        targetDepth: Int32
    ) -> UInt32? {
        let accommodating = availableDepths.filter { Int32($0) >= targetDepth }
        if !accommodating.isEmpty {
            return accommodating.min()
        }
        return availableDepths.max()
    }

    static func nearestFormat(
        sampleRate: Float64,
        bitDepth: Int32,
        supportedSampleRates: [Float64],
        formats: [AudioStreamBasicDescription],
        preferSampleRateMultiples: Bool
    ) -> AudioStreamBasicDescription? {
        guard let closestRate = supportedSampleRates.min(by: {
            abs($0 - sampleRate) < abs($1 - sampleRate)
        }) else {
            return nil
        }

        var targetRate = closestRate
        if preferSampleRateMultiples,
           closestRate != sampleRate,
           supportedSampleRates.contains(sampleRate / 2) {
            targetRate = sampleRate / 2
        }

        let formatsAtTargetRate = formats.filter { $0.mSampleRate == targetRate }
        guard let bestBitDepth = selectBestBitDepth(
            from: formatsAtTargetRate.map(\.mBitsPerChannel),
            targetDepth: bitDepth
        ) else {
            return nil
        }

        return formatsAtTargetRate.first {
            $0.mSampleRate == targetRate && $0.mBitsPerChannel == bestBitDepth
        }
    }

    /// Expands CoreAudio ranged physical formats into concrete formats across supported sample rates.
    ///
    /// CoreAudio drivers may use `kAudioStreamAnyRate` (0.0) with an `AudioValueRange` to specify
    /// continuous ranges (e.g. 44.1 kHz - 96 kHz). For each rate supported by the device within
    /// the range, a concrete format with that rate is produced so standard exact rate matching succeeds.
    static func expandRangedFormats(
        _ rangedFormats: [AudioStreamRangedDescription],
        supportedSampleRates: [Float64]
    ) -> [AudioStreamBasicDescription] {
        var results = [AudioStreamBasicDescription]()
        for ranged in rangedFormats {
            var coveredRates = Set<Double>()
            if ranged.mFormat.mSampleRate > 0 {
                results.append(ranged.mFormat)
                coveredRates.insert(ranged.mFormat.mSampleRate)
            }
            let minRate = ranged.mSampleRateRange.mMinimum
            let maxRate = ranged.mSampleRateRange.mMaximum
            if minRate > 0 && maxRate >= minRate {
                for supportedRate in supportedSampleRates {
                    if supportedRate >= minRate && supportedRate <= maxRate {
                        if !coveredRates.contains(supportedRate) {
                            var concrete = ranged.mFormat
                            concrete.mSampleRate = supportedRate
                            results.append(concrete)
                            coveredRates.insert(supportedRate)
                        }
                    }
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

    /// Generates the cache key for AudioQueue log statistics.
    /// Incorporates the current track generation and the filtering `since` boundary
    /// so different tracks or different filter thresholds never collide or share entries.
    static func audioQueueCacheKey(
        process: String,
        generation: UInt64,
        since: Date?
    ) -> String {
        let sinceKey = since.map { String(Int64(($0.timeIntervalSince1970 * 1000).rounded())) } ?? "all"
        return "aq:\(process):\(generation):\(sinceKey)"
    }

    /// Generates the cache key for Apple Music log statistics.
    static func appleMusicCacheKey(process: String) -> String {
        return "am:\(process)"
    }

    /// Prunes expired entries, drops entries belonging to old playback generations,
    /// and ensures the cache does not exceed its maximum capacity.
    static func prune(
        _ cache: inout [String: (stats: [CMPlayerStats], at: Date)],
        currentGeneration: UInt64,
        now: Date = Date(),
        ttl: TimeInterval = defaultTTL,
        maxEntries: Int = maxEntries
    ) {
        let currentGenPrefix = ":\(currentGeneration):"
        cache = cache.filter { key, value in
            guard now.timeIntervalSince(value.at) < ttl else { return false }
            if key.hasPrefix("aq:") {
                return key.contains(currentGenPrefix)
            }
            return true
        }
        if cache.count > maxEntries {
            cache.removeAll()
        }
    }
}

enum DeviceFormatVerification {
    /// Evaluates whether a requested sample rate was successfully applied.
    ///
    /// Driver nominal sample rate must be reported, must indicate success,
    /// and must match the target within nominal tolerance (< 1.0 Hz).
    /// Measured clock rate (`actualSampleRate`) is intentionally not used because
    /// crystal oscillator jitter (e.g. 47999.8 Hz) would falsely register as failure.
    static func isSampleRateApplied(
        targetRate: Float64,
        nominalRate: Float64?,
        rateSetOk: Bool
    ) -> Bool {
        guard rateSetOk, let nominalRate = nominalRate else { return false }
        return abs(nominalRate - targetRate) < 1.0
    }

    /// Evaluates whether a requested physical stream format (sample rate + bit depth)
    /// was successfully applied to the device stream.
    ///
    /// Requires readback of the stream's physical format. Both sample rate and
    /// bit depth must match the target format. If driver nominal rate is also available,
    /// it must also match within tolerance.
    static func isPhysicalFormatApplied(
        targetRate: Float64,
        targetBitDepth: UInt32,
        streamPhysicalFormat: AudioStreamBasicDescription?,
        nominalRate: Float64?
    ) -> Bool {
        guard let streamPhysicalFormat = streamPhysicalFormat else {
            return false
        }
        let streamRateMatches = abs(streamPhysicalFormat.mSampleRate - targetRate) < 1.0
        let bitDepthMatches = streamPhysicalFormat.mBitsPerChannel == targetBitDepth
        guard streamRateMatches && bitDepthMatches else {
            return false
        }
        if let nominalRate = nominalRate, abs(nominalRate - targetRate) >= 1.0 {
            return false
        }
        return true
    }

    struct FallbackFormatState: Equatable {
        let sampleRate: Float64?
        let bitDepth: Int?

        var hasConfirmedSampleRate: Bool {
            sampleRate != nil
        }
    }

    /// Resolves the fallback state to record when applying a format to an audio device fails.
    ///
    /// Never falls back to the rejected target rate: if the device's current format cannot be
    /// read back and there is no previously confirmed sample rate, `sampleRate` remains `nil`
    /// (unconfirmed) so subsequent polling will retry applying the target format.
    static func fallbackStateOnFailure(
        nominalRate: Float64?,
        streamPhysicalFormat: AudioStreamBasicDescription?,
        currentOutputBitDepth: Int?,
        previousSampleRate: Float64?,
        previousBitDepth: Int?
    ) -> FallbackFormatState {
        let validNominal = nominalRate.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let validStreamRate = streamPhysicalFormat.map(\.mSampleRate).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let validPreviousRate = previousSampleRate.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let fallbackRate = validNominal ?? validStreamRate ?? validPreviousRate

        let validStreamDepth = streamPhysicalFormat.map { Int($0.mBitsPerChannel) }.flatMap { $0 > 0 ? $0 : nil }
        let fallbackBitDepth = validStreamDepth ?? currentOutputBitDepth ?? previousBitDepth
        return FallbackFormatState(sampleRate: fallbackRate, bitDepth: fallbackBitDepth)
    }

    /// Determines the effective applied bit depth to report to status, widgets, and user scripts.
    ///
    /// When bit depth switching is enabled and a target depth was set, prefers the stream's
    /// read-back physical bit depth.
    /// When bit depth switching is disabled (or the source did not report one), the device
    /// was not configured with a new bit depth, so the verified read-back bit depth of the device
    /// (or existing confirmed device depth) must be preserved instead of reporting an unapplied target depth.
    static func resolveAppliedBitDepth(
        isBitDepthDetectionEnabled: Bool,
        sourceReportedBitDepth: Int?,
        targetBitDepth: UInt32,
        readBackBitDepth: Int?,
        currentOutputBitDepth: Int?,
        previousBitDepth: Int?
    ) -> Int? {
        if isBitDepthDetectionEnabled && sourceReportedBitDepth != nil {
            return readBackBitDepth ?? Int(targetBitDepth)
        }
        return readBackBitDepth ?? currentOutputBitDepth ?? previousBitDepth
    }
}

// MARK: - Multi-Player Arbitration

enum PlayerPlaybackStatus: Equatable {
    case playing
    case paused
    case stopped
    case unknown
}

enum PlaybackWriteAuthorityPolicy {
    static let maxEvaluationAge: TimeInterval = 6
    static let maxLiveAnswerAge: TimeInterval = 0.35

    static func activeOutputPIDs(in processes: [AudioProcessSnapshot], on deviceID: AudioObjectID) -> Set<pid_t> {
        Set(processes.lazy.filter {
            $0.isRunningOutput && $0.outputDeviceIDs.contains(deviceID)
        }.map(\.pid))
    }

    static func isEvaluationCurrent(
        evaluatedAt: Date?, evaluatedOutputPIDs: Set<pid_t>, activeOutputPIDs: Set<pid_t>, now: Date = Date()
    ) -> Bool {
        guard let evaluatedAt, evaluatedOutputPIDs == activeOutputPIDs else { return false }
        let age = now.timeIntervalSince(evaluatedAt)
        return age >= 0 && age < maxEvaluationAge
    }

    static func canWrite(
        targetBundleIdentifier: String?,
        activePlayers: Set<String>,
        evaluatedPlayers: Set<String>,
        confirmedSinglePlayer: String?,
        isArbitrationPending: Bool,
        playbackStatus: PlayerPlaybackStatus
    ) -> Bool {
        guard let targetBundleIdentifier,
              activePlayers == evaluatedPlayers,
              activePlayers.contains(targetBundleIdentifier),
              confirmedSinglePlayer == targetBundleIdentifier,
              !isArbitrationPending,
              playbackStatus == .playing else {
            return false
        }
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
                    guard before == after else { completion(nil); return }
                    completion((pid_t(before), info))
                }
            }
        }
    }

    static func playbackRate(_ number: NSNumber?) -> Double? {
        guard let rate = number?.doubleValue, rate.isFinite, rate >= 0 else { return nil }
        return rate
    }

    static func accepts(
        expectedPID: pid_t?,
        expectedBundleIdentifier: String?,
        activePIDBefore: pid_t?,
        activePIDAfter: pid_t?,
        activeBundleIdentifier: String?
    ) -> Bool {
        guard let activePIDBefore,
              let activePIDAfter,
              activePIDBefore > 0,
              activePIDAfter > 0,
              activePIDBefore == activePIDAfter else {
            return false
        }
        if let expectedPID, activePIDBefore != expectedPID {
            return false
        }
        if let expectedBundleIdentifier, activeBundleIdentifier != expectedBundleIdentifier {
            return false
        }
        return true
    }
}

// MARK: - Playback Record Validator

enum PlayerPlaybackRecordValidator {
    static let defaultMaxFreshness: TimeInterval = 15.0

    /// Validates whether a cached playback record is valid, fresh, and belongs to the active process.
    ///
    /// - Parameter recordPID: The process ID captured when the record was created.
    /// - Parameter recordTimestamp: The timestamp when the record was captured.
    /// - Parameter activeProcessPIDs: PIDs currently outputting audio according to Core Audio.
    /// - Parameter appProcessID: The PID of the running application instance.
    /// - Parameter appLaunchDate: The launch date of the application instance (if available).
    /// - Parameter now: The current time.
    /// - Parameter maxFreshness: The maximum acceptable age of the record (default: 15s).
    static func isValid(
        recordPID: pid_t?,
        recordTimestamp: Date,
        activeProcessPIDs: Set<pid_t>,
        appProcessID: pid_t,
        appLaunchDate: Date?,
        now: Date = Date(),
        maxFreshness: TimeInterval = defaultMaxFreshness
    ) -> Bool {
        // 1. Process identity validation: PID must match active audio process or running application PID.
        guard let effectivePID = recordPID else { return false }
        let pidMatches = activeProcessPIDs.contains(effectivePID) || effectivePID == appProcessID
        guard pidMatches else { return false }

        // 2. Launch date validation: record must not predate current app instance launch.
        if let launchDate = appLaunchDate, recordTimestamp < launchDate {
            return false
        }

        // 3. Freshness validation: record must not be older than maxFreshness or in the far future.
        let age = now.timeIntervalSince(recordTimestamp)
        guard age >= -1.0 && age <= maxFreshness else {
            return false
        }

        return true
    }

    static func recentStatus(isFresh: Bool, isPlaying: Bool?, hasOtherAudioSource: Bool) -> PlayerPlaybackStatus? {
        guard isFresh, let isPlaying else { return nil }
        if !isPlaying { return .paused }
        return hasOtherAudioSource ? nil : .playing
    }

    static func statusFromLiveSnapshot(
        recordBundleIdentifier: String,
        recordPID: pid_t,
        recordIsPlaying: Bool?,
        recordTimestamp: Date,
        liveBundleIdentifier: String?,
        livePID: pid_t?,
        liveIsPlaying: Bool?,
        isSameTrack: Bool,
        requiresLiveEvidence: Bool = false,
        now: Date = Date(),
        maxFreshness: TimeInterval = defaultMaxFreshness
    ) -> PlayerPlaybackStatus {
        // A verified playing peer does not undo this process's explicit pause.
        let age = now.timeIntervalSince(recordTimestamp)
        if !requiresLiveEvidence, recordIsPlaying == false, age >= -1.0, age <= maxFreshness, let peer = liveBundleIdentifier,
           peer != recordBundleIdentifier, MultiPlayerArbitrationPolicy.registeredBundleIdentifiers.contains(peer),
           let livePID, livePID > 0, livePID != recordPID, liveIsPlaying == true {
            return .paused
        }
        guard liveBundleIdentifier == recordBundleIdentifier,
              livePID == recordPID,
              let liveIsPlaying else {
            return .unknown
        }
        if !liveIsPlaying { return .paused }
        return isSameTrack ? .playing : .unknown
    }
}

enum SampleRateMatchMode: Equatable {
    case ignore
    case requireExact
    case rejectMismatchIfReported
}

struct PlayerTrackIdentity: Equatable {
    let playerTrackID: String?
    let title: String?
    let artist: String?
    let album: String?
    let durationMicros: Double?
    let sampleRate: Double?

    init(
        playerTrackID: String? = nil,
        title: String? = nil,
        artist: String? = nil,
        album: String? = nil,
        durationMicros: Double? = nil,
        sampleRate: Double? = nil
    ) {
        self.playerTrackID = Self.normalized(playerTrackID)
        self.title = Self.normalized(title)
        self.artist = Self.normalized(artist)
        self.album = Self.normalized(album)
        self.durationMicros = durationMicros
        self.sampleRate = sampleRate
    }

    private static func normalized(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    static func matches(
        expected: PlayerTrackIdentity,
        live: PlayerTrackIdentity,
        requiresMatchingSampleRate: Bool
    ) -> Bool {
        matches(
            expected: expected,
            live: live,
            sampleRateMatchMode: requiresMatchingSampleRate ? .requireExact : .ignore
        )
    }

    static func matches(
        expected: PlayerTrackIdentity,
        live: PlayerTrackIdentity,
        sampleRateMatchMode: SampleRateMatchMode = .ignore
    ) -> Bool {
        if let expectedID = expected.playerTrackID {
            guard live.playerTrackID == expectedID else {
                return false
            }
        }
        guard expected.title != nil else {
            return false
        }
        let hasLiveMetadata = live.title != nil || live.artist != nil || live.album != nil
        if hasLiveMetadata {
            guard live.title == expected.title,
                  live.artist == expected.artist,
                  live.album == expected.album else {
                return false
            }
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
            case .ignore:
                break
            case .requireExact:
                guard live.sampleRate == expectedRate else {
                    return false
                }
            case .rejectMismatchIfReported:
                if let liveRate = live.sampleRate {
                    guard liveRate == expectedRate else {
                        return false
                    }
                }
            }
        }
        return true
    }
}

enum AppleMusicPlaybackStateReadResult: Equatable {
    case playing(
        sampleRate: Double?,
        trackIdentifier: String? = nil,
        title: String? = nil,
        artist: String? = nil,
        album: String? = nil
    )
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
    static func parseAppleMusicPlaybackState(_ output: String) -> AppleMusicPlaybackStateReadResult {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "not playing" { return .notPlaying }

        let fields = output
            .trimmingCharacters(in: .newlines)
            .components(separatedBy: "\u{1F}")
        if fields.first == "playing" {
            let rateField = fields.count > 1 ? fields[1].trimmingCharacters(in: .whitespacesAndNewlines) : "missing value"
            let sampleRate: Double?
            if rateField.isEmpty || rateField == "missing value" {
                sampleRate = nil
            } else if let parsed = Double(rateField),
                      parsed.isFinite,
                      parsed > 0,
                      parsed <= RateSwitchingPolicy.maxPlausibleSampleRate {
                sampleRate = parsed
            } else {
                return .unavailable
            }
            let normalizedField: (Int) -> String? = { idx in
                guard idx < fields.count else { return nil }
                let text = fields[idx].trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? nil : text
            }
            return .playing(
                sampleRate: sampleRate,
                trackIdentifier: normalizedField(2),
                title: normalizedField(3),
                artist: normalizedField(4),
                album: normalizedField(5)
            )
        }

        if trimmed == "missing value" { return .playing(sampleRate: nil) }
        guard let sampleRate = Double(trimmed),
              sampleRate.isFinite,
              sampleRate > 0,
              sampleRate <= RateSwitchingPolicy.maxPlausibleSampleRate else {
            return .unavailable
        }
        return .playing(sampleRate: sampleRate)
    }

    static func parseSpotifyPlaybackState(_ output: String) -> SpotifyPlaybackStateSnapshot? {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        let fields = output
            .trimmingCharacters(in: .newlines)
            .components(separatedBy: "\u{1F}")
        let stateToken = fields.first?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        switch stateToken {
        case "playing":
            let normalizedField: (Int) -> String? = { idx in
                guard idx < fields.count else { return nil }
                let text = fields[idx].trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? nil : text
            }
            return SpotifyPlaybackStateSnapshot(
                status: .playing,
                trackIdentifier: normalizedField(1),
                title: normalizedField(2),
                artist: normalizedField(3),
                album: normalizedField(4)
            )
        case "paused":
            return SpotifyPlaybackStateSnapshot(status: .paused, trackIdentifier: nil, title: nil, artist: nil, album: nil)
        case "stopped":
            return SpotifyPlaybackStateSnapshot(status: .stopped, trackIdentifier: nil, title: nil, artist: nil, album: nil)
        default:
            return nil
        }
    }
}

struct PlayerPlaybackRecordSnapshot: Equatable {
    let bundleIdentifier: String
    let isPlaying: Bool?
    let processID: pid_t?
    let recordedAt: Date

    init(
        bundleIdentifier: String,
        isPlaying: Bool?,
        processID: pid_t? = nil,
        recordedAt: Date = Date()
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.isPlaying = isPlaying
        self.processID = processID
        self.recordedAt = recordedAt
    }
}

/// Manages arbitration query generations, conflict stabilization state versioning,
/// confirmed playing player sets, and conflict execution guards.
///
/// Ensures:
/// 1. Query generation is bumped at start of query, discarding late/stale query returns (P2-3).
/// 2. Duplicate confirmations of conflict do not invalidate or reschedule running stabilization timer (P1).
/// 3. Inactive/empty processes immediately invalidate pending queries and cancel stabilization (P2-3).
/// 4. Player pause/stop events immediately cancel stabilization and advance stateVersion (P2-new).
/// 5. Stabilization timer verification checks stateVersion, active streams, and confirms no active player has paused (P2-new).
/// 6. Binds confirmed playing members: member set changes invalidate timer and bump stateVersion (P2-P17-2).
/// 7. Premature conflict active flag is eliminated: only set active after hardware verification confirms success (P2-P17-1).
final class MultiPlayerArbitrationTracker {
    /// Incremented on every async query dispatch; used to discard stale query completions.
    private(set) var queryGeneration: UInt64 = 0

    /// State version tracking conflict status and player state changes.
    /// Incremented whenever:
    /// - A new stabilization window is scheduled;
    /// - Any player pauses, stops, or changes playback state;
    /// - Active player members change;
    /// - Conflict is cancelled or active processes become empty.
    private(set) var stateVersion: UInt64 = 0

    /// Whether a stabilization timer is currently waiting.
    private(set) var isStabilizationScheduled: Bool = false

    /// The state version for which the current stabilization timer was scheduled.
    private(set) var scheduledStateVersion: UInt64?

    /// The target rate scheduled for stabilization.
    private(set) var scheduledTargetRate: Double?

    /// The confirmed player members for which stabilization was scheduled.
    private(set) var scheduledPlayers: Set<String> = []

    /// The timestamp when stabilization was scheduled.
    private(set) var scheduledAt: Date?

    /// Last observed active output players on the controlled device.
    private(set) var lastKnownActivePlayers: Set<String> = []

    /// Whether multi-player conflict is currently active on the device.
    var isConflictActive: Bool = false

    /// Starts a new arbitration query, bumping generation upfront.
    @discardableResult
    func beginQuery() -> UInt64 {
        queryGeneration &+= 1
        return queryGeneration
    }

    /// Verifies if an async query result matches the current generation.
    func isQueryResultValid(queryGen: UInt64) -> Bool {
        return queryGen == queryGeneration
    }

    /// Updates active output player members on the controlled device.
    /// If members change while stabilization is pending, cancels timer and advances stateVersion.
    @discardableResult
    func updateActiveOutputPlayers(_ players: Set<String>) -> Bool {
        if players == lastKnownActivePlayers {
            return false
        }
        lastKnownActivePlayers = players
        if isStabilizationScheduled {
            cancelStabilization(reason: "active players changed from \(scheduledPlayers) to \(players)")
        }
        return true
    }

    /// Schedules a stabilization window for a detected conflict with confirmed playing players.
    /// Returns true if a NEW timer should be scheduled, along with the captured timer version.
    /// If stabilization is already scheduled for the SAME players, returns false without invalidating it (P1).
    /// If players changed, old timer is cancelled and a new timer is scheduled.
    func scheduleStabilization(targetRate: Double, players: Set<String> = [], now: Date = Date()) -> (shouldSchedule: Bool, version: UInt64) {
        if isConflictActive {
            return (false, stateVersion)
        }
        if isStabilizationScheduled {
            if players.isEmpty || players == scheduledPlayers {
                // Already scheduled for identical players: keep running timer!
                return (false, scheduledStateVersion ?? stateVersion)
            }
            // Players changed: cancel old and start fresh stabilization window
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

    /// Cancels stabilization when a player pauses, stops, or switches to single player.
    /// Bumps stateVersion so any in-flight stabilization timers are rejected as stale.
    func cancelStabilization(reason: String = "") {
        if isStabilizationScheduled {
            stateVersion &+= 1
        }
        isStabilizationScheduled = false
        scheduledStateVersion = nil
        scheduledTargetRate = nil
        scheduledPlayers = []
        scheduledAt = nil
    }

    /// Cancels all pending work when active processes become empty.
    func handleEmptyProcesses() {
        queryGeneration &+= 1
        stateVersion &+= 1
        isStabilizationScheduled = false
        scheduledStateVersion = nil
        scheduledTargetRate = nil
        scheduledPlayers = []
        scheduledAt = nil
        lastKnownActivePlayers = []
        isConflictActive = false
    }

    /// Verifies if a stabilization timer is eligible to commit 48 kHz upon expiration.
    /// Checks:
    /// 1. Timer state version must match scheduledStateVersion and current stateVersion.
    /// 2. Active output players count >= 2.
    /// 3. Active output players must match the confirmed scheduled players set.
    /// 4. Confirmed playing players: no member of scheduledPlayers has reported pause/stop after scheduling.
    func canCommitStabilization(
        timerVersion: UInt64,
        activeOutputPlayers: Set<String>,
        records: [String: PlayerPlaybackRecordSnapshot]? = nil
    ) -> Bool {
        guard isStabilizationScheduled else { return false }
        guard scheduledStateVersion == timerVersion else { return false }
        guard stateVersion == timerVersion else { return false }
        guard activeOutputPlayers.count >= 2 else { return false }
        if !scheduledPlayers.isEmpty {
            guard activeOutputPlayers == scheduledPlayers else { return false }
        }

        // Check latest player records: only a pause reported AFTER stabilization confirmation vetoes commit!
        if let records = records {
            let playersToCheck = scheduledPlayers.isEmpty ? activeOutputPlayers : scheduledPlayers
            for player in playersToCheck {
                if let record = records[player], record.isPlaying == false {
                    if let scheduledAt = self.scheduledAt {
                        if record.recordedAt > scheduledAt {
                            return false
                        }
                    } else {
                        return false
                    }
                }
            }
        }

        return true
    }

    /// Called when the stabilization timer fires and validation passes.
    /// Finishes the stabilization timer without prematurely marking conflict active.
    @discardableResult
    func endStabilizationTimer(timerVersion: UInt64) -> Bool {
        guard isStabilizationScheduled, stateVersion == timerVersion else { return false }
        isStabilizationScheduled = false
        scheduledStateVersion = nil
        scheduledPlayers = []
        scheduledAt = nil
        return true
    }

    /// Called when the stabilization timer completes and hardware write is immediately confirmed.
    @discardableResult
    func commitStabilization(timerVersion: UInt64) -> Bool {
        guard endStabilizationTimer(timerVersion: timerVersion) else { return false }
        markConflictActive()
        return true
    }

    /// Marks multi-player conflict as active AFTER hardware confirms target rate applied.
    func markConflictActive() {
        isConflictActive = true
    }

    /// Resets conflict state (e.g. when returning to single player, idle, or write failed).
    func resetConflict() {
        isConflictActive = false
        isStabilizationScheduled = false
        scheduledStateVersion = nil
        scheduledTargetRate = nil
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

enum MultiPlayerArbitrationAction: Equatable {
    /// 0 registered players playing -> keep current sample rate, do not switch on pause.
    case keepCurrent(reason: String)
    /// 1 registered player playing -> single player playback.
    case singlePlayer(bundleIdentifier: String, isTransitionFromMultiPlayer: Bool)
    /// >= 2 registered players playing simultaneously -> switch output to 48 kHz (if supported).
    case multiPlayerConflict(targetRate: Double, isSupportedByDevice: Bool)
}

enum MultiPlayerArbitrationPolicy {
    /// Four registered players monitored by RateSync.
    static let registeredBundleIdentifiers: Set<String> = [
        "com.apple.Music",
        "com.spotify.client",
        "com.netease.163music",
        "com.tencent.QQMusicMac"
    ]

    /// Deduplicates audio processes by registered player and filters only those outputting
    /// to the currently controlled audio device.
    ///
    /// - Non-registered processes (browsers, Finder, system sounds) are ignored.
    /// - Multiple audio processes belonging to the same player are counted as 1 player.
    /// - Processes outputting to other devices are ignored.
    static func registeredPlayersWithActiveOutput(
        processes: [AudioProcessSnapshot],
        controlledDeviceID: AudioObjectID?
    ) -> Set<String> {
        guard let controlledDeviceID else { return [] }
        var result = Set<String>()
        for proc in processes {
            guard proc.isRunningOutput else { continue }
            guard let bundleID = proc.bundleIdentifier,
                  registeredBundleIdentifiers.contains(bundleID) else { continue }
            guard proc.outputDeviceIDs.contains(controlledDeviceID) else { continue }
            result.insert(bundleID)
        }
        return result
    }

    /// Determines whether a track change event from a player should be accepted for the controlled device.
    ///
    /// Track events from players outputting to other devices (e.g. built-in speakers or AirPods)
    /// must be ignored so they do not hijack the controlled DAC (P2).
    static func shouldAcceptTrackEvent(
        forControlledDeviceID controlledDeviceID: AudioObjectID?,
        playerBundleIdentifier: String,
        processes: [AudioProcessSnapshot]
    ) -> Bool {
        guard let controlledDeviceID else { return false }
        let activePlayers = registeredPlayersWithActiveOutput(
            processes: processes,
            controlledDeviceID: controlledDeviceID
        )
        return activePlayers.contains(playerBundleIdentifier)
    }

    /// Evaluates arbitration action based on confirmed player playback statuses.
    ///
    /// - If any outputting player's state is unknown, preserves current format.
    /// - 0 playing -> keep current.
    /// - 1 playing -> singlePlayer.
    /// - >= 2 playing -> multiPlayerConflict (48 kHz).
    static func evaluate(
        activeOutputPlayers: Set<String>,
        playbackStatuses: [String: PlayerPlaybackStatus],
        supportedSampleRates: [Double],
        previousWasMultiPlayer: Bool
    ) -> MultiPlayerArbitrationAction {
        var playingPlayers = Set<String>()
        for player in activeOutputPlayers {
            let status = playbackStatuses[player] ?? .unknown
            switch status {
            case .playing:
                playingPlayers.insert(player)
            case .paused, .stopped:
                break
            case .unknown:
                // State cannot be read; preserve current format and wait for next confirmation.
                return .keepCurrent(reason: "Playback state for \(player) cannot be determined")
            }
        }

        if playingPlayers.isEmpty {
            return .keepCurrent(reason: "No registered player is currently playing")
        } else if playingPlayers.count == 1, let single = playingPlayers.first {
            return .singlePlayer(
                bundleIdentifier: single,
                isTransitionFromMultiPlayer: previousWasMultiPlayer
            )
        } else {
            let supports48k = supportedSampleRates.contains(48_000)
            return .multiPlayerConflict(targetRate: 48_000, isSupportedByDevice: supports48k)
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

    /// Reconciles the currently selected output device against the live device list
    /// and the user's persisted `savedDeviceUID` (without clearing `savedDeviceUID`
    /// on unplug so replugging automatically rebinds to the new `AudioObjectID`).
    static func reconcile(
        savedDeviceUID: String?,
        currentSelectedID: AudioObjectID?,
        availableDevices: [CandidateDevice]
    ) -> ReconciliationResult {
        guard let savedDeviceUID, !savedDeviceUID.isEmpty else {
            return ReconciliationResult(selectedDeviceID: nil, didChange: currentSelectedID != nil)
        }
        if let matched = availableDevices.first(where: { $0.uid == savedDeviceUID }) {
            return ReconciliationResult(
                selectedDeviceID: matched.id,
                didChange: currentSelectedID != matched.id
            )
        }
        return ReconciliationResult(selectedDeviceID: nil, didChange: currentSelectedID != nil)
    }
}

/// Selectable Sparkle update channels exposed in the About menu.
enum UpdateChannel: String, CaseIterable {
    case stable
    case beta

    var allowedSparkleChannels: Set<String> {
        switch self {
        case .stable:
            return []
        case .beta:
            return [UpdateChannelPolicy.betaChannelIdentifier]
        }
    }
}

/// Determines which Sparkle update channels a build is allowed to receive.
/// A persisted user selection in UserDefaults takes precedence over the build's
/// default channel (stable builds default to `stable`; beta builds default to `beta`).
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
        guard let normalized = rawValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              !normalized.isEmpty else {
            return nil
        }
        return UpdateChannel(rawValue: normalized)
    }

    static func defaultChannel(
        compiledAsBeta: Bool = (compiledDefaultChannel == betaChannelIdentifier),
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> UpdateChannel {
        if compiledAsBeta {
            return .beta
        }
        if parseChannel(infoDictionary?[infoPlistChannelKey] as? String) == .beta {
            return .beta
        }
        return .stable
    }

    static func resolvedChannel(
        persistedRawValue: String? = UserDefaults.standard.string(forKey: userDefaultsKey),
        compiledAsBeta: Bool = (compiledDefaultChannel == betaChannelIdentifier),
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> UpdateChannel {
        if let persisted = parseChannel(persistedRawValue) {
            return persisted
        }
        return defaultChannel(compiledAsBeta: compiledAsBeta, infoDictionary: infoDictionary)
    }

    static func allowedChannels(
        persistedRawValue: String? = UserDefaults.standard.string(forKey: userDefaultsKey),
        compiledAsBeta: Bool = (compiledDefaultChannel == betaChannelIdentifier),
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> Set<String> {
        resolvedChannel(
            persistedRawValue: persistedRawValue,
            compiledAsBeta: compiledAsBeta,
            infoDictionary: infoDictionary
        ).allowedSparkleChannels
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
        if let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink == true {
            RateSyncLog.switching.error("[Script] rejected: symlink \(path, privacy: .public)")
            return false
        }
        let resolved = url.resolvingSymlinksInPath().path
        let standardized = url.standardized.path
        guard resolved == standardized else {
            RateSyncLog.switching.error("[Script] rejected: intermediate symlink \(path, privacy: .public) -> \(resolved, privacy: .public)")
            return false
        }
        guard let attributes = try? fileManager.attributesOfItem(atPath: path),
              let fileType = attributes[.type] as? FileAttributeType,
              fileType == .typeRegular,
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

