//
//  AppDelegate.swift
//  Quality
//
//  Created by Vincent Neo on 21/4/22.
//

import Cocoa
import OSLog

class AppDelegate: NSObject, NSApplicationDelegate {
    
    // https://stackoverflow.com/a/66160164
    static private(set) var instance: AppDelegate! = nil
    var outputDevices: OutputDevices!
    
    func resolveSystemAccess() -> SystemAccessStatus {
        let isAdminResult = Result { try User.current.isAdmin() }
        let canOpenLocalLogStore = Console.canAccessLocalStore()
        let status = SystemAccessPolicy.resolve(
            isAdminResult: isAdminResult,
            canOpenLocalLogStore: canOpenLocalLogStore
        )
        if status.isDegraded {
            RateSyncLog.switching.info("[SystemAccess] running in limited mode (osLogAvailable=\(status.isOSLogAvailable, privacy: .public))")
        }
        return status
    }
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.instance = self
        if RateSyncDiagnosticLogging.localFileEnabled {
            _ = LocalDiagnosticLog.shared
        }
        let accessStatus = resolveSystemAccess()

        outputDevices = MenuBarController.shared.outputDevices
        outputDevices?.applySystemAccessStatus(accessStatus)
        MenuBarController.shared.start()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let outputDevices else { return .terminateNow }
        let reply = OneShotCompletion<Void> { _ in
            DispatchQueue.main.async { sender.reply(toApplicationShouldTerminate: true) }
        }
        outputDevices.prepareDACForTermination { reply.complete(()) }
        // A player can be unresponsive during logout. An unacknowledged
        // restore remains journaled and is retried at the next launch.
        DispatchQueue.main.asyncAfter(deadline: .now() + DACSwitchPolicy.terminationDeadline) { reply.complete(()) }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        if RateSyncDiagnosticLogging.localFileEnabled {
            LocalDiagnosticLog.shared.flush()
        }
    }
}
