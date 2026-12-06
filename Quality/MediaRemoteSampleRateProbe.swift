//
//  MediaRemoteSampleRateProbe.swift
//  RateSync
//
//  Created by BiKing567 on 16/8/26.
//
//  Reads the current sample rate / bit depth straight from the private
//  MediaRemote framework. Apps that report audio format info in their
//  Now Playing payload (Apple Music does; third-party apps may not)
//  provide these keys without needing OSLog access or admin privileges.

import Foundation
import AppKit
import OSLog
import MediaRemoteAdapter

enum MediaRemoteSampleRateProbe {
    
    private typealias MRGetNowPlayingInfoCompletion = @convention(block) (CFDictionary?) -> Void
    
    private static let mrHandle: UnsafeMutableRawPointer? = {
        dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY)
    }()
    
    private static let getNowPlayingInfo: (@convention(c) (DispatchQueue, @escaping MRGetNowPlayingInfoCompletion) -> Void)? = {
        guard let handle = mrHandle,
              let sym = dlsym(handle, "MRMediaRemoteGetNowPlayingInfo") else {
            RateSyncLog.switching.info("[MRProbe] MediaRemote symbols unavailable")
            return nil
        }
        return unsafeBitCast(sym, to: (@convention(c) (DispatchQueue, @escaping MRGetNowPlayingInfoCompletion) -> Void).self)
    }()
    
    private typealias MRGetNowPlayingApplicationPIDCompletion = @convention(block) (Int32) -> Void
    
    private static let getNowPlayingApplicationPID: (@convention(c) (DispatchQueue, @escaping MRGetNowPlayingApplicationPIDCompletion) -> Void)? = {
        guard let handle = mrHandle,
              let sym = dlsym(handle, "MRMediaRemoteGetNowPlayingApplicationPID") else {
            return nil
        }
        return unsafeBitCast(sym, to: (@convention(c) (DispatchQueue, @escaping MRGetNowPlayingApplicationPIDCompletion) -> Void).self)
    }()

    private typealias MRGetNowPlayingApplicationIsPlayingCompletion = @convention(block) (UInt8) -> Void
    private typealias MRGetNowPlayingApplicationIsPlaying = @convention(c) (
        DispatchQueue, @escaping MRGetNowPlayingApplicationIsPlayingCompletion
    ) -> Void

    private static let getNowPlayingApplicationIsPlaying: MRGetNowPlayingApplicationIsPlaying? = {
        guard let handle = mrHandle,
              let sym = dlsym(handle, "MRMediaRemoteGetNowPlayingApplicationIsPlaying") else { return nil }
        return unsafeBitCast(sym, to: MRGetNowPlayingApplicationIsPlaying.self)
    }()

    /// Returns the process that MediaRemote currently considers the active
    /// Now Playing source. This is deliberately a lightweight query used
    /// only when two sources compete for control.
    static func fetchActivePlayerPID(completion: @escaping (pid_t?) -> Void) {
        guard let getNowPlayingApplicationPID else {
            completion(nil)
            return
        }

        let completeOnce = OneShotCompletion<pid_t?> {
            completion($0)
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.5) {
            completeOnce.complete(nil)
        }
        let queue = DispatchQueue.global(qos: .userInitiated)
        getNowPlayingApplicationPID(queue) { pid in
            completeOnce.complete(pid > 0 ? pid : nil)
        }
    }
    
    // Private framework headers are not part of the SDK; the keys are
    // plain string constants known from the private MediaRemote API.
    private static let kSampleRate = "kMRMediaRemoteNowPlayingInfoSampleRate"
    private static let kBitDepth = "kMRMediaRemoteNowPlayingInfoBitDepth"
    
    /// Fetches the playing app's reported sample rate (Hz) and bit depth.
    /// Both are nil when the app does not report audio format info, or
    /// when the probe is unavailable. Completion is called on an arbitrary
    /// queue; the caller must hop back to its own serial queue if needed.
    /// A timeout guard ensures the completion always fires, so the
    /// log-based fallback chain can never be blocked by a silent probe.
    ///
    /// - Parameter expectedPID: PID of the app whose track event triggered
    ///   this probe. When another app is the currently active player (e.g.
    ///   two players running at once), the Now Playing dict belongs to that
    ///   other app, so the result is discarded to avoid cross-app data.
    private static let pidBundleCacheLock = NSLock()
    private static var pidBundleCache: [pid_t: (bundleID: String, expiresAt: TimeInterval)] = [:]

    private static func bundleIdentifier(forPID pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        pidBundleCacheLock.lock()
        if let cached = pidBundleCache[pid],
           cached.expiresAt > now,
           kill(pid, 0) == 0 || errno == EPERM {
            pidBundleCacheLock.unlock()
            return cached.bundleID
        }
        pidBundleCacheLock.unlock()

        guard let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else {
            pidBundleCacheLock.lock()
            pidBundleCache.removeValue(forKey: pid)
            pidBundleCacheLock.unlock()
            return nil
        }

        pidBundleCacheLock.lock()
        if pidBundleCache.count >= 64 {
            pidBundleCache = pidBundleCache.filter { $0.value.expiresAt > now }
        }
        pidBundleCache[pid] = (bundleID, now + 30)
        pidBundleCacheLock.unlock()
        return bundleID
    }

    static func fetchAudioFormat(
        expectedPID: pid_t?,
        expectedBundleIdentifier: String? = nil,
        completion: @escaping (Double?, Int?) -> Void
    ) {
        guard let getNowPlayingInfo else {
            completion(nil, nil)
            return
        }
        let completeOnce = OneShotCompletion<(Double?, Int?)> {
            completion($0.0, $0.1)
        }
        // Timeout guard (1.0 s): treat a silent private-API callback as
        // "no data" so the caller's fallback chain keeps running.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 1.0) {
            completeOnce.complete((nil, nil))
        }
        let queue = DispatchQueue.global(qos: .userInitiated)
        guard let getNowPlayingApplicationPID else {
            getNowPlayingInfo(queue) { dict in
                guard expectedPID == nil,
                      expectedBundleIdentifier == nil,
                      RateSwitchingPolicy.shouldAcceptUnverifiedMediaRemoteFormat(expectedPID: nil),
                      let dict = dict as? [String: Any] else {
                    RateSyncLog.switching.info("[MRProbe] active player PID API unavailable, ignoring unverified format")
                    completeOnce.complete((nil, nil))
                    return
                }
                let sampleRate = TrackFormatResolutionPolicy.validSampleRate((dict[kSampleRate] as? NSNumber)?.doubleValue)
                let bitDepth = TrackFormatResolutionPolicy.validBitDepth((dict[kBitDepth] as? NSNumber)?.intValue)
                completeOnce.complete((sampleRate, bitDepth))
            }
            return
        }

        MediaRemoteFormatSnapshotPolicy.readStableSnapshot(
            readPID: { callback in getNowPlayingApplicationPID(queue, callback) },
            readInfo: { callback in getNowPlayingInfo(queue) { callback($0 as? [String: Any]) } }
        ) { snapshot in
            guard let snapshot else {
                completeOnce.complete((nil, nil))
                return
            }
            let bundleID = bundleIdentifier(forPID: snapshot.pid)
            guard MediaRemoteFormatSnapshotPolicy.accepts(
                expectedPID: expectedPID,
                expectedBundleIdentifier: expectedBundleIdentifier,
                activePIDBefore: snapshot.pid,
                activePIDAfter: snapshot.pid,
                activeBundleIdentifier: bundleID
            ) else {
                completeOnce.complete((nil, nil))
                return
            }
            let sampleRate = TrackFormatResolutionPolicy.validSampleRate((snapshot.info[kSampleRate] as? NSNumber)?.doubleValue)
            let bitDepth = TrackFormatResolutionPolicy.validBitDepth((snapshot.info[kBitDepth] as? NSNumber)?.intValue)
            completeOnce.complete((sampleRate, bitDepth))
        }
    }

    // Now Playing dict keys used to rebuild a TrackInfo snapshot.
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

    struct NowPlayingSnapshot {
        let trackInfo: TrackInfo
        let trackIdentifier: String?
    }

    /// Fetches a TrackInfo snapshot of whatever is currently playing,
    /// built from the Now Playing dict plus the active player's PID and
    /// bundle identifier. Used to re-evaluate switching right after the
    /// user changes the monitoring source, without waiting for the next
    /// MediaRemote event. Returns nil when nothing is playing or the
    /// probe is unavailable. Completion is called on an arbitrary queue.
    static func fetchNowPlayingInfo(includeArtwork: Bool = true, completion: @escaping (TrackInfo?) -> Void) {
        fetchNowPlayingSnapshot(includeArtwork: includeArtwork) { snapshot in
            completion(snapshot?.trackInfo)
        }
    }

    static func fetchNowPlayingSnapshot(includeArtwork: Bool = true, completion: @escaping (NowPlayingSnapshot?) -> Void) {
        guard let getNowPlayingInfo, let getNowPlayingApplicationPID else {
            completion(nil)
            return
        }
        let completeOnce = OneShotCompletion<NowPlayingSnapshot?>(completion)
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 1.5) {
            completeOnce.complete(nil)
        }
        let queue = DispatchQueue.global(qos: .userInitiated)
        MediaRemoteFormatSnapshotPolicy.readStableSnapshot(
            readPID: { callback in getNowPlayingApplicationPID(queue, callback) },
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
            guard let snapshot else { completeOnce.complete(nil); return }
            guard let bundleID = bundleIdentifier(forPID: snapshot.pid) else {
                completeOnce.complete(nil)
                return
            }
            let info = trackInfo(from: snapshot.info, pid: snapshot.pid, bundleIdentifier: bundleID, includeArtwork: includeArtwork)
            let trackID = extractTrackIdentifier(from: snapshot.info)
            completeOnce.complete(NowPlayingSnapshot(trackInfo: info, trackIdentifier: trackID))
        }
    }

    private static func extractTrackIdentifier(from dict: [String: Any]) -> String? {
        if let str = dict[kUniqueIdentifier] as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        } else if let num = dict[kUniqueIdentifier] as? NSNumber, num.int64Value != 0 {
            return num.stringValue
        }
        if let contentID = dict[kContentItemIdentifier] as? String {
            let trimmed = contentID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    private static func trackInfo(from dict: [String: Any], pid: pid_t, bundleIdentifier: String, includeArtwork: Bool) -> TrackInfo {
        let artworkDataBase64: String?
        if includeArtwork, let artworkData = dict[kArtworkData] as? NSData,
           artworkData.length <= RateSyncWidgetConfiguration.maxArtworkDataBytes {
            artworkDataBase64 = artworkData.base64EncodedString(options: [])
        } else {
            artworkDataBase64 = nil
        }
        let playbackRate = MediaRemoteFormatSnapshotPolicy.playbackRate(dict[kPlaybackRate] as? NSNumber)
        let state = playbackRate.map { $0 > 0 } ?? (dict[kPlayingState] as? Bool)
        let durationMicros: Double? = {
            guard let seconds = (dict[kDuration] as? NSNumber)?.doubleValue,
                  seconds.isFinite, seconds > 0 else { return nil }
            return seconds * 1_000_000
        }()
        let payload = TrackInfo.Payload(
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
        )
        return TrackInfo(payload: payload)
    }
}
