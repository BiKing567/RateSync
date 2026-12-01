import CoreAudio
import Darwin
import Foundation

private func report(_ line: String) {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}

private func describe(_ source: Set<ProbeProcess>) -> String {
    source.isEmpty ? "未关联此 DAC" : "PID " + source.map(\.pid).sorted().map(String.init).joined(separator: ",")
}

private func printRoute(_ route: ProbeRoute, players: [ProbePlayer: Set<ProbeProcess>]) {
    report("DAC #\(route.deviceID) · \(route.nominalRate / 1_000) kHz · \(route.bitsPerChannel) bit · \(route.streamCount) 个输出流")
    for player in ProbePlayer.allCases {
        report("\(player.rawValue)：\(describe(players[player, default: []]))")
    }
}

private func runProbe(player: ProbePlayer, streamIndex: UInt) throws {
    let watch = try DefaultOutputWatch()
    let route = try ProbeRoute.read(streamIndex: streamIndex)
    let players = try route.playersOnDevice()
    printRoute(route, players: players)
    let targets = players[player, default: []]
    guard !targets.isEmpty else {
        report("result=unknown（目标播放器未关联当前 DAC，未打开音频检测）")
        return
    }

    func routeStillMatches() -> Bool {
        guard !watch.didChange, (try? ProbeRoute.read(streamIndex: streamIndex)) == route,
              let currentPlayers = try? route.playersOnDevice() else { return false }
        return currentPlayers == players && !watch.didChange
    }

    guard routeStillMatches() else {
        report("result=invalidated（启动前 DAC 或播放器路由已变更）")
        return
    }

    report("只检测 \(player.rawValue) 在输出流 \(streamIndex) 上的音频，约 5 秒。不保存音频，不切换设备格式。")
    let start = ProcessInfo.processInfo.systemUptime
    let tap = try ProcessTapSession(
        processObjectIDs: targets.map(\.objectID).sorted(),
        deviceUID: route.deviceUID,
        streamIndex: streamIndex
    )
    defer { tap.stop() }

    var signal = SustainedSignal(sampleRate: tap.sampleRate)
    _ = tap.takeReading()
    var previous = ProcessInfo.processInfo.systemUptime
    let end = previous + 5
    while previous < end {
        Thread.sleep(forTimeInterval: SustainedSignal.windowLength)
        let now = ProcessInfo.processInfo.systemUptime
        let reading = tap.takeReading()
        guard routeStillMatches() else {
            report("result=invalidated（DAC 格式、设备或播放器路由已变更；整次检测作废）")
            return
        }
        let window = signal.observe(SignalWindow(
            observedFrames: reading.observedFrames, audibleFrames: reading.audibleFrames, elapsed: now - previous
        ))
        report("\(String(format: "%.2f", now - start))s \(window.rawValue)")
        previous = now
    }

    tap.stop()
    guard routeStillMatches() else {
        report("result=invalidated（DAC 格式、设备或播放器路由已变更；整次检测作废）")
        return
    }
    let result = signal.isSustained ? "sustained-output" : "unknown"
    report("result=\(result) longest=\(String(format: "%.2f", signal.longestAudibleTime))s valid-windows=\(signal.validWindows)")
}

private func run(_ arguments: [String]) throws {
    if arguments == ["list"] {
        let route = try ProbeRoute.read(streamIndex: 0)
        printRoute(route, players: try route.playersOnDevice())
        return
    }
    guard let mode = arguments.first, let player = ProbePlayer(rawValue: mode), arguments.count <= 2 else {
        throw ProbeError.usage
    }
    if arguments.count == 2 {
        guard let streamIndex = UInt(arguments[1]) else { throw ProbeError.usage }
        try runProbe(player: player, streamIndex: streamIndex)
    } else {
        let route = try ProbeRoute.read(streamIndex: 0)
        guard route.streamCount == 1 else {
            report("result=unknown（此 DAC 有 \(route.streamCount) 个输出流，请指定正确的流编号）")
            return
        }
        try runProbe(player: player, streamIndex: 0)
    }
}

do {
    try run(Array(CommandLine.arguments.dropFirst()))
} catch {
    FileHandle.standardError.write(Data(("result=unknown · " + error.localizedDescription + "\n").utf8))
    exit(EXIT_FAILURE)
}
