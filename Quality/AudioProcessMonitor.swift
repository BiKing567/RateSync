//
//  AudioProcessMonitor.swift
//  RateSync
//
//  Created by Vincent Neo on 1/5/22.
//

import AppKit
import CoreAudio
import Foundation
import MediaRemoteAdapter
import OSLog

protocol AudioProcessMonitoring: AnyObject {
    var onProcessActivityChanged: (() -> Void)? { get set }
    func currentAudioProcesses() -> [AudioProcessSnapshot]
    func startMonitoring()
    func stopMonitoring()
}

final class CoreAudioProcessMonitor: AudioProcessMonitoring {

    var onProcessActivityChanged: (() -> Void)?

    private static let monitorQueueKey = DispatchSpecificKey<Void>()
    private let monitorQueue = DispatchQueue(label: "com.biking.RateSync.audioProcessMonitor", qos: .userInitiated)
    private let processCacheLock = NSLock()
    private var cachedProcessMetadata: [AudioObjectID: (pid: pid_t, bundleIdentifier: String?)] = [:]
    private var isMonitoring = false
    private var processListListenerBlock: AudioObjectPropertyListenerBlock?
    private var observedProcessListeners: [AudioObjectID: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)]] = [:]

    init() {
        monitorQueue.setSpecific(key: Self.monitorQueueKey, value: ())
    }

    deinit {
        stopMonitoring()
    }

    func startMonitoring() {
        monitorQueue.async { [weak self] in
            guard let self, !self.isMonitoring else { return }
            self.isMonitoring = true
            self.registerProcessListListener()
            self.updateProcessListeners()
        }
    }

    func stopMonitoring() {
        let teardown = {
            guard self.isMonitoring else { return }
            self.isMonitoring = false
            self.unregisterAllListeners()
        }
        if DispatchQueue.getSpecific(key: Self.monitorQueueKey) != nil {
            teardown()
        } else {
            monitorQueue.sync(execute: teardown)
        }
    }

    func currentAudioProcesses() -> [AudioProcessSnapshot] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        let systemObj = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(systemObj, &address, 0, nil, &size) == noErr, size > 0 else {
            return []
        }

        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var processIDs = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(systemObj, &address, 0, nil, &size, &processIDs) == noErr else {
            return []
        }

        pruneProcessMetadataCache(keeping: Set(processIDs))

        var snapshots: [AudioProcessSnapshot] = []
        snapshots.reserveCapacity(processIDs.count)
        for pidObj in processIDs {
            if let snapshot = readProcessSnapshot(pidObj) {
                snapshots.append(snapshot)
            }
        }
        return snapshots
    }

    private func pruneProcessMetadataCache(keeping activeObjectIDs: Set<AudioObjectID>) {
        processCacheLock.lock()
        cachedProcessMetadata = cachedProcessMetadata.filter { activeObjectIDs.contains($0.key) }
        processCacheLock.unlock()
    }

    private func readProcessMetadata(_ pidObj: AudioObjectID) -> (pid: pid_t, bundleIdentifier: String?)? {
        processCacheLock.lock()
        let cached = cachedProcessMetadata[pidObj]
        processCacheLock.unlock()
        if let cached {
            return cached
        }

        var pidVal: pid_t = 0
        var pidSize = UInt32(MemoryLayout<pid_t>.size)
        var pidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(pidObj, &pidAddr, 0, nil, &pidSize, &pidVal) == noErr else {
            return nil
        }

        var bundleRef: Unmanaged<CFString>?
        var bundleSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var bundleAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var bundleIdentifier: String?
        if AudioObjectGetPropertyData(pidObj, &bundleAddr, 0, nil, &bundleSize, &bundleRef) == noErr,
           let ref = bundleRef {
            bundleIdentifier = ref.takeRetainedValue() as String
        }
        if bundleIdentifier == nil || bundleIdentifier?.isEmpty == true {
            bundleIdentifier = NSRunningApplication(processIdentifier: pidVal)?.bundleIdentifier
        }

        let metadata = (pid: pidVal, bundleIdentifier: bundleIdentifier)
        processCacheLock.lock()
        cachedProcessMetadata[pidObj] = metadata
        processCacheLock.unlock()
        return metadata
    }

    private func readProcessSnapshot(_ pidObj: AudioObjectID) -> AudioProcessSnapshot? {
        guard let metadata = readProcessMetadata(pidObj) else {
            return nil
        }

        var isRunning: UInt32 = 0
        var isRunningSize = UInt32(MemoryLayout<UInt32>.size)
        var isRunningAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectGetPropertyData(pidObj, &isRunningAddr, 0, nil, &isRunningSize, &isRunning)

        // Idle audio clients have no active output devices needed by arbitration;
        // skipping device queries cuts 2-4 HAL IPC calls for most processes.
        var devices: [AudioObjectID] = []
        if isRunning > 0 {
            var devSize: UInt32 = 0
            var devAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyDevices,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectGetPropertyDataSize(pidObj, &devAddr, 0, nil, &devSize) == noErr && devSize > 0 {
                let devCount = Int(devSize) / MemoryLayout<AudioObjectID>.size
                devices = [AudioObjectID](repeating: 0, count: devCount)
                _ = AudioObjectGetPropertyData(pidObj, &devAddr, 0, nil, &devSize, &devices)
            } else {
                // Fall back to global scope if output scope returned no devices
                var globalDevAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioProcessPropertyDevices,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                if AudioObjectGetPropertyDataSize(pidObj, &globalDevAddr, 0, nil, &devSize) == noErr && devSize > 0 {
                    let devCount = Int(devSize) / MemoryLayout<AudioObjectID>.size
                    devices = [AudioObjectID](repeating: 0, count: devCount)
                    _ = AudioObjectGetPropertyData(pidObj, &globalDevAddr, 0, nil, &devSize, &devices)
                }
            }
        }

        return AudioProcessSnapshot(
            pid: metadata.pid,
            bundleIdentifier: metadata.bundleIdentifier,
            isRunningOutput: isRunning > 0,
            outputDeviceIDs: devices
        )
    }

    private func registerProcessListListener() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.monitorQueue.async {
                guard let self, self.isMonitoring else { return }
                self.updateProcessListeners()
                self.onProcessActivityChanged?()
            }
        }
        let systemObj = AudioObjectID(kAudioObjectSystemObject)
        if AudioObjectAddPropertyListenerBlock(systemObj, &address, monitorQueue, block) == noErr {
            self.processListListenerBlock = block
        }
    }

    private func updateProcessListeners() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        let systemObj = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(systemObj, &address, 0, nil, &size) == noErr, size > 0 else {
            return
        }

        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var currentPIDs = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(systemObj, &address, 0, nil, &size, &currentPIDs) == noErr else {
            return
        }

        let currentSet = Set(currentPIDs)
        // Remove dead listeners
        for (pidObj, listeners) in observedProcessListeners where !currentSet.contains(pidObj) {
            for (var addr, blk) in listeners {
                AudioObjectRemovePropertyListenerBlock(pidObj, &addr, monitorQueue, blk)
            }
            observedProcessListeners.removeValue(forKey: pidObj)
        }

        // Add listeners for registered players
        for pidObj in currentPIDs where observedProcessListeners[pidObj] == nil {
            guard let snapshot = readProcessSnapshot(pidObj),
                  let bundleID = snapshot.bundleIdentifier,
                  MultiPlayerArbitrationPolicy.registeredBundleIdentifiers.contains(bundleID) else {
                continue
            }

            var listeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
            let notifyBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.monitorQueue.async {
                    guard let self, self.isMonitoring else { return }
                    self.onProcessActivityChanged?()
                }
            }

            var runningAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningOutput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectAddPropertyListenerBlock(pidObj, &runningAddr, monitorQueue, notifyBlock) == noErr {
                listeners.append((runningAddr, notifyBlock))
            }

            var devAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyDevices,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectAddPropertyListenerBlock(pidObj, &devAddr, monitorQueue, notifyBlock) == noErr {
                listeners.append((devAddr, notifyBlock))
            }

            if !listeners.isEmpty {
                observedProcessListeners[pidObj] = listeners
            }
        }
    }

    private func unregisterAllListeners() {
        if let block = processListListenerBlock {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyProcessObjectList,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, monitorQueue, block)
            processListListenerBlock = nil
        }
        for (pidObj, listeners) in observedProcessListeners {
            for (var addr, blk) in listeners {
                AudioObjectRemovePropertyListenerBlock(pidObj, &addr, monitorQueue, blk)
            }
        }
        observedProcessListeners.removeAll()
    }
}

