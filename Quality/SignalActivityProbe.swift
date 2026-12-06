//
//  SignalActivityProbe.swift
//  RateSync
//

import CoreAudio
import Foundation

enum SignalProbeMode: Equatable {
    case sustained
    case quickConfirmation
}

enum SignalProbeVerdict: Equatable {
    case sustainedAudible
    case silent
    case unknown
}

struct SignalProbeReading: Equatable {
    let verdict: SignalProbeVerdict
    let observedUptime: TimeInterval
}

protocol SignalActivityProbing: AnyObject {
    func cachedReading(
        for bundleIdentifier: String,
        deviceID: AudioObjectID,
        activeProcessIDs: Set<pid_t>,
        nowUptime: TimeInterval
    ) -> SignalProbeReading?

    func probeIfNeeded(
        for bundleIdentifier: String,
        deviceID: AudioObjectID,
        deviceUID: String,
        activeProcessIDs: Set<pid_t>,
        mode: SignalProbeMode,
        completion: @escaping (SignalProbeVerdict) -> Void
    )

    func invalidate(deviceID: AudioObjectID?)
    func invalidate(bundleIdentifier: String, deviceID: AudioObjectID?)
}

extension SignalActivityProbing {
    func cachedVerdict(
        for bundleIdentifier: String,
        deviceID: AudioObjectID,
        activeProcessIDs: Set<pid_t>,
        nowUptime: TimeInterval
    ) -> SignalProbeVerdict? {
        cachedReading(for: bundleIdentifier, deviceID: deviceID, activeProcessIDs: activeProcessIDs, nowUptime: nowUptime)?.verdict
    }

    func probeIfNeeded(
        for bundleIdentifier: String,
        deviceID: AudioObjectID,
        deviceUID: String,
        activeProcessIDs: Set<pid_t>,
        completion: @escaping (SignalProbeVerdict) -> Void
    ) {
        probeIfNeeded(
            for: bundleIdentifier,
            deviceID: deviceID,
            deviceUID: deviceUID,
            activeProcessIDs: activeProcessIDs,
            mode: .sustained,
            completion: completion
        )
    }
}

struct SignalProbeKey: Hashable {
    let bundleIdentifier: String
    let deviceID: AudioObjectID
    let activeProcessIDs: Set<pid_t>
}

struct SignalProbeInvalidationToken: Equatable {
    let globalGeneration: UInt64
    let deviceGeneration: UInt64
    let bundleGeneration: UInt64
    let bundleDeviceGeneration: UInt64
}

/// Manages cached signal probe verdicts, exponential `.silent` backoff,
/// tap-failure cooldowns, and hierarchical invalidation generations.
struct SignalProbeCacheStore {
    static let normalVerdictTTL: TimeInterval = 4.0
    static let baseSilentVerdictTTL: TimeInterval = 15.0
    static let maxSilentVerdictTTL: TimeInterval = 30.0
    static let emptyMatchCooldown: TimeInterval = 30.0
    static let baseTapFailureCooldown: TimeInterval = 30.0
    static let maxTapFailureCooldown: TimeInterval = 300.0

    private struct BundleDeviceKey: Hashable {
        let bundleIdentifier: String
        let deviceID: AudioObjectID
    }

    private struct CachedEntry {
        let reading: SignalProbeReading
        let expiresAtUptime: TimeInterval
        let isCooldown: Bool
    }

    private var cache: [SignalProbeKey: CachedEntry] = [:]
    private var consecutiveSilentCounts: [SignalProbeKey: Int] = [:]
    private var tapFailureCooldownUntilUptime: TimeInterval?
    private var tapFailureObservedUptime: TimeInterval?
    private var consecutiveTapFailures = 0
    private var globalInvalidationGeneration: UInt64 = 0
    private var deviceInvalidationGeneration: [AudioObjectID: UInt64] = [:]
    private var bundleInvalidationGeneration: [String: UInt64] = [:]
    private var bundleDeviceInvalidationGeneration: [BundleDeviceKey: UInt64] = [:]

    func captureToken(for key: SignalProbeKey) -> SignalProbeInvalidationToken {
        SignalProbeInvalidationToken(
            globalGeneration: globalInvalidationGeneration,
            deviceGeneration: deviceInvalidationGeneration[key.deviceID] ?? 0,
            bundleGeneration: bundleInvalidationGeneration[key.bundleIdentifier] ?? 0,
            bundleDeviceGeneration: bundleDeviceInvalidationGeneration[
                BundleDeviceKey(bundleIdentifier: key.bundleIdentifier, deviceID: key.deviceID)
            ] ?? 0
        )
    }

