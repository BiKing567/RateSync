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
    
    @discardableResult
    func checkPermissions() -> Bool {
        do {
            if try !User.current.isAdmin() {
                let alert = NSAlert()
                alert.messageText = NSLocalizedString("Requires Privileges", comment: "Alert title")
                alert.informativeText = NSLocalizedString("RateSync requires Administrator privileges in order to detect each song's lossless sample rate in the Music app.", comment: "Alert message when admin privileges are required")
                alert.alertStyle = .critical
                alert.runModal()
                NSApp.terminate(self)
                return false
            }
        }
        catch {
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("Requires Privileges", comment: "Alert title")
            alert.informativeText = NSLocalizedString("RateSync could not check if your account has Administrator privileges. If your account lacks Administrator privileges, sample rate detection will not work.", comment: "Alert message when admin check fails")
            alert.alertStyle = .warning
            alert.runModal()
        }
        return true
    }
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.instance = self
        if RateSyncDiagnosticLogging.localFileEnabled {
            _ = LocalDiagnosticLog.shared
        }
        guard checkPermissions() else { return }

        outputDevices = MenuBarController.shared.outputDevices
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
