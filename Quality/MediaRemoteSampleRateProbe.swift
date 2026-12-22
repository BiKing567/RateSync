//
//  MediaRemoteSampleRateProbe.swift
//  RateSync
//
//  Created by BiKing567 on 16/8/26.
//

import Foundation
import AppKit
import OSLog
import MediaRemoteAdapter

enum MediaRemoteSampleRateProbe {
    private typealias MRGetNowPlayingInfoCompletion = @convention(block) (CFDictionary?) -> Void
    private typealias MRGetNowPlayingApplicationPIDCompletion = @convention(block) (Int32) -> Void
    private typealias MRGetNowPlayingApplicationIsPlayingCompletion = @convention(block) (UInt8) -> Void
    private typealias MRGetNowPlayingInfo = @convention(c) (DispatchQueue, @escaping MRGetNowPlayingInfoCompletion) -> Void
    private typealias MRGetNowPlayingApplicationPID = @convention(c) (DispatchQueue, @escaping MRGetNowPlayingApplicationPIDCompletion) -> Void
    private typealias MRGetNowPlayingApplicationIsPlaying = @convention(c) (DispatchQueue, @escaping MRGetNowPlayingApplicationIsPlayingCompletion) -> Void

    private static let mrHandle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY)

    private static func loadSymbol<T>(_ name: String, as type: T.Type = T.self) -> T? {
        guard let handle = mrHandle, let sym = dlsym(handle, name) else { return nil }
        return unsafeBitCast(sym, to: type)
    }

    private static let getNowPlayingInfo: MRGetNowPlayingInfo? = {
        guard let fn = loadSymbol("MRMediaRemoteGetNowPlayingInfo", as: MRGetNowPlayingInfo.self) else {
            RateSyncLog.switching.info("[MRProbe] MediaRemote symbols unavailable")
            return nil
        }
        return fn
    }()
    private static let getNowPlayingApplicationPID = loadSymbol("MRMediaRemoteGetNowPlayingApplicationPID", as: MRGetNowPlayingApplicationPID.self)
    private static let getNowPlayingApplicationIsPlaying = loadSymbol("MRMediaRemoteGetNowPlayingApplicationIsPlaying", as: MRGetNowPlayingApplicationIsPlaying.self)

    private static let kSampleRate = "kMRMediaRemoteNowPlayingInfoSampleRate"
    private static let kBitDepth = "kMRMediaRemoteNowPlayingInfoBitDepth"
    private static let kTitle = "kMRMediaRemoteNowPlayingInfoTitle"
    private static let kArtist = "kMRMediaRemoteNowPlayingInfoArtist"
    private static let kAlbum = "kMRMediaRemoteNowPlayingInfoAlbum"
    private static let kDuration = "kMRMediaRemoteNowPlayingInfoDuration"
    private static let kUniqueIdentifier = "kMRMediaRemoteNowPlayingInfoUniqueIdentifier"
    private static let kContentItemIdentifier = "kMRMediaRemoteNowPlayingInfoContentItemIdentifier"
    private static let kArtworkData = "kMRMediaRemoteNowPlayingInfoArtworkData"
    private static let kArtworkMimeType = "kMRMediaRemoteNowPlayingInfoArtworkMIMEType"
    private static let kPlaybackRate = "kMRMediaRemoteNowPlayingInfoPlaybackRate"
    private static let kTimestamp = "kMRMediaRemoteNowPlayingInfoTimestamp"
    private static let kPlayingState = "RateSyncPlaybackState"

    private static let pidBundleCacheLock = NSLock()
    private static var pidBundleCache: [pid_t: (bundleID: String, expiresAt: TimeInterval)] = [:]

    private static let adapterController = MediaController()
    private static let adapterFetchLock = NSLock()
    private static let adapterCoalescingMaxAge: TimeInterval = 0.2
    private static var adapterFetchSession: AdapterFetchSession?

    private final class AdapterFetchSession {
        let startedAt: TimeInterval
        var waiters: [(includeArtwork: Bool, completion: (NowPlayingSnapshot?) -> Void)]

        init(
            startedAt: TimeInterval,
            includeArtwork: Bool,
            completion: @escaping (NowPlayingSnapshot?) -> Void
        ) {
            self.startedAt = startedAt
            self.waiters = [(includeArtwork, completion)]
        }
    }

    struct NowPlayingSnapshot {
        let trackInfo: TrackInfo
        let trackIdentifier: String?
    }

    static func fetchActivePlayerPID(completion: @escaping (pid_t?) -> Void) {
        guard let getNowPlayingApplicationPID else { completion(nil); return }
        let completeOnce = OneShotCompletion<pid_t?>(completion)
        let queue = DispatchQueue.global(qos: .userInitiated)
        queue.asyncAfter(deadline: .now() + 0.5) { completeOnce.complete(nil) }
        getNowPlayingApplicationPID(queue) { pid in
            completeOnce.complete(pid > 0 ? pid : nil)
        }
    }

    private static func bundleIdentifier(forPID pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        if let cached = pidBundleCacheLock.withLock({
            if let entry = pidBundleCache[pid], entry.expiresAt > now, kill(pid, 0) == 0 || errno == EPERM {
                return entry.bundleID
            }
            return nil
        }) {
            return cached
        }

        guard let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else {
            pidBundleCacheLock.withLock { _ = pidBundleCache.removeValue(forKey: pid) }
            return nil
        }

        pidBundleCacheLock.withLock {
            if pidBundleCache.count >= 64 {
                pidBundleCache = pidBundleCache.filter { $0.value.expiresAt > now }
            }
            pidBundleCache[pid] = (bundleID, now + 30)
        }
        return bundleID
    }

    static func fetchAudioFormat(
        expectedPID: pid_t?,
        expectedBundleIdentifier: String? = nil,
        completion: @escaping (Double?, Int?) -> Void
    ) {
        guard let getNowPlayingInfo else { completion(nil, nil); return }
        let completeOnce = OneShotCompletion<(Double?, Int?)> { completion($0.0, $0.1) }
        let queue = DispatchQueue.global(qos: .userInitiated)
        queue.asyncAfter(deadline: .now() + 1.0) { completeOnce.complete((nil, nil)) }

        guard let getNowPlayingApplicationPID else {
            getNowPlayingInfo(queue) { dict in
                guard expectedPID == nil, expectedBundleIdentifier == nil,
                      RateSwitchingPolicy.shouldAcceptUnverifiedMediaRemoteFormat(expectedPID: nil),
                      let dict = dict as? [String: Any] else {
                    RateSyncLog.switching.info("[MRProbe] active player PID API unavailable, ignoring unverified format")
                    completeOnce.complete((nil, nil))
                    return
                }
                completeOnce.complete((
                    TrackFormatResolutionPolicy.validSampleRate((dict[kSampleRate] as? NSNumber)?.doubleValue),
                    TrackFormatResolutionPolicy.validBitDepth((dict[kBitDepth] as? NSNumber)?.intValue)
                ))
            }
            return
        }

        MediaRemoteFormatSnapshotPolicy.readStableSnapshot(
            readPID: { getNowPlayingApplicationPID(queue, $0) },
            readInfo: { callback in getNowPlayingInfo(queue) { callback($0 as? [String: Any]) } }
        ) { snapshot in
            guard let snapshot,
                  MediaRemoteFormatSnapshotPolicy.accepts(
                    expectedPID: expectedPID, expectedBundleIdentifier: expectedBundleIdentifier,
                    activePIDBefore: snapshot.pid, activePIDAfter: snapshot.pid,
                    activeBundleIdentifier: bundleIdentifier(forPID: snapshot.pid)
                  ) else {
                completeOnce.complete((nil, nil))
                return
            }
            completeOnce.complete((
                TrackFormatResolutionPolicy.validSampleRate((snapshot.info[kSampleRate] as? NSNumber)?.doubleValue),
                TrackFormatResolutionPolicy.validBitDepth((snapshot.info[kBitDepth] as? NSNumber)?.intValue)
            ))
        }
    }

    static func fetchNowPlayingInfo(includeArtwork: Bool = true, completion: @escaping (TrackInfo?) -> Void) {
        fetchNowPlayingSnapshot(includeArtwork: includeArtwork) { completion($0?.trackInfo) }
    }

    static func fetchLiveNowPlayingInfo(includeArtwork: Bool = true, completion: @escaping (TrackInfo?) -> Void) {
        fetchLiveNowPlayingSnapshot(includeArtwork: includeArtwork) { completion($0?.trackInfo) }
    }

    /// Uses the cheap in-process MediaRemote probe first, then falls back to the
    /// MediaRemoteAdapter subprocess on macOS versions where the in-process probe
    /// returns nil, malformed metadata, or times out.
    static func fetchLiveNowPlayingSnapshot(includeArtwork: Bool = true, completion: @escaping (NowPlayingSnapshot?) -> Void) {
        let probe = OneShotCompletion<NowPlayingSnapshot?> { snapshot in
            if let validSnapshot = validatedLiveSnapshot(snapshot) {
                completion(validSnapshot)
            } else {
                fetchAdapterNowPlayingSnapshot(includeArtwork: includeArtwork, completion: completion)
            }
        }
        let queue = DispatchQueue.global(qos: .userInitiated)
        queue.asyncAfter(deadline: .now() + 0.3) { probe.complete(nil) }
        fetchNowPlayingSnapshot(includeArtwork: includeArtwork) { snapshot in
            probe.complete(snapshot)
        }
    }

    static func validatedLiveSnapshot(_ snapshot: NowPlayingSnapshot?) -> NowPlayingSnapshot? {
        guard let snapshot else { return nil }
        let payload = snapshot.trackInfo.payload
        guard (payload.PID ?? 0) > 0,
              let bundleIdentifier = payload.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bundleIdentifier.isEmpty,
              let title = payload.title?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else { return nil }
        return snapshot
    }

    static func canCoalesceAdapterFetch(startedAt: TimeInterval, now: TimeInterval) -> Bool {
        let age = now - startedAt
        return age >= 0 && age <= adapterCoalescingMaxAge
    }

    private static func fetchAdapterNowPlayingSnapshot(includeArtwork: Bool, completion: @escaping (NowPlayingSnapshot?) -> Void) {
        let now = ProcessInfo.processInfo.systemUptime
        adapterFetchLock.lock()
        if let session = adapterFetchSession,
           canCoalesceAdapterFetch(startedAt: session.startedAt, now: now) {
            session.waiters.append((includeArtwork, completion))
            adapterFetchLock.unlock()
            return
        }
        let session = AdapterFetchSession(
            startedAt: now, includeArtwork: includeArtwork, completion: completion
        )
        adapterFetchSession = session
        adapterFetchLock.unlock()

        let finish = OneShotCompletion<TrackInfo?> { trackInfo in
            adapterFetchLock.lock()
            let waiters = session.waiters
            session.waiters.removeAll()
            if adapterFetchSession === session {
                adapterFetchSession = nil
            }
            adapterFetchLock.unlock()
            for waiter in waiters {
                let snapshot = trackInfo.map {
                    NowPlayingSnapshot(
                        trackInfo: sanitizedArtwork($0, includeArtwork: waiter.includeArtwork),
                        trackIdentifier: nil
                    )
                }
                waiter.completion(snapshot)
            }
        }
        let queue = DispatchQueue.global(qos: .userInitiated)
        queue.asyncAfter(deadline: .now() + 1.5) { finish.complete(nil) }
        adapterController.getTrackInfo { trackInfo in
            finish.complete(trackInfo)
        }
    }

    private static func sanitizedArtwork(_ trackInfo: TrackInfo, includeArtwork: Bool) -> TrackInfo {
        guard !includeArtwork else { return trackInfo }
        let payload = trackInfo.payload
        return TrackInfo(payload: TrackInfo.Payload(
            title: payload.title,
            artist: payload.artist,
            album: payload.album,
            isPlaying: payload.isPlaying,
            durationMicros: payload.durationMicros,
            elapsedTimeMicros: payload.elapsedTimeMicros,
            applicationName: payload.applicationName,
            bundleIdentifier: payload.bundleIdentifier,
            artworkDataBase64: nil,
            artworkMimeType: payload.artworkMimeType,
            timestampEpochMicros: payload.timestampEpochMicros,
            PID: payload.PID,
            shuffleMode: payload.shuffleMode,
            repeatMode: payload.repeatMode,
            playbackRate: payload.playbackRate,
            artwork: nil
        ))
    }

    static func fetchNowPlayingSnapshot(includeArtwork: Bool = true, completion: @escaping (NowPlayingSnapshot?) -> Void) {
        guard let getNowPlayingInfo, let getNowPlayingApplicationPID else { completion(nil); return }
        let completeOnce = OneShotCompletion<NowPlayingSnapshot?>(completion)
        let queue = DispatchQueue.global(qos: .userInitiated)
        queue.asyncAfter(deadline: .now() + 1.5) { completeOnce.complete(nil) }

        MediaRemoteFormatSnapshotPolicy.readStableSnapshot(
            readPID: { getNowPlayingApplicationPID(queue, $0) },
            readInfo: { callback in
                getNowPlayingInfo(queue) { raw in
                    guard let info = raw as? [String: Any] else { callback(nil); return }
                    guard MediaRemoteFormatSnapshotPolicy.playbackRate(info[kPlaybackRate] as? NSNumber) == nil,
                          let getNowPlayingApplicationIsPlaying else {
                        callback(info)
                        return
                    }
                    // Read the fallback state before the trailing PID check.
                    getNowPlayingApplicationIsPlaying(queue) { state in
                        var snapshot = info
                        snapshot[kPlayingState] = state != 0
                        callback(snapshot)
                    }
                }
            }
        ) { snapshot in
            guard let snapshot, let bundleID = bundleIdentifier(forPID: snapshot.pid) else {
                completeOnce.complete(nil)
                return
            }
            let info = trackInfo(from: snapshot.info, pid: snapshot.pid, bundleIdentifier: bundleID, includeArtwork: includeArtwork)
            completeOnce.complete(NowPlayingSnapshot(trackInfo: info, trackIdentifier: extractTrackIdentifier(from: snapshot.info)))
        }
    }

    private static func extractTrackIdentifier(from dict: [String: Any]) -> String? {
        let nonEmpty: (String?) -> String? = {
            guard let trimmed = $0?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
            return trimmed
        }
        if let str = nonEmpty(dict[kUniqueIdentifier] as? String) { return str }
        if let num = dict[kUniqueIdentifier] as? NSNumber, num.int64Value != 0 { return num.stringValue }
        return nonEmpty(dict[kContentItemIdentifier] as? String)
    }

    private static func trackInfo(from dict: [String: Any], pid: pid_t, bundleIdentifier: String, includeArtwork: Bool) -> TrackInfo {
        let artworkDataBase64 = (includeArtwork ? (dict[kArtworkData] as? NSData) : nil)
            .flatMap { $0.length <= RateSyncWidgetConfiguration.maxArtworkDataBytes ? $0.base64EncodedString() : nil }
        let playbackRate = MediaRemoteFormatSnapshotPolicy.playbackRate(dict[kPlaybackRate] as? NSNumber)
        let state = playbackRate.map { $0 > 0 } ?? (dict[kPlayingState] as? Bool)
        let durationMicros = (dict[kDuration] as? NSNumber).flatMap {
            let seconds = $0.doubleValue
            return seconds.isFinite && seconds > 0 ? seconds * 1_000_000 : nil
        }
        return TrackInfo(payload: TrackInfo.Payload(
            title: dict[kTitle] as? String,
            artist: dict[kArtist] as? String,
            album: dict[kAlbum] as? String,
            isPlaying: state,
            durationMicros: durationMicros,
            bundleIdentifier: bundleIdentifier,
            artworkDataBase64: artworkDataBase64,
            artworkMimeType: dict[kArtworkMimeType] as? String,
            timestampEpochMicros: (dict[kTimestamp] as? Date).map { floor($0.timeIntervalSince1970 * 1_000_000) },
            PID: pid,
            playbackRate: playbackRate
        ))
    }
}