    func isTokenCurrent(_ token: SignalProbeInvalidationToken, for key: SignalProbeKey) -> Bool {
        globalInvalidationGeneration == token.globalGeneration
            && (deviceInvalidationGeneration[key.deviceID] ?? 0) == token.deviceGeneration
            && (bundleInvalidationGeneration[key.bundleIdentifier] ?? 0) == token.bundleGeneration
            && (bundleDeviceInvalidationGeneration[
                BundleDeviceKey(bundleIdentifier: key.bundleIdentifier, deviceID: key.deviceID)
            ] ?? 0) == token.bundleDeviceGeneration
    }

    mutating func cachedReading(
        for key: SignalProbeKey,
        nowUptime: TimeInterval,
        mode: SignalProbeMode = .sustained
    ) -> SignalProbeReading? {
        if let cooldownUntil = tapFailureCooldownUntilUptime {
            if nowUptime < cooldownUntil {
                return SignalProbeReading(verdict: .unknown, observedUptime: tapFailureObservedUptime ?? nowUptime)
            }
            tapFailureCooldownUntilUptime = nil
            tapFailureObservedUptime = nil
        }
        guard let entry = cache[key] else { return nil }
        guard nowUptime < entry.expiresAtUptime else {
            cache.removeValue(forKey: key)
            return nil
        }
        if mode == .quickConfirmation && !entry.isCooldown {
            return nil
        }
        return entry.reading
    }

    @discardableResult
    mutating func recordVerdict(
        _ verdict: SignalProbeVerdict,
        for key: SignalProbeKey,
        token: SignalProbeInvalidationToken,
        ttlOverride: TimeInterval? = nil,
        isCooldown: Bool = false,
        nowUptime: TimeInterval
    ) -> TimeInterval? {
        guard isTokenCurrent(token, for: key) else { return nil }
        let ttl: TimeInterval
        if let ttlOverride {
            if verdict != .silent { consecutiveSilentCounts.removeValue(forKey: key) }
            ttl = ttlOverride
        } else if verdict == .silent {
            let streak = (consecutiveSilentCounts[key] ?? 0) + 1
            consecutiveSilentCounts[key] = streak
            ttl = min(Self.maxSilentVerdictTTL, Self.baseSilentVerdictTTL * pow(2.0, Double(streak - 1)))
        } else {
            consecutiveSilentCounts.removeValue(forKey: key)
            ttl = Self.normalVerdictTTL
        }
        cache[key] = CachedEntry(
            reading: SignalProbeReading(verdict: verdict, observedUptime: nowUptime),
            expiresAtUptime: nowUptime + ttl,
            isCooldown: isCooldown || (ttlOverride == Self.emptyMatchCooldown)
        )
        return ttl
    }

    mutating func recordTapFailure(nowUptime: TimeInterval) {
        consecutiveTapFailures += 1
        let cooldown = min(
            Self.maxTapFailureCooldown,
            Self.baseTapFailureCooldown * pow(2.0, Double(max(0, consecutiveTapFailures - 1)))
        )
        tapFailureObservedUptime = nowUptime
        tapFailureCooldownUntilUptime = nowUptime + cooldown
    }

    mutating func clearTapFailure() {
        consecutiveTapFailures = 0
        tapFailureCooldownUntilUptime = nil
        tapFailureObservedUptime = nil
    }

    mutating func invalidate(deviceID: AudioObjectID?) {
        if let deviceID {
            cache = cache.filter { $0.key.deviceID != deviceID }
            consecutiveSilentCounts = consecutiveSilentCounts.filter { $0.key.deviceID != deviceID }
            deviceInvalidationGeneration[deviceID, default: 0] &+= 1
        } else {
            cache.removeAll()
            consecutiveSilentCounts.removeAll()
            clearTapFailure()
            globalInvalidationGeneration &+= 1
            deviceInvalidationGeneration.removeAll()
            bundleInvalidationGeneration.removeAll()
            bundleDeviceInvalidationGeneration.removeAll()
        }
    }

    mutating func invalidate(bundleIdentifier: String, deviceID: AudioObjectID?) {
        if let deviceID {
            cache = cache.filter { !($0.key.bundleIdentifier == bundleIdentifier && $0.key.deviceID == deviceID) }
            consecutiveSilentCounts = consecutiveSilentCounts.filter {
                !($0.key.bundleIdentifier == bundleIdentifier && $0.key.deviceID == deviceID)
            }
            let pair = BundleDeviceKey(bundleIdentifier: bundleIdentifier, deviceID: deviceID)
            bundleDeviceInvalidationGeneration[pair, default: 0] &+= 1
        } else {
            cache = cache.filter { $0.key.bundleIdentifier != bundleIdentifier }
            consecutiveSilentCounts = consecutiveSilentCounts.filter { $0.key.bundleIdentifier != bundleIdentifier }
            bundleInvalidationGeneration[bundleIdentifier, default: 0] &+= 1
        }
    }
}

/// Coalesced FIFO queue for pending signal-probe requests that must wait
/// behind running process taps instead of cancelling them.
struct SignalProbePendingQueue {
    struct Entry {
        let key: SignalProbeKey
        let deviceUID: String
        let token: SignalProbeInvalidationToken
        let mode: SignalProbeMode
        var completions: [(SignalProbeVerdict) -> Void]
    }

