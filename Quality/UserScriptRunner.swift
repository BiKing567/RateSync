//
//  UserScriptRunner.swift
//  RateSync
//

import Foundation
import OSLog

enum UserScriptRunner {
    static func run(sampleRate: Float64, bitDepth: Int?) {
        let livePath = UserDefaults.standard.string(forKey: "KeyShellScriptPath")
        guard let scriptPath = livePath else { return }
        guard UserScriptValidator.isValid(at: scriptPath) else {
            RateSyncLog.switching.error("[Script] validation failed, not executing \(scriptPath, privacy: .public)")
            UserDefaults.standard.removeObject(forKey: "KeyShellScriptPath")
            DispatchQueue.main.async {
                Defaults.shared.shellScriptPath = nil
            }
            return
        }

        var arguments = [String(Int(sampleRate))]
        if let bitDepth {
            arguments.append(String(bitDepth))
        }

        Task.detached {
            do {
                let task = try NSUserUnixTask(url: URL(fileURLWithPath: scriptPath))
                try await task.execute(withArguments: arguments)
            } catch {
                RateSyncLog.switching.info("TASK ERR \(error)")
            }
        }
    }
}
