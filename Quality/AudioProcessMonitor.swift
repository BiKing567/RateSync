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
    private var processListListener: (AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)?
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
        guard let processIDs = CoreAudioHAL.objectIDs(CoreAudioHAL.systemObject, selector: kAudioHardwarePropertyProcessObjectList),
              !processIDs.isEmpty else {
            return []
        }
        let activeSet = Set(processIDs)
        processCacheLock.withLock {
            cachedProcessMetadata = cachedProcessMetadata.filter { activeSet.contains($0.key) }
        }
        return processIDs.compactMap(readProcessSnapshot)
    }

    private func readProcessMetadata(_ pidObj: AudioObjectID) -> (pid: pid_t, bundleIdentifier: String?)? {
        if let cached = processCacheLock.withLock({ cachedProcessMetadata[pidObj] }) {
            return cached
        }
        guard let pidVal = CoreAudioHAL.read(pidObj, selector: kAudioProcessPropertyPID, initial: pid_t(0)).value else {
            return nil
        }
        var bundleIdentifier = CoreAudioHAL.readCFString(pidObj, selector: kAudioProcessPropertyBundleID)
        if bundleIdentifier == nil || bundleIdentifier?.isEmpty == true {
            bundleIdentifier = NSRunningApplication(processIdentifier: pidVal)?.bundleIdentifier
        }
        let metadata = (pid: pidVal, bundleIdentifier: bundleIdentifier)
        if let bundleIdentifier, !bundleIdentifier.isEmpty {
            processCacheLock.withLock { cachedProcessMetadata[pidObj] = metadata }
        }
        return metadata
    }

    private func readProcessSnapshot(_ pidObj: AudioObjectID) -> AudioProcessSnapshot? {
        guard let metadata = readProcessMetadata(pidObj) else { return nil }
        let isRunning = (CoreAudioHAL.read(pidObj, selector: kAudioProcessPropertyIsRunningOutput, initial: UInt32(0)).value ?? 0) > 0

        // Idle audio clients have no active output devices needed by arbitration;
        // skipping device queries cuts 2-4 HAL IPC calls for most processes.
        let devices: [AudioObjectID] = isRunning
            ? (CoreAudioHAL.objectIDs(pidObj, selector: kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput) ?? [])
            : []
        return AudioProcessSnapshot(pid: metadata.pid, bundleIdentifier: metadata.bundleIdentifier, isRunningOutput: isRunning, outputDeviceIDs: devices)
    }

    private func registerProcessListListener() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.monitorQueue.async {
                guard let self, self.isMonitoring else { return }
                self.updateProcessListeners()
                self.onProcessActivityChanged?()
            }
        }
        if let addr = CoreAudioHAL.addListener(
            CoreAudioHAL.systemObject, selector: kAudioHardwarePropertyProcessObjectList, queue: monitorQueue, block: block
        ) {
            processListListener = (addr, block)
        }
    }

    private func updateProcessListeners() {
        guard let currentPIDs = CoreAudioHAL.objectIDs(CoreAudioHAL.systemObject, selector: kAudioHardwarePropertyProcessObjectList),
              !currentPIDs.isEmpty else {
            return
        }
        let currentSet = Set(currentPIDs)
        for (pidObj, listeners) in observedProcessListeners where !currentSet.contains(pidObj) {
            CoreAudioHAL.removeListeners(on: pidObj, listeners, queue: monitorQueue)
            observedProcessListeners.removeValue(forKey: pidObj)
        }

        let observedProperties: [(AudioObjectPropertySelector, AudioObjectPropertyScope)] = [
            (kAudioProcessPropertyIsRunningOutput, kAudioObjectPropertyScopeGlobal),
            (kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput),
        ]
        for pidObj in currentPIDs where observedProcessListeners[pidObj] == nil {
            guard let snapshot = readProcessSnapshot(pidObj),
                  let bundleID = snapshot.bundleIdentifier,
                  MultiPlayerArbitrationPolicy.registeredBundleIdentifiers.contains(bundleID) else {
                continue
            }
            let notifyBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.monitorQueue.async {
                    guard let self, self.isMonitoring else { return }
                    self.onProcessActivityChanged?()
                }
            }
            let listeners = observedProperties.compactMap { selector, scope in
                CoreAudioHAL.addListener(pidObj, selector: selector, scope: scope, queue: monitorQueue, block: notifyBlock)
                    .map { ($0, notifyBlock) }
            }
            if !listeners.isEmpty {
                observedProcessListeners[pidObj] = listeners
            }
        }
    }

    private func unregisterAllListeners() {
        if let listener = processListListener {
            CoreAudioHAL.removeListeners(on: CoreAudioHAL.systemObject, [listener], queue: monitorQueue)
            processListListener = nil
        }
        for (pidObj, listeners) in observedProcessListeners {
            CoreAudioHAL.removeListeners(on: pidObj, listeners, queue: monitorQueue)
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

    init(trackInfo: TrackInfo, bundleIdentifier: String, processID: pid_t?, recordedAt: Date, trackIdentifier: String? = nil) {
        self.trackInfo = trackInfo
        self.bundleIdentifier = bundleIdentifier
        self.processID = processID
        self.recordedAt = recordedAt
        self.trackIdentifier = trackIdentifier
    }
}

struct PlayerRunningApplication {
    let processIdentifier: pid_t
    let launchDate: Date?
}

final class PlayerPlaybackStatusResolver {
    typealias SpotifyPlaybackState = SpotifyPlaybackStateSnapshot
    typealias LiveSnapshotProvider = (@escaping (MediaRemoteSampleRateProbe.NowPlayingSnapshot?) -> Void) -> Void

    static let defaultMaxCacheAge: TimeInterval = 15.0

    private let appleMusic: AppleMusicService
    private let liveSnapshotProvider: LiveSnapshotProvider
    private let runningAppLookup: (String) -> PlayerRunningApplication?
    private let runningAppByPIDLookup: (pid_t, String) -> PlayerRunningApplication?
    private let statusQueue = DispatchQueue(label: "com.biking.RateSync.playerPlaybackStatusResolver", qos: .userInitiated)
    private var compiledSpotifyPlaybackScript: NSAppleScript?

    init(
        appleMusic: AppleMusicService,
        liveSnapshotProvider: @escaping LiveSnapshotProvider = { completion in
            MediaRemoteSampleRateProbe.fetchLiveNowPlayingSnapshot(includeArtwork: false, completion: completion)
        },
        runningAppLookup: ((String) -> PlayerRunningApplication?)? = nil,
        runningAppByPIDLookup: ((pid_t, String) -> PlayerRunningApplication?)? = nil
    ) {
        self.appleMusic = appleMusic
        self.liveSnapshotProvider = liveSnapshotProvider
        self.runningAppLookup = runningAppLookup ?? { bundleIdentifier in
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first else {
                return nil
            }
            return PlayerRunningApplication(processIdentifier: app.processIdentifier, launchDate: app.launchDate)
        }
        self.runningAppByPIDLookup = runningAppByPIDLookup ?? { pid, bundleIdentifier in
            guard pid > 0,
                  let app = NSRunningApplication(processIdentifier: pid),
                  !app.isTerminated,
                  app.bundleIdentifier == bundleIdentifier,
                  let launchDate = app.launchDate else {
                return nil
            }
            return PlayerRunningApplication(processIdentifier: pid, launchDate: launchDate)
        }
    }

    private func isProcessInstanceValid(pid: pid_t, bundleIdentifier: String, launchDate: Date) -> Bool {
        runningAppByPIDLookup(pid, bundleIdentifier)?.launchDate == launchDate
    }

    private static func makePlayingTrackInfo(
        title: String?, artist: String?, album: String?, bundleIdentifier: String, pid: pid_t
    ) -> TrackInfo? {
        guard let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return TrackInfo(payload: TrackInfo.Payload(
            title: trimmed, artist: artist, album: album,
            isPlaying: true, bundleIdentifier: bundleIdentifier, PID: pid
        ))
    }

    private static func trackIdentity(from state: AppleMusicService.PlaybackState) -> PlayerTrackIdentity {
        PlayerTrackIdentity(
            playerTrackID: state.trackIdentifier, title: state.title, artist: state.artist,
            album: state.album, sampleRate: state.sampleRate
        )
    }

    private static func trackIdentity(from state: SpotifyPlaybackState) -> PlayerTrackIdentity {
        PlayerTrackIdentity(
            playerTrackID: state.trackIdentifier, title: state.title, artist: state.artist, album: state.album
        )
    }

    func fetchDirectTrackSnapshot(
        for bundleIdentifier: String,
        expectedPID: pid_t,
        completion: @escaping (TrackInfo?) -> Void
    ) {
        statusQueue.async { [weak self] in
            guard let self,
                  let runningApp = self.runningAppByPIDLookup(expectedPID, bundleIdentifier),
                  let launchDate = runningApp.launchDate else {
                completion(nil)
                return
            }

            switch bundleIdentifier {
            case PlayerProfile.appleMusic.bundleIdentifier:
                self.appleMusic.fetchPlaybackState(allowCached: false) { state in
                    guard self.isProcessInstanceValid(pid: expectedPID, bundleIdentifier: bundleIdentifier, launchDate: launchDate),
                          let state, state.isPlaying else {
                        completion(nil)
                        return
                    }
                    completion(Self.makePlayingTrackInfo(
                        title: state.title, artist: state.artist, album: state.album,
                        bundleIdentifier: bundleIdentifier, pid: expectedPID
                    ))
                }

            case PlayerProfile.spotify.bundleIdentifier:
                guard let spotifyState = self.querySpotifyPlaybackState(),
                      self.isProcessInstanceValid(pid: expectedPID, bundleIdentifier: bundleIdentifier, launchDate: launchDate),
                      spotifyState.status == .playing else {
                    completion(nil)
                    return
                }
                completion(Self.makePlayingTrackInfo(
                    title: spotifyState.title, artist: spotifyState.artist, album: spotifyState.album,
                    bundleIdentifier: bundleIdentifier, pid: expectedPID
                ))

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
                  let app = self.runningAppByPIDLookup(pid, bundleIdentifier),
                  let launchDate = app.launchDate else {
                completion(.unknown)
                return
            }

            let cached = record.trackInfo.payload
            let expected = PlayerTrackIdentity(
                playerTrackID: expectedTrackIdentifier ?? record.trackIdentifier,
                title: cached.title, artist: cached.artist, album: cached.album,
                durationMicros: cached.durationMicros, sampleRate: expectedSampleRate
            )
            switch bundleIdentifier {
            case PlayerProfile.appleMusic.bundleIdentifier:
                self.appleMusic.fetchPlaybackState(allowCached: false) { state in
                    guard self.isProcessInstanceValid(pid: pid, bundleIdentifier: bundleIdentifier, launchDate: launchDate),
                          let state else {
                        completion(.unknown)
                        return
                    }
                    guard state.isPlaying else { completion(.paused); return }
                    switch AppleMusicFormatPolicy.verifyLiveWriteCandidate(
                        expected: expected, live: Self.trackIdentity(from: state), sampleRateMatchMode: sampleRateMatchMode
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
                      self.isProcessInstanceValid(pid: pid, bundleIdentifier: bundleIdentifier, launchDate: launchDate) else {
                    completion(.unknown)
                    return
                }
                guard spotifyState.status == .playing else { completion(spotifyState.status); return }
                let matches = PlayerTrackIdentity.matches(
                    expected: expected, live: Self.trackIdentity(from: spotifyState), sampleRateMatchMode: .ignore
                )
                completion(matches ? .playing : .unknown)

            default:
                self.resolveCachedTrackFromLivePlayback(
                    record, runningApp: app, activeProcessIDs: activeProcessIDs,
                    expectedTrackIdentifier: expectedTrackIdentifier, requiresLiveEvidence: true,
                    maxFreshness: Self.defaultMaxCacheAge
                ) { status in
                    completion(self.isProcessInstanceValid(pid: pid, bundleIdentifier: bundleIdentifier, launchDate: launchDate) ? status : .unknown)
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
            guard let self else { completion(.unknown); return }
            guard let runningApp = self.runningAppLookup(bundleIdentifier) else {
                completion(.stopped)
                return
            }

            let isValidAndFreshRecord = latestRecord.map { record in
                PlayerPlaybackRecordValidator.isValid(
                    recordPID: record.processID ?? record.trackInfo.payload.PID,
                    recordTimestamp: record.recordedAt,
                    activeProcessPIDs: activeProcessIDs,
                    appProcessID: runningApp.processIdentifier,
                    appLaunchDate: runningApp.launchDate,
                    maxFreshness: maxFreshness
                )
            } ?? false

            let cachedStatus = PlayerPlaybackRecordValidator.recentStatus(
                isFresh: isValidAndFreshRecord && !requiresLiveEvidence,
                isPlaying: latestRecord?.trackInfo.payload.isPlaying,
                hasOtherAudioSource: hasOtherAudioSource
            )

            switch bundleIdentifier {
            case PlayerProfile.appleMusic.bundleIdentifier:
                self.appleMusic.fetchPlaybackState(allowCached: !requiresLiveEvidence) { state in
                    if let state {
                        if state.isPlaying { onTrackIdentityResolved?(Self.trackIdentity(from: state)) }
                        completion(state.isPlaying ? .playing : .paused)
                    } else {
                        completion(cachedStatus ?? .unknown)
                    }
                }

            case PlayerProfile.spotify.bundleIdentifier:
                if let spotifyState = self.querySpotifyPlaybackState() {
                    if spotifyState.status == .playing { onTrackIdentityResolved?(Self.trackIdentity(from: spotifyState)) }
                    completion(spotifyState.status)
                } else {
                    completion(cachedStatus ?? .unknown)
                }

            case PlayerProfile.neteaseMusic.bundleIdentifier, PlayerProfile.qqMusic.bundleIdentifier,
                 PlayerProfile.cog.bundleIdentifier:
                if let cachedStatus {
                    completion(cachedStatus)
                } else if let record = latestRecord, record.bundleIdentifier == bundleIdentifier {
                    self.resolveCachedTrackFromLivePlayback(
                        record, runningApp: runningApp, activeProcessIDs: activeProcessIDs,
                        expectedTrackIdentifier: nil, requiresLiveEvidence: requiresLiveEvidence,
                        maxFreshness: maxFreshness, completion: completion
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
        runningApp: PlayerRunningApplication,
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
                recordPID: recordPID, recordTimestamp: record.recordedAt,
                activeProcessPIDs: activeProcessIDs, appProcessID: runningApp.processIdentifier,
                appLaunchDate: runningApp.launchDate, maxFreshness: .infinity
              ) else {
            completion(.unknown)
            return
        }

        let expected = PlayerTrackIdentity(
            playerTrackID: expectedTrackIdentifier ?? record.trackIdentifier,
            title: cached.title, artist: cached.artist, album: cached.album, durationMicros: cached.durationMicros
        )
        liveSnapshotProvider { snapshot in
            let live = snapshot?.trackInfo.payload
            let liveIdentity = PlayerTrackIdentity(
                playerTrackID: snapshot?.trackIdentifier,
                title: live?.title, artist: live?.artist, album: live?.album, durationMicros: live?.durationMicros
            )
            // Single-player recovery validates title/artist/album, track identifier, and duration.
            let isSameTrack = PlayerTrackIdentity.matches(expected: expected, live: liveIdentity, requiresMatchingSampleRate: false)
            completion(PlayerPlaybackRecordValidator.statusFromLiveSnapshot(
                recordBundleIdentifier: record.bundleIdentifier, recordPID: recordPID,
                recordIsPlaying: cached.isPlaying, recordTimestamp: record.recordedAt,
                liveBundleIdentifier: live?.bundleIdentifier, livePID: live?.PID, liveIsPlaying: live?.isPlaying,
                isSameTrack: isSameTrack, requiresLiveEvidence: requiresLiveEvidence, maxFreshness: maxFreshness
            ))
        }
    }

    private static let spotifyPlaybackScriptSource = """
    if application "Spotify" is not running then return ""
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

    private func querySpotifyPlaybackState() -> SpotifyPlaybackState? {
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: PlayerProfile.spotify.bundleIdentifier).isEmpty else {
            return nil
        }
        let appleScript: NSAppleScript
        if let cached = compiledSpotifyPlaybackScript {
            appleScript = cached
        } else {
            guard let compiled = NSAppleScript(source: Self.spotifyPlaybackScriptSource) else { return nil }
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
        return result.stringValue.flatMap(Self.parseSpotifyPlaybackStateOutput)
    }

    static func parseSpotifyPlaybackStateOutput(_ output: String) -> SpotifyPlaybackState? {
        PlayerAppleScriptOutputParser.parseSpotifyPlaybackState(output)
    }
}