// MARK: - Playback Status Resolver

struct PlayerTrackRecord {
    let trackInfo: TrackInfo
    let bundleIdentifier: String
    let processID: pid_t?
    let recordedAt: Date
    let trackIdentifier: String?

    init(
        trackInfo: TrackInfo,
        bundleIdentifier: String,
        processID: pid_t?,
        recordedAt: Date,
        trackIdentifier: String? = nil
    ) {
        self.trackInfo = trackInfo
        self.bundleIdentifier = bundleIdentifier
        self.processID = processID
        self.recordedAt = recordedAt
        self.trackIdentifier = trackIdentifier
    }
}

final class PlayerPlaybackStatusResolver {
    typealias SpotifyPlaybackState = SpotifyPlaybackStateSnapshot

    static let defaultMaxCacheAge: TimeInterval = 15.0

    private let appleMusic: AppleMusicService
    private let statusQueue = DispatchQueue(label: "com.biking.RateSync.playerPlaybackStatusResolver", qos: .userInitiated)
    private var compiledSpotifyPlaybackScript: NSAppleScript?

    init(appleMusic: AppleMusicService) {
        self.appleMusic = appleMusic
    }

    private static func isProcessInstanceValid(
        pid: pid_t,
        bundleIdentifier: String,
        launchDate: Date
    ) -> Bool {
        guard let currentApp = NSRunningApplication(processIdentifier: pid),
              !currentApp.isTerminated,
              currentApp.bundleIdentifier == bundleIdentifier,
              currentApp.launchDate == launchDate else {
            return false
        }
        return true
    }

