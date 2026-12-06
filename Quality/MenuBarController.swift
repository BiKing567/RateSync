//
//  MenuBarController.swift
//  RateSync
//
//  Created by Vincent Neo on 18/6/25.
//

import Observation
import Sparkle
import SwiftUI

@Observable
class MenuBarController {
    static let shared = MenuBarController()
    
    @ObservationIgnored
    var outputDevices: OutputDevices!
    
    @ObservationIgnored
    private var mrController: MediaRemoteController!

    @ObservationIgnored
    private var hasStarted = false

    @ObservationIgnored
    private lazy var updaterDelegate = SparkleUpdaterDelegate()

    // Lazy so the updater is only started once the app is fully up
    // (SPUStandardUpdaterController starts SPUUpdater on init).
    @ObservationIgnored
    lazy var updaterController = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: updaterDelegate,
        userDriverDelegate: nil
    )
    
    init() {
        self.outputDevices = OutputDevices(startImmediately: false)
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true

        let outputDevices = self.outputDevices!
        outputDevices.start()
        self.mrController = MediaRemoteController(
            outputDevices: outputDevices,
            directTrackVerifier: { [weak outputDevices] bundleIdentifier, expectedPID, completion in
                guard let outputDevices else {
                    completion(nil)
                    return
                }
                outputDevices.playerPlaybackResolver.fetchDirectTrackSnapshot(
                    for: bundleIdentifier,
                    expectedPID: expectedPID,
                    completion: completion
                )
            }
        )
        
        // Startup catch-up: when a track was already loaded/paused before
        // launch, no trackDidChange event will fire for it. Fetch the current
        // Now Playing track once (after letting the adapters spin up) and run
        // it through the normal track-change path, so switching starts
        // without waiting for the next track change.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            outputDevices.refreshWidgetTimelineOnLaunch()
            outputDevices.reevaluateNowPlaying()
        }
    }
}

private final class SparkleUpdaterDelegate: NSObject, SPUUpdaterDelegate {
    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        UpdateChannelPolicy.allowedChannels()
    }
}
