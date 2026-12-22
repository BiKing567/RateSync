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
    private static let trackInfoRequestTimeout: TimeInterval = 1.5
    private static let trackInfoRequestMaxReuseAge: TimeInterval = 0.2

    private final class AdapterTrackInfoRequest {
        let startedAt: TimeInterval
        var completions: [(TrackInfo?) -> Void]

        init(startedAt: TimeInterval, completion: @escaping (TrackInfo?) -> Void) {
            self.startedAt = startedAt
            self.completions = [completion]
        }
    }

    private final class TrackInfoOneShot {
        private let lock = NSLock()
        private var callback: ((TrackInfo?) -> Void)?

        init(_ callback: @escaping (TrackInfo?) -> Void) {
            self.callback = callback
        }

        func complete(_ value: TrackInfo?) {
            lock.lock()
            let callback = self.callback
            self.callback = nil
            lock.unlock()
            callback?(value)
        }
    }

    private var activeTrackInfoRequest: AdapterTrackInfoRequest?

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
        let notificationArtwork = trackInfo.payload.artworkDataBase64
        let notificationArtworkMimeType = trackInfo.payload.artworkMimeType
        let notificationTitle = trackInfo.payload.title
        let notificationArtist = trackInfo.payload.artist
        let notificationAlbum = trackInfo.payload.album
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.generation &+= 1
            let generation = self.generation
            self.latestGenerationByBundleID[bundleID] = generation

            // The adapter can attach the notification's PID to metadata read
            // after the active source changed. Use the PID-bracketed global
            // re-read when it matches; otherwise ask the target player directly
            // when a verifier is configured instead of trusting the notification.
            // Skip fetching artwork again when the notification already brought it.
            let deliverVerified: (TrackInfo) -> Void = { [weak self] verifiedSnapshot in
                guard let self else { return }
                let enriched = Self.mergingArtwork(
                    artworkDataBase64: notificationArtwork,
                    artworkMimeType: notificationArtworkMimeType,
                    matchingTitle: notificationTitle,
                    artist: notificationArtist,
                    album: notificationAlbum,
                    into: verifiedSnapshot
                )
                self.stateQueue.async { [weak self] in
                    guard let self, self.latestGenerationByBundleID[bundleID] == generation else { return }
                    self.deliver(enriched, bundleID: bundleID, receivedAt: receivedAt)
                }
            }

            let runDirectFallback: () -> Void = { [weak self] in
                guard let self, self.latestGenerationByBundleID[bundleID] == generation else { return }
                guard let directTrackVerifier = self.directTrackVerifier else { return }
                directTrackVerifier(bundleID, pid) { directSnapshot in
                    guard let directSnapshot,
                          directSnapshot.payload.PID == pid,
                          directSnapshot.payload.bundleIdentifier == bundleID,
                          let title = directSnapshot.payload.title, !title.isEmpty else { return }
                    deliverVerified(directSnapshot)
                }
            }

            MediaRemoteSampleRateProbe.fetchNowPlayingInfo(includeArtwork: notificationArtwork == nil) { [weak self] snapshot in
                guard let self else { return }
                self.stateQueue.async { [weak self] in
                    guard let self, self.latestGenerationByBundleID[bundleID] == generation else { return }
                    if let snapshot, Self.isCompleteTrackInfo(snapshot) {
                        if snapshot.payload.PID == pid,
                           snapshot.payload.bundleIdentifier == bundleID {
                            deliverVerified(snapshot)
                        } else {
                            runDirectFallback()
                        }
                        return
                    }
                    self.requestAdapterTrackInfo { [weak self] adapterSnapshot in
                        guard let self, self.latestGenerationByBundleID[bundleID] == generation else { return }
                        if let adapterSnapshot,
                           adapterSnapshot.payload.PID == pid,
                           adapterSnapshot.payload.bundleIdentifier == bundleID,
                           let title = adapterSnapshot.payload.title, !title.isEmpty {
                            deliverVerified(adapterSnapshot)
                        } else {
                            runDirectFallback()
                        }
                    }
                }
            }
        }
    }

    private func requestAdapterTrackInfo(completion: @escaping (TrackInfo?) -> Void) {
        let now = ProcessInfo.processInfo.systemUptime
        if let active = activeTrackInfoRequest,
           Self.canReuseTrackInfoRequest(startedAt: active.startedAt, now: now) {
            active.completions.append(completion)
            return
        }
        let request = AdapterTrackInfoRequest(startedAt: now, completion: completion)
        activeTrackInfoRequest = request
        let finish = TrackInfoOneShot { [weak self] trackInfo in
            self?.stateQueue.async { [weak self] in
                self?.finishAdapterTrackInfoRequest(request, trackInfo: trackInfo)
            }
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + Self.trackInfoRequestTimeout) {
            finish.complete(nil)
        }
        controller.getTrackInfo { trackInfo in
            finish.complete(trackInfo)
        }
    }

    private func finishAdapterTrackInfoRequest(_ request: AdapterTrackInfoRequest, trackInfo: TrackInfo?) {
        if activeTrackInfoRequest === request {
            activeTrackInfoRequest = nil
        }
        let completions = request.completions
        request.completions.removeAll()
        for completion in completions {
            completion(trackInfo)
        }
    }

    static func canReuseTrackInfoRequest(startedAt: TimeInterval, now: TimeInterval) -> Bool {
        let age = now - startedAt
        return age >= 0 && age <= trackInfoRequestMaxReuseAge
    }

    private static func isCompleteTrackInfo(_ trackInfo: TrackInfo) -> Bool {
        guard let pid = trackInfo.payload.PID, pid > 0,
              normalizedMetadataField(trackInfo.payload.bundleIdentifier) != nil,
              normalizedMetadataField(trackInfo.payload.title) != nil else {
            return false
        }
        return true
    }

    private static func normalizedMetadataField(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func mergingArtwork(
        artworkDataBase64: String?,
        artworkMimeType: String?,
        matchingTitle: String?,
        artist: String?,
        album: String?,
        into trackInfo: TrackInfo
    ) -> TrackInfo {
        let payload = trackInfo.payload
        guard payload.artworkDataBase64 == nil,
              let artworkDataBase64,
              normalizedMetadataField(payload.title) == normalizedMetadataField(matchingTitle),
              normalizedMetadataField(payload.artist) == normalizedMetadataField(artist),
              normalizedMetadataField(payload.album) == normalizedMetadataField(album) else {
            return trackInfo
        }
        return TrackInfo(
            payload: TrackInfo.Payload(
                title: payload.title,
                artist: payload.artist,
                album: payload.album,
                isPlaying: payload.isPlaying,
                durationMicros: payload.durationMicros,
                elapsedTimeMicros: payload.elapsedTimeMicros,
                applicationName: payload.applicationName,
                bundleIdentifier: payload.bundleIdentifier,
                artworkDataBase64: artworkDataBase64,
                artworkMimeType: payload.artworkMimeType ?? artworkMimeType,
                timestampEpochMicros: payload.timestampEpochMicros,
                PID: payload.PID,
                shuffleMode: payload.shuffleMode,
                repeatMode: payload.repeatMode,
                playbackRate: payload.playbackRate,
                artwork: payload.artwork
            )
        )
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