    func fetchDirectTrackSnapshot(
        for bundleIdentifier: String,
        expectedPID: pid_t,
        completion: @escaping (TrackInfo?) -> Void
    ) {
        statusQueue.async { [weak self] in
            guard let self, expectedPID > 0,
                  let app = NSRunningApplication(processIdentifier: expectedPID),
                  !app.isTerminated, app.bundleIdentifier == bundleIdentifier,
                  let launchDate = app.launchDate else {
                completion(nil)
                return
            }

            switch bundleIdentifier {
            case PlayerProfile.appleMusic.bundleIdentifier:
                self.appleMusic.fetchPlaybackState(allowCached: false) { state in
                    guard Self.isProcessInstanceValid(pid: expectedPID, bundleIdentifier: bundleIdentifier, launchDate: launchDate),
                          let state, state.isPlaying,
                          let title = state.title?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !title.isEmpty else {
                        completion(nil)
                        return
                    }
                    completion(TrackInfo(payload: TrackInfo.Payload(
                        title: title,
                        artist: state.artist,
                        album: state.album,
                        isPlaying: true,
                        bundleIdentifier: bundleIdentifier,
                        PID: expectedPID
                    )))
                }

            case PlayerProfile.spotify.bundleIdentifier:
                guard let spotifyState = self.querySpotifyPlaybackState(),
                      Self.isProcessInstanceValid(pid: expectedPID, bundleIdentifier: bundleIdentifier, launchDate: launchDate),
                      spotifyState.status == .playing,
                      let title = spotifyState.title?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !title.isEmpty else {
                    completion(nil)
                    return
                }
                completion(TrackInfo(payload: TrackInfo.Payload(
                    title: title,
                    artist: spotifyState.artist,
                    album: spotifyState.album,
                    isPlaying: true,
                    bundleIdentifier: bundleIdentifier,
                    PID: expectedPID
                )))

            default:
                completion(nil)
            }
        }
    }

