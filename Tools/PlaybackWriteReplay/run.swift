import Foundation

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let source = CommandLine.arguments.count > 1 ? URL(fileURLWithPath: CommandLine.arguments[1]) : root.appendingPathComponent("Quality/OutputDevices+AudioLogs.swift")
let text = try String(contentsOf: source, encoding: .utf8)
guard let start = text.range(of: "func confirmPlaybackBeforeFormatWrite(")?.lowerBound, let body = text[start...].firstIndex(of: "{") else { fatalError("production method missing") }
var depth = 0
var end: String.Index?
for index in text[body...].indices {
    if text[index] == "{" { depth += 1 }
    if text[index] == "}" { depth -= 1 }
    if depth == 0 { end = text.index(after: index); break }
}
guard let end else { fatalError("production method incomplete") }
let method = String(text[start..<end])
    .replacingOccurrences(of: "ProcessInfo.processInfo.systemUptime", with: "self.clock.time")
    .replacingOccurrences(of: "deadline: .now() + timeout", with: "deadline: self.clock.time + timeout")
    .replacingOccurrences(of: "DispatchGroup()", with: "SimGroup(clock: self.clock)")
let template = try String(contentsOf: root.appendingPathComponent("Tools/PlaybackWriteReplay/fixture.swift"), encoding: .utf8)
guard template.components(separatedBy: "// PRODUCTION_METHOD").count == 2 else { fatalError("fixture marker missing") }
func run(_ executable: String, _ arguments: [String]) throws -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    try process.run()
    process.waitUntilExit()
    return process.terminationStatus
}
func runReplay() throws -> Int32 {
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temporary) }
    let input = temporary.appendingPathComponent("main.swift")
    let binary = temporary.appendingPathComponent("replay")
    let cache = temporary.appendingPathComponent("modules")
    try template.replacingOccurrences(of: "// PRODUCTION_METHOD", with: method)
        .write(to: input, atomically: true, encoding: .utf8)
    let compiled = try run("/usr/bin/xcrun", ["swiftc", "-module-cache-path", cache.path, input.path, "-o", binary.path])
    guard compiled == 0 else { return compiled }
    return try run(binary.path, [])
}
exit(try runReplay())
