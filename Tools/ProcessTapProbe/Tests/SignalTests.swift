import Foundation

@main
enum SignalTests {
    static func main() {
        let full = SignalWindow(observedFrames: 12_000, audibleFrames: 12_000, elapsed: 0.25)
        let quiet = SignalWindow(observedFrames: 12_000, audibleFrames: 0, elapsed: 0.25)
        let chime = SignalWindow(observedFrames: 12_000, audibleFrames: 3_000, elapsed: 0.25)
        let dropout = SignalWindow(observedFrames: 4_000, audibleFrames: 4_000, elapsed: 0.25)
        let missing = SignalWindow(observedFrames: 0, audibleFrames: 0, elapsed: 0.25)
        let invalid = SignalWindow(observedFrames: 12_000, audibleFrames: 12_001, elapsed: 0.25)

        let cases: [(String, [SignalWindow], Bool, Int)] = [
            ("continuous music", Array(repeating: full, count: 8), true, 8),
            ("brief chime", Array(repeating: quiet, count: 8) + [chime], false, 9),
            ("pause tail stops", Array(repeating: full, count: 3) + [quiet], false, 4),
            ("silence at end invalidates an earlier audible run", Array(repeating: full, count: 8) + [quiet], false, 9),
            ("callbacks go missing", Array(repeating: full, count: 6) + [missing] + [full, full], false, 8),
            ("sparse non-silent frames", Array(repeating: dropout, count: 10), false, 0),
            ("inconsistent frame counts", Array(repeating: invalid, count: 8), false, 0)
        ]
        for (name, windows, expected, validWindows) in cases {
            var detector = SustainedSignal(sampleRate: 48_000)
            for window in windows { _ = detector.observe(window) }
            precondition(detector.isSustained == expected && detector.validWindows == validWindows, name)
            print("PASS \(name)")
        }
    }
}