    func resolveDirectTrackPlaybackStatus(
        for bundleIdentifier: String,
        activeProcessIDs: Set<pid_t>,
        latestRecord: PlayerTrackRecord?,
        expectedTrackIdentifier: String? = nil,
        expectedSampleRate: Double? = nil,
        sampleRateMatchMode: SampleRateMatchMode = .ignore,
        onDiscoveredAppleMusicTrackIdentifier: ((String) -> Void)? = nil,
        completion: @escaping (PlayerPlaybackStatus) -> Void
    ) {
        statusQueue.async { [weak self] in
            guard let self, let record = latestRecord,
                  record.bundleIdentifier == bundleIdentifier,
                  let pid = record.processID ?? record.trackInfo.payload.PID,
                  record.trackInfo.payload.PID == nil || record.trackInfo.payload.PID == pid,
                  record.trackInfo.payload.bundleIdentifier == nil || record.trackInfo.payload.bundleIdentifier == bundleIdentifier,
                  activeProcessIDs.contains(pid),
                  let app = NSRunningApplication(processIdentifier: pid),
                  !app.isTerminated, app.bundleIdentifier == bundleIdentifier,
                  let launchDate = app.launchDate else {
                completion(.unknown)
                return
            }

            let cached = record.trackInfo.payload
            let expected = PlayerTrackIdentity(
                playerTrackID: expectedTrackIdentifier ?? record.trackIdentifier,
                title: cached.title,
                artist: cached.artist,
                album: cached.album,
                durationMicros: cached.durationMicros,
                sampleRate: expectedSampleRate
            )
            switch bundleIdentifier {
            case PlayerProfile.appleMusic.bundleIdentifier:
                self.appleMusic.fetchPlaybackState(allowCached: false) { state in
                    guard Self.isProcessInstanceValid(pid: pid, bundleIdentifier: bundleIdentifier, launchDate: launchDate),
                          let state else {
                        completion(.unknown)
                        return
                    }
                    guard state.isPlaying else {
                        completion(.paused)
                        return
                    }
                    let live = PlayerTrackIdentity(
                        playerTrackID: state.trackIdentifier,
                        title: state.title,
                        artist: state.artist,
                        album: state.album,
                        sampleRate: state.sampleRate
                    )
                    switch AppleMusicFormatPolicy.verifyLiveWriteCandidate(
                        expected: expected,
                        live: live,
                        sampleRateMatchMode: sampleRateMatchMode
                    ) {
                    case .authorized:
                        completion(.playing)
                    case .rejected:
                        completion(.unknown)
                    case .requiresEvidenceRecollection(let discoveredTrackID):
                        onDiscoveredAppleMusicTrackIdentifier?(discoveredTrackID)
                        completion(.unknown)
                    }
                }

            case PlayerProfile.spotify.bundleIdentifier:
                guard let spotifyState = self.querySpotifyPlaybackState(),
                      Self.isProcessInstanceValid(pid: pid, bundleIdentifier: bundleIdentifier, launchDate: launchDate) else {
                    completion(.unknown)
                    return
                }
                guard spotifyState.status == .playing else {
                    completion(spotifyState.status)
                    return
                }
                let live = PlayerTrackIdentity(
                    playerTrackID: spotifyState.trackIdentifier,
                    title: spotifyState.title,
                    artist: spotifyState.artist,
                    album: spotifyState.album
                )
                completion(
                    PlayerTrackIdentity.matches(
                        expected: expected,
                        live: live,
                        sampleRateMatchMode: .ignore
                    ) ? .playing : .unknown
                )

            default:
                self.resolveCachedTrackFromLivePlayback(
                    record,
                    runningApp: app,
                    activeProcessIDs: activeProcessIDs,
                    expectedTrackIdentifier: expectedTrackIdentifier,
                    requiresLiveEvidence: true,
                    maxFreshness: Self.defaultMaxCacheAge
                ) { status in
                    completion(
                        Self.isProcessInstanceValid(pid: pid, bundleIdentifier: bundleIdentifier, launchDate: launchDate)
                            ? status
                            : .unknown
                    )
                }
            }
        }
    }