    private(set) var entries: [Entry] = []

    var isEmpty: Bool { entries.isEmpty }

    mutating func enqueueOrCoalesce(
        key: SignalProbeKey,
        deviceUID: String,
        token: SignalProbeInvalidationToken,
        mode: SignalProbeMode = .sustained,
        completion: @escaping (SignalProbeVerdict) -> Void
    ) {
        if let index = entries.firstIndex(where: { $0.key == key && $0.token == token && $0.mode == mode }) {
            entries[index].completions.append(completion)
            return
        }
        entries.append(Entry(key: key, deviceUID: deviceUID, token: token, mode: mode, completions: [completion]))
    }

    mutating func popFirst() -> Entry? {
        guard !entries.isEmpty else { return nil }
        return entries.removeFirst()
    }

    mutating func removeMatching(deviceID: AudioObjectID?) -> [(SignalProbeVerdict) -> Void] {
        drain { entry in deviceID == nil || entry.key.deviceID == deviceID }
    }

    mutating func removeMatching(bundleIdentifier: String, deviceID: AudioObjectID?) -> [(SignalProbeVerdict) -> Void] {
        drain { entry in
            entry.key.bundleIdentifier == bundleIdentifier && (deviceID == nil || entry.key.deviceID == deviceID)
        }
    }

    mutating func drainAll() -> [(SignalProbeVerdict) -> Void] {
        drain { _ in true }
    }

    mutating func removeAll() {
        entries.removeAll()
    }

    private mutating func drain(where predicate: (Entry) -> Bool) -> [(SignalProbeVerdict) -> Void] {
        var cancelled: [(SignalProbeVerdict) -> Void] = []
        entries.removeAll { entry in
            guard predicate(entry) else { return false }
            cancelled.append(contentsOf: entry.completions)
            return true
        }
        return cancelled
    }
}

enum SignalProbeReadingPolicy {
    /// Returns `reading.observedUptime` only when a cached `.sustainedAudible` verdict
    /// for an `.audioQueueLogs` player is still within `maxLiveAnswerAge`.
    static func confirmedPlayingTimestamp(
        for bundleIdentifier: String,
        reading: SignalProbeReading?,
        nowUptime: TimeInterval,
        maxLiveAnswerAge: TimeInterval = PlaybackWriteAuthorityPolicy.maxLiveAnswerAge
    ) -> TimeInterval? {
        guard PlayerProfile.profile(for: bundleIdentifier)?.formatDetection == .audioQueueLogs,
              let reading,
              SignalProbeArbitrationPolicy.effectiveStatus(baseStatus: .unknown, signalVerdict: reading.verdict) == .playing,
              nowUptime >= reading.observedUptime,
              nowUptime - reading.observedUptime <= maxLiveAnswerAge else {
            return nil
        }
        return reading.observedUptime
    }
}

struct SignalWindow: Equatable {
    let observedFrames: UInt64
    let audibleFrames: UInt64
    let elapsed: TimeInterval
}

enum WindowSignal: String, Equatable {
    case audible
    case quiet
    case insufficientData = "insufficient-data"
}

struct SustainedSignal: Equatable {
    static let windowLength: TimeInterval = 0.25
    static let minimumRun: TimeInterval = 2.0

    let sampleRate: Double
    let minimumRun: TimeInterval
    private(set) var consecutiveAudibleTime: TimeInterval = 0
    private(set) var longestAudibleTime: TimeInterval = 0
    private(set) var validWindows = 0

    init(sampleRate: Double, minimumRun: TimeInterval = SustainedSignal.minimumRun) {
        self.sampleRate = sampleRate
        self.minimumRun = minimumRun
    }

    var isSustained: Bool {
        minimumRun > 0 && consecutiveAudibleTime >= minimumRun
    }

    mutating func observe(_ window: SignalWindow) -> WindowSignal {
        let expectedFrames = window.elapsed * sampleRate
        let observed = Double(window.observedFrames)
        let signal: WindowSignal
        if !(0.15...0.5).contains(window.elapsed)
            || !expectedFrames.isFinite || expectedFrames <= 0
            || observed < 0.75 * expectedFrames || observed > 1.25 * expectedFrames
            || window.audibleFrames > window.observedFrames {
            signal = .insufficientData
        } else {
            validWindows += 1
            signal = Double(window.audibleFrames) >= 0.7 * observed ? .audible : .quiet
        }

        switch signal {
        case .audible:
            // Missing frames cannot count as time spent playing.
            consecutiveAudibleTime += min(window.elapsed, observed / sampleRate)
            longestAudibleTime = max(longestAudibleTime, consecutiveAudibleTime)
        case .quiet, .insufficientData:
            consecutiveAudibleTime = 0
        }
        return signal
    }
}
