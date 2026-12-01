//
//  MediaRemoteController.swift
//  RateSync
//
//  Created by Vincent Neo on 1/5/22.
//

import Cocoa
import Foundation
import OSLog
import MediaRemoteAdapter

class MediaRemoteController {
    typealias DirectTrackVerifier = (
        _ bundleIdentifier: String,
        _ expectedPID: pid_t,
        _ completion: @escaping (TrackInfo?) -> Void
    ) -> Void

    private let controller: MediaController
    private let stateQueue = DispatchQueue(label: "MediaRemoteController.state")
    private weak var outputDevices: OutputDevices?
    private let directTrackVerifier: DirectTrackVerifier?
    private var generation = 0
    private var latestGenerationByBundleID: [String: Int] = [:]
    private var lastDeliveredIdentity: TrackEventIdentity?
    private var lastDeliveredAt: Date?

    init(outputDevices: OutputDevices, directTrackVerifier: DirectTrackVerifier? = nil) {
        self.outputDevices = outputDevices
        self.directTrackVerifier = directTrackVerifier
        let controller = MediaController()
        self.controller = controller
        controller.onTrackInfoReceived = { [weak self] trackInfo in
            self?.handleNotification(trackInfo)
        }
        controller.startListening()
    }

    private func handleNotification(_ trackInfo: TrackInfo?) {
        guard let trackInfo else {
            stateQueue.async { [weak self] in
                guard let self else { return }
                self.latestGenerationByBundleID.removeAll()
                self.lastDeliveredIdentity = nil
                self.lastDeliveredAt = nil
                self.outputDevices?.clearNowPlayingTrack()
                self.outputDevices?.evaluateMultiPlayerActivity()
            }
            return
        }
        guard let pid = trackInfo.payload.PID, pid > 0 else { return }
        guard let bundleID = trackInfo.payload.bundleIdentifier
                ?? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else {
            return
        }
        guard PlayerProfile.registeredBundleIdentifiers.contains(bundleID) else {
            if trackInfo.payload.isPlaying == true {
                outputDevices?.externalPlaybackDidBecomeActive()
            }
            return
        }

        let receivedAt = Date()
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.generation &+= 1
            let generation = self.generation
            self.latestGenerationByBundleID[bundleID] = generation

            // The adapter can attach the notification's PID to metadata read
            // after the active source changed. Use the PID-bracketed global
            // re-read when it matches; otherwise ask the target player directly
            // when a verifier is configured instead of trusting the notification.
            MediaRemoteSampleRateProbe.fetchNowPlayingInfo(includeArtwork: true) { [weak self] snapshot in
                guard let self else { return }
                if let snapshot,
                   snapshot.payload.PID == pid,
                   snapshot.payload.bundleIdentifier == bundleID,
                   let title = snapshot.payload.title, !title.isEmpty {
                    self.stateQueue.async { [weak self] in
                        guard let self, self.latestGenerationByBundleID[bundleID] == generation else { return }
                        self.deliver(snapshot, bundleID: bundleID, receivedAt: receivedAt)
                    }
                    return
                }
                guard let directTrackVerifier = self.directTrackVerifier else { return }
                directTrackVerifier(bundleID, pid) { [weak self] directSnapshot in
                    guard let self, let directSnapshot,
                          directSnapshot.payload.PID == pid,
                          directSnapshot.payload.bundleIdentifier == bundleID,
                          let title = directSnapshot.payload.title, !title.isEmpty else { return }
                    self.stateQueue.async { [weak self] in
                        guard let self, self.latestGenerationByBundleID[bundleID] == generation else { return }
                        self.deliver(directSnapshot, bundleID: bundleID, receivedAt: receivedAt)
                    }
                }
            }
        }
    }

    private func deliver(_ trackInfo: TrackInfo, bundleID: String, receivedAt: Date) {
        let currentIdentity = Self.eventIdentity(trackInfo)
        guard !TrackEventIdentity.shouldSuppressDuplicate(
            previous: lastDeliveredIdentity,
            current: currentIdentity,
            lastDeliveredAt: lastDeliveredAt,
            now: receivedAt
        ) else { return }
        lastDeliveredIdentity = currentIdentity
        lastDeliveredAt = receivedAt
        RateSyncLog.switching.info("[Takeover] accepted \(trackInfo.payload.uniqueIdentifier) from \(bundleID, privacy: .public)")
        outputDevices?.playerTrackInfoDidChange(trackInfo, bundleIdentifier: bundleID, eventDate: receivedAt)
    }

    static func shouldSuppressDuplicate(
        previous: TrackInfo?,
        current: TrackInfo,
        lastDeliveredAt: Date?,
        now: Date
    ) -> Bool {
        TrackEventIdentity.shouldSuppressDuplicate(
            previous: previous.map(Self.eventIdentity),
            current: Self.eventIdentity(current),
            lastDeliveredAt: lastDeliveredAt,
            now: now
        )
    }

    private static func eventIdentity(_ trackInfo: TrackInfo) -> TrackEventIdentity {
        let payload = trackInfo.payload
        return TrackEventIdentity(
            title: payload.title,
            artist: payload.artist,
            album: payload.album,
            artworkDataBase64: payload.artworkDataBase64,
            bundleIdentifier: payload.bundleIdentifier,
            processID: payload.PID.map(Int.init),
            timestampEpochMicros: payload.timestampEpochMicros,
            isPlaying: payload.isPlaying
        )
    }

    deinit {
        controller.stopListening()
    }
}