    func resolvePlaybackStatus(
        for bundleIdentifier: String,
        activeProcessIDs: Set<pid_t>,
        latestRecord: PlayerTrackRecord?,
        hasOtherAudioSource: Bool,
        requiresLiveEvidence: Bool,
        maxFreshness: TimeInterval = defaultMaxCacheAge,
        onTrackIdentityResolved: ((PlayerTrackIdentity) -> Void)? = nil,
        completion: @escaping (PlayerPlaybackStatus) -> Void
    ) {
        statusQueue.async { [weak self] in
            guard let self else {
                completion(.unknown)
                return
            }

            // If the app is not running in NSWorkspace, it is stopped.
            guard let runningApp = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first else {
                completion(.stopped)
                return
            }

            let isValidAndFreshRecord: Bool = {
                guard let record = latestRecord else { return false }
                let effectivePID = record.processID ?? record.trackInfo.payload.PID
                return PlayerPlaybackRecordValidator.isValid(
                    recordPID: effectivePID,
                    recordTimestamp: record.recordedAt,
                    activeProcessPIDs: activeProcessIDs,
                    appProcessID: runningApp.processIdentifier,
                    appLaunchDate: runningApp.launchDate,
                    maxFreshness: maxFreshness
                )
            }()

            let cachedStatus = PlayerPlaybackRecordValidator.recentStatus(
                isFresh: isValidAndFreshRecord && !requiresLiveEvidence,
                isPlaying: latestRecord?.trackInfo.payload.isPlaying,
                hasOtherAudioSource: hasOtherAudioSource
            )
            switch bundleIdentifier {
            case PlayerProfile.appleMusic.bundleIdentifier:
                self.appleMusic.fetchPlaybackState(allowCached: !requiresLiveEvidence) { state in
                    if let state {
                        if state.isPlaying, let onTrackIdentityResolved {
                            onTrackIdentityResolved(
                                PlayerTrackIdentity(
                                    playerTrackID: state.trackIdentifier,
                                    title: state.title,
                                    artist: state.artist,
                                    album: state.album,
                                    sampleRate: state.sampleRate
                                )
                            )
                        }
                        completion(state.isPlaying ? .playing : .paused)
                    } else if let cachedStatus {
                        completion(cachedStatus)
                    } else {
                        completion(.unknown)
                    }
                }

            case PlayerProfile.spotify.bundleIdentifier:
                if let spotifyState = self.querySpotifyPlaybackState() {
                    if spotifyState.status == .playing, let onTrackIdentityResolved {
                        onTrackIdentityResolved(
                            PlayerTrackIdentity(
                                playerTrackID: spotifyState.trackIdentifier,
                                title: spotifyState.title,
                                artist: spotifyState.artist,
                                album: spotifyState.album
                            )
                        )
                    }
                    completion(spotifyState.status)
                } else if let cachedStatus {
                    completion(cachedStatus)
                } else {
                    completion(.unknown)
                }

            case PlayerProfile.neteaseMusic.bundleIdentifier, PlayerProfile.qqMusic.bundleIdentifier:
                if let cachedStatus {
                    completion(cachedStatus)
                } else if let record = latestRecord, record.bundleIdentifier == bundleIdentifier {
                    self.resolveCachedTrackFromLivePlayback(
                        record,
                        runningApp: runningApp,
                        activeProcessIDs: activeProcessIDs,
                        expectedTrackIdentifier: nil,
                        requiresLiveEvidence: requiresLiveEvidence,
                        maxFreshness: maxFreshness,
                        completion: completion
                    )
                } else {
                    completion(.unknown)
                }

            default:
                completion(.unknown)
            }
        }
    }

