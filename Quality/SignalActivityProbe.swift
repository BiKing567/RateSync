//
//  SignalActivityProbe.swift
//  RateSync
//

import CoreAudio
import Foundation

enum SignalProbeVerdict: Equatable {
    case sustainedAudible
    case silent
    case unknown
}

protocol SignalActivityProbing: AnyObject {
    func cachedVerdict(
        for bundleIdentifier: String,
        deviceID: AudioObjectID,
        activeProcessIDs: Set<pid_t>,
        now: Date
    ) -> SignalProbeVerdict?

    func probeIfNeeded(
        for bundleIdentifier: String,
        deviceID: AudioObjectID,
        deviceUID: String,
        activeProcessIDs: Set<pid_t>,
        completion: @escaping (SignalProbeVerdict) -> Void
    )

    func invalidate(deviceID: AudioObjectID?)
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
