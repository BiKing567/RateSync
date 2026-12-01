import Foundation

struct SignalWindow {
    let observedFrames: UInt64
    let audibleFrames: UInt64
    let elapsed: TimeInterval
}

enum WindowSignal: String {
    case audible
    case quiet
    case insufficientData = "insufficient-data"
}

struct SustainedSignal {
    static let windowLength: TimeInterval = 0.25
    static let minimumRun: TimeInterval = 2

    let sampleRate: Double
    private(set) var consecutiveAudibleTime: TimeInterval = 0
    private(set) var longestAudibleTime: TimeInterval = 0
    private(set) var validWindows = 0

    var isSustained: Bool { consecutiveAudibleTime >= Self.minimumRun }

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