    private func resolveCachedTrackFromLivePlayback(
        _ record: PlayerTrackRecord,
        runningApp: NSRunningApplication,
        activeProcessIDs: Set<pid_t>,
        expectedTrackIdentifier: String?,
        requiresLiveEvidence: Bool,
        maxFreshness: TimeInterval,
        completion: @escaping (PlayerPlaybackStatus) -> Void
    ) {
        let cached = record.trackInfo.payload
        let recordPID = record.processID ?? cached.PID
        guard let recordPID, activeProcessIDs.contains(recordPID),
              PlayerPlaybackRecordValidator.isValid(
                recordPID: recordPID,
                recordTimestamp: record.recordedAt,
                activeProcessPIDs: activeProcessIDs,
                appProcessID: runningApp.processIdentifier,
                appLaunchDate: runningApp.launchDate,
                maxFreshness: .infinity
              ) else {
            completion(.unknown)
            return
        }

        let expected = PlayerTrackIdentity(
            playerTrackID: expectedTrackIdentifier ?? record.trackIdentifier,
            title: cached.title,
            artist: cached.artist,
            album: cached.album,
            durationMicros: cached.durationMicros
        )
        MediaRemoteSampleRateProbe.fetchNowPlayingSnapshot(includeArtwork: false) { snapshot in
            let live = snapshot?.trackInfo.payload
            let liveIdentity = PlayerTrackIdentity(
                playerTrackID: snapshot?.trackIdentifier,
                title: live?.title,
                artist: live?.artist,
                album: live?.album,
                durationMicros: live?.durationMicros
            )
            // Single-player recovery validates title/artist/album, track identifier, and duration.
            let isSameTrack = PlayerTrackIdentity.matches(
                expected: expected,
                live: liveIdentity,
                requiresMatchingSampleRate: false
            )
            completion(PlayerPlaybackRecordValidator.statusFromLiveSnapshot(
                recordBundleIdentifier: record.bundleIdentifier,
                recordPID: recordPID,
                recordIsPlaying: cached.isPlaying,
                recordTimestamp: record.recordedAt,
                liveBundleIdentifier: live?.bundleIdentifier,
                livePID: live?.PID,
                liveIsPlaying: live?.isPlaying,
                isSameTrack: isSameTrack,
                requiresLiveEvidence: requiresLiveEvidence,
                maxFreshness: maxFreshness
            ))
        }
    }

    private func querySpotifyPlaybackState() -> SpotifyPlaybackState? {
        let script = """
        tell application "Spotify"
            set sep to character id 31
            if player state is playing then
                set idBefore to ""
                try
                    set rawBefore to id of current track
                    if rawBefore is not missing value then set idBefore to (rawBefore as string)
                end try
                set trackName to ""
                try
                    set rawName to name of current track
                    if rawName is not missing value then set trackName to (rawName as string)
                end try
                set trackArtist to ""
                try
                    set rawArtist to artist of current track
                    if rawArtist is not missing value then set trackArtist to (rawArtist as string)
                end try
                set trackAlbum to ""
                try
                    set rawAlbum to album of current track
                    if rawAlbum is not missing value then set trackAlbum to (rawAlbum as string)
                end try
                set idAfter to ""
                try
                    set rawAfter to id of current track
                    if rawAfter is not missing value then set idAfter to (rawAfter as string)
                end try
                if idBefore is not idAfter then return "changing"
                return "playing" & sep & idBefore & sep & trackName & sep & trackArtist & sep & trackAlbum
            else if player state is stopped then
                return "stopped"
            else
                return "paused"
            end if
        end tell
        """
        let appleScript: NSAppleScript
        if let cached = compiledSpotifyPlaybackScript {
            appleScript = cached
        } else {
            guard let compiled = NSAppleScript(source: script) else { return nil }
            var compileError: NSDictionary?
            guard compiled.compileAndReturnError(&compileError) else { return nil }
            compiledSpotifyPlaybackScript = compiled
            appleScript = compiled
        }
        var error: NSDictionary?
        let result = appleScript.executeAndReturnError(&error)
        if error != nil {
            compiledSpotifyPlaybackScript = nil
            return nil
        }
        guard let raw = result.stringValue else { return nil }
        return Self.parseSpotifyPlaybackStateOutput(raw)
    }

    static func parseSpotifyPlaybackStateOutput(_ output: String) -> SpotifyPlaybackState? {
        PlayerAppleScriptOutputParser.parseSpotifyPlaybackState(output)
    }
}
