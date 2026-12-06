import Foundation

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let coordinatorPath = CommandLine.arguments.count > 1
    ? URL(fileURLWithPath: CommandLine.arguments[1])
    : root.appendingPathComponent("Quality/PlaybackWriteConfirmationCoordinator.swift")
let fixturePath = root.appendingPathComponent("Tools/PlaybackWriteReplay/fixture.swift")

guard FileManager.default.fileExists(atPath: coordinatorPath.path) else {
    fputs("error: coordinator source not found at \(coordinatorPath.path)\n", stderr)
    exit(1)
}
guard FileManager.default.fileExists(atPath: fixturePath.path) else {
    fputs("error: fixture source not found at \(fixturePath.path)\n", stderr)
    exit(1)
}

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
    let binary = temporary.appendingPathComponent("replay")
    let cache = temporary.appendingPathComponent("modules")
    let compiled = try run("/usr/bin/xcrun", [
        "swiftc",
        "-module-cache-path", cache.path,
        coordinatorPath.path,
        fixturePath.path,
        "-o", binary.path
    ])
    guard compiled == 0 else { return compiled }
    return try run(binary.path, [])
}

exit(try runReplay())
