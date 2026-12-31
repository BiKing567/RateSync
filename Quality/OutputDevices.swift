//
//  OutputDevices.swift
//  Quality
//
//  Created by Vincent Neo on 20/4/22.
//

import Combine
import Foundation
import OSLog
import AppKit
import CoreAudio
import SimplyCoreAudio
import CoreAudioTypes
import MediaRemoteAdapter
import WidgetKit

class OutputDevices: ObservableObject {
    @Published var selectedOutputDevice: AudioDevice? // auto if nil
    @Published var defaultOutputDevice: AudioDevice?
    @Published var outputDevices = [AudioDevice]()
    @Published var currentSampleRate: Float64?
    @Published var currentBitDepth: Int?
    @Published var enableBitDepthDetection = Defaults.shared.userPreferBitDepthDetection
    @Published var isMultiPlayerConflictActive: Bool = false
    @Published var isOSLogAvailable: Bool = true

    /// `processQueue`-owned mirrors of UI-facing `@Published` properties so CoreAudio
    /// switching and arbitration never race with SwiftUI main-thread reads/writes.
    var isMultiPlayerConflictActiveOnProcessQueue: Bool = false
    var isOSLogAvailableOnProcessQueue: Bool = true
    var osLogGrantedAtLaunch: Bool = true
    var consecutiveOSLogFailures: Int = 0
    var lastOSLogFailureAt: Date?
    let osLogAccessLock = NSLock()
    var activeSelectedOutputDevice: AudioDevice?
    var activeDefaultOutputDevice: AudioDevice?
    var isBitDepthDetectionEnabledOnProcessQueue: Bool = Defaults.shared.userPreferBitDepthDetection
    var isSampleRateMultiplesPreferredOnProcessQueue: Bool = Defaults.shared.userPreferSampleRateMultiples
    var isAutoEQEnabledOnProcessQueue: Bool = Defaults.shared.autoEQEnabled
    var isPauseBeforeSwitchEnabledOnProcessQueue: Bool = Defaults.shared.pauseBeforeSampleRateSwitch
    var dacSettleDelayOnProcessQueue: TimeInterval = Defaults.shared.dacSettleDelay
    var isProcessTapConflictProbeEnabledOnProcessQueue: Bool = Defaults.shared.enableProcessTapConflictProbe

    var controlledOutputDevice: AudioDevice? {
        activeSelectedOutputDevice ?? activeDefaultOutputDevice
    }

    func publishOnMain<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<OutputDevices, T>, _ value: T) {
        let apply = { [weak self] in
            guard let self, self[keyPath: keyPath] != value else { return }
            self[keyPath: keyPath] = value
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    func setMultiPlayerConflictActive(_ active: Bool) {
        isMultiPlayerConflictActiveOnProcessQueue = active
        publishOnMain(\.isMultiPlayerConflictActive, active)
    }

    func applySystemAccessStatus(_ status: SystemAccessStatus) {
        let available = status.isOSLogAvailable
        publishOnMain(\.isOSLogAvailable, available)
        let update: () -> Void = { [weak self] in
            self?.osLogAccessLock.withLock {
                self?.osLogGrantedAtLaunch = available
                self?.isOSLogAvailableOnProcessQueue = available
                if available {
                    self?.consecutiveOSLogFailures = 0
                    self?.lastOSLogFailureAt = nil
                } else {
                    self?.lastOSLogFailureAt = Date()
                }
            }
        }
        update()
        processQueue.async(execute: update)
    }
    
    let coreAudioController: CoreAudioDeviceController
    let appleMusic = AppleMusicService()
    let audioProcessMonitor: AudioProcessMonitoring
    let signalProbe: SignalActivityProbing
    lazy var playerPlaybackResolver = PlayerPlaybackStatusResolver(appleMusic: self.appleMusic)
    var latestPlayerRecords: [String: PlayerTrackRecord] = [:]
    var multiPlayerStabilizationWorkItem: DispatchWorkItem?
    static let multiPlayerStabilizationDelay: TimeInterval = 1.0
    let arbitrationTracker = MultiPlayerArbitrationTracker()
    var resolvedPlaybackStatuses: [String: PlayerPlaybackStatus] = [:]
    var arbitrationEvaluatedAt: Date?
    var arbitrationEvaluatedOutputPIDs: Set<pid_t> = []
    var arbitrationEvaluatedDeviceID: AudioObjectID?
    var arbitrationStartedOutputSnapshot: PlaybackOutputSnapshot?
    var isArbitrationPending: Bool = false
    var arbitrationConfirmedSinglePlayer: String?
    var confirmedPlayerTrackIdentifiers: [String: String] = [:]
    let writeConfirmationCoordinator = PlaybackWriteConfirmationCoordinator()
    private var hasStarted = false
    let appleMusicAtmosProbeQueue = DispatchQueue(
        label: "com.biking.RateSync.apple-music-atmos-probe",
        qos: .userInitiated
    )

    private var cancellables = Set<AnyCancellable>()
    private var timerCancellable: AnyCancellable?
    private var pollCancellable: AnyCancellable?
    
    let processQueue = DispatchQueue(label: "processQueue", qos: .userInitiated)
    let dacWriteQueue = DispatchQueue(label: "com.biking.RateSync.dac-write", qos: .userInitiated)
    let dacPlayback = DACPlaybackWorker()
    var authorizingDACProbe: DACPlaybackSession?
    var dacTerminationCompletion: (() -> Void)?
    var dacSwitch: DACSwitchOperation?
    var dacHistory = DACSwitchHistory<MediaTrack>()
    var lastDACPauseGeneration: UInt64?
    var dacArbitrationCutoff: UInt64?
    
    var previousSampleRate: Float64?
    var previousBitDepth: Int?
    var currentTrackStartedAt: Date?
    var currentTrackRequeryStartedAt: Date?
    var lastTrackChangeDate: Date?
    /// Distinguishes a replay/resume of identical MediaRemote metadata from
    /// callbacks belonging to the previous playback generation.
    var currentTrackGeneration: UInt64 = 0
    var appleMusicState = AppleMusicSessionState()
    struct ConfirmedPlayerSourceFormat {
        let track: MediaTrack
        let sampleRate: Float64
        let bitDepth: Int?
        let sourceSampleRate: Float64?
        let sourceBitDepth: Int?
        let deviceUID: String?
        let lastTrackChangeDate: Date?
        let trackStartedAt: Date?
        let confirmedAt: Date
    }
    // Stability confirmation for post-window rate changes (see applyStats).
    var pendingCandidate: RateGateDecisionPolicy.CandidateTracking?

    /// How long a parsed OSLog result may be reused before the archive is
    /// queried again. One query costs ~0.70 s of blocking work (measured on
    /// this machine, and independent of the window size: 5 s, 15 s and 60 s
    /// all measured ~0.70 s), and the gate re-evaluates every 0.5 s, so a
    /// single track change would otherwise pay for a dozen identical
    /// queries. The TTL is short enough that a genuinely new log line - a
    /// mid-track format change creates a new AudioQueue and therefore a new
    /// line - is still picked up on the next poll.
    static let logStatsTTL: TimeInterval = 1.5
    /// Shorter negative cache for empty scans: coalesces back-to-back calls
    /// within 250 ms without blocking the 500 ms retry interval.
    static let emptyLogStatsTTL: TimeInterval = 0.25
    let logStatsCacheLock = NSLock()
    private var logStatsCacheEpoch: UInt64 = 0
    /// Caches parsed OSLog stats keyed by `(process, generation, since)`.
    /// Protected by `logStatsCacheLock` so both `processQueue` and
    /// `appleMusicAtmosProbeQueue` share results without duplicate scans.
    var logStatsCache: [String : (stats: [CMPlayerStats], at: Date)] = [:]

    func clearLogStatsCache() {
        logStatsCacheLock.withLock {
            logStatsCacheEpoch &+= 1
            logStatsCache.removeAll()
        }
    }

    func fetchCachedLogStats(
        key: String,
        generation: UInt64,
        ttl: TimeInterval = OutputDevices.logStatsTTL,
        emptyTTL: TimeInterval = OutputDevices.emptyLogStatsTTL,
        fetch: () -> [CMPlayerStats]
    ) -> [CMPlayerStats] {
        let now = Date()
        let (epochBefore, cachedStats): (UInt64, [CMPlayerStats]?) = logStatsCacheLock.withLock {
            LogStatsCachePolicy.prune(&logStatsCache, currentGeneration: generation, now: now, ttl: ttl)
            if let cached = logStatsCache[key],
               now.timeIntervalSince(cached.at) < (cached.stats.isEmpty ? emptyTTL : ttl) {
                return (logStatsCacheEpoch, cached.stats)
            }
            return (logStatsCacheEpoch, nil)
        }
        if let cachedStats {
            RateSyncLog.switching.info("[LogCache] hit key=\(key, privacy: .public) (\(cachedStats.count) stats)")
            return cachedStats
        }

        let stats = fetch()
        let storedAt = Date()
        logStatsCacheLock.withLock {
            if logStatsCacheEpoch == epochBefore { logStatsCache[key] = (stats, storedAt) }
        }
        return stats
    }

    /// Bounded MediaRemote and OSLog format probe budget for the active
    /// non-Apple-Music track or resume window. Prevents repeated 1.0 s timeouts
    /// and unbounded OSLog queries while keeping probing re-enabled on track
    /// changes, playback resume, and valid bit-depth-only reports.
    var formatProbeBudget = FormatProbeBudget()
    var cachedMediaRemoteSampleRate: Double?
    var cachedBitDepthEvidence: TrackFormatResolutionPolicy.BitDepthEvidence?
    var cogFormatProbeGeneration: UInt64?
    static let cogFormatProbeRetryDelays: [TimeInterval] = [0.25, 0.75]

    func resetNonAppleMusicProbeWindow() {
        formatProbeBudget.resetForNewWindow()
        cachedMediaRemoteSampleRate = nil
        cachedBitDepthEvidence = nil
    }
    var trackFormatCache = TrackFormatCache<MediaTrack>()
    var confirmedPlayerFormats = [String: ConfirmedPlayerSourceFormat]()
    var lastTrackChangeDatesByPlayer = [String: Date]()
    var trackStartedAtByPlayer = [String: Date]()
    var currentTrackAudioQueueLogDateByPlayer = [String: Date]()
    var previousTrackAudioQueueLogDateByPlayer = [String: Date]()
    var previousTrackStartedAtByPlayer = [String: Date]()
    var previousTrack: MediaTrack?
    var currentTrack: MediaTrack?
    private var pendingNowPlayingClear: DispatchWorkItem?
    private static let nowPlayingClearGracePeriod: TimeInterval = 1.5
    
    var timerCalls = 0
    
    init(
        audioProcessMonitor: AudioProcessMonitoring = CoreAudioProcessMonitor(),
        signalProbe: SignalActivityProbing = ProcessTapSignalProbe(),
        startImmediately: Bool = true
    ) {
        self.audioProcessMonitor = audioProcessMonitor
        self.signalProbe = signalProbe
        self.coreAudioController = CoreAudioDeviceController(processQueue: processQueue, dacWriteQueue: dacWriteQueue)
        self.outputDevices = coreAudioController.allOutputDevices
        self.defaultOutputDevice = coreAudioController.defaultOutputDevice
        self.activeDefaultOutputDevice = defaultOutputDevice
        self.activeSelectedOutputDevice = selectedOutputDevice
        self.isBitDepthDetectionEnabledOnProcessQueue = enableBitDepthDetection
        if startImmediately { start() }
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true

        // Order orphaned mute restoration before any track/route monitoring.
        dacPlayback.restorePending()
        restoreSelectedDevice()
        activeSelectedOutputDevice = selectedOutputDevice
        processQueue.async { [weak self] in self?.refreshCurrentOutputFormat() }

        audioProcessMonitor.onProcessActivityChanged = { [weak self] in
            self?.evaluateMultiPlayerActivity(fromProcessActivityChanged: true)
        }
        audioProcessMonitor.startMonitoring()

        coreAudioController.observeDeviceEvents(
            onDeviceListChanged: { [weak self] devices in
                guard let self else { return }
                self.outputDevices = devices
                let reconciliation = OutputDeviceSelectionPolicy.reconcile(
                    savedDeviceUID: Defaults.shared.selectedDeviceUID,
                    currentSelectedID: self.selectedOutputDevice?.id,
                    availableDevices: devices.map { .init(id: $0.id, uid: $0.uid) }
                )
                if reconciliation.didChange {
                    self.selectedOutputDevice = reconciliation.selectedDeviceID.flatMap { id in devices.first(where: { $0.id == id }) }
                }
            },
            onDefaultDeviceChanged: { [weak self] newDefault in
                guard let self else { return }
                self.defaultOutputDevice = newDefault
                self.outputDeviceDidChange(updatedDefaultDevice: newDefault)
            },
            onDeviceRateOrStreamChanged: { [weak self] _, deviceUID in
                guard let self, deviceUID == self.controlledOutputDevice?.uid else { return }
                self.refreshCurrentOutputFormat()
            }
        )

        $selectedOutputDevice.dropFirst()
            .sink { [weak self] in self?.outputDeviceDidChange(updatedSelectedDevice: $0) }
            .store(in: &cancellables)

        bindPreference(Defaults.shared.$userPreferBitDepthDetection, mirrorKeyPath: \.isBitDepthDetectionEnabledOnProcessQueue, mainKeyPath: \.enableBitDepthDetection)
        bindPreference(Defaults.shared.$userPreferSampleRateMultiples, mirrorKeyPath: \.isSampleRateMultiplesPreferredOnProcessQueue)
        bindPreference(Defaults.shared.$autoEQEnabled, mirrorKeyPath: \.isAutoEQEnabledOnProcessQueue)
        bindPreference(Defaults.shared.$pauseBeforeSampleRateSwitch, mirrorKeyPath: \.isPauseBeforeSwitchEnabledOnProcessQueue)
        bindPreference(Defaults.shared.$dacSettleDelay, mirrorKeyPath: \.dacSettleDelayOnProcessQueue)
        bindPreference(Defaults.shared.$enableProcessTapConflictProbe, mirrorKeyPath: \.isProcessTapConflictProbeEnabledOnProcessQueue) { outputDevices, isEnabled in
            if !isEnabled { outputDevices.signalProbe.invalidate(deviceID: nil) }
        }

        pollCancellable = Timer.publish(every: 3, on: .main, in: .default)
            .autoconnect()
            .sink { [weak self] _ in self?.schedulePollingCheckForCurrentTrack() }
    }

    private func bindPreference<Value: Equatable, P: Publisher>(
        _ publisher: P,
        mirrorKeyPath: ReferenceWritableKeyPath<OutputDevices, Value>,
        mainKeyPath: ReferenceWritableKeyPath<OutputDevices, Value>? = nil,
        processQueueUpdate: ((OutputDevices, Value) -> Void)? = nil
    ) where P.Output == Value, P.Failure == Never {
        publisher.sink { [weak self] newValue in
            guard let self else { return }
            if let mainKeyPath { self.publishOnMain(mainKeyPath, newValue) }
            self.processQueue.async { [weak self] in
                guard let self else { return }
                self[keyPath: mirrorKeyPath] = newValue
                processQueueUpdate?(self, newValue)
            }
        }.store(in: &cancellables)
    }

    private func restoreSelectedDevice() {
        guard let uid = Defaults.shared.selectedDeviceUID else { return }
        guard let device = outputDevices.first(where: { $0.uid == uid }) else {
            RateSyncLog.switching.info("[Restore] saved device \(uid, privacy: .public) currently absent, using default until reconnected")
            return
        }
        selectedOutputDevice = device
        RateSyncLog.switching.info("[Restore] restored selected device \(device.name, privacy: .public)")
    }

    deinit {
        cancellables.removeAll()
        timerCancellable?.cancel()
        pollCancellable?.cancel()
        appleMusicState.cancelTimersAndInvalidateQuery()
        signalProbe.invalidate(deviceID: nil)
        if hasStarted { audioProcessMonitor.stopMonitoring() }
    }

    func renewTimer() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.timerCalls = 0
            guard self.timerCancellable == nil else { return }
            self.timerCancellable = Timer.publish(every: 2, on: .main, in: .default)
                .autoconnect()
                .sink { [weak self] _ in
                    guard let self else { return }
                    self.timerCalls += 1
                    if self.timerCalls >= 5 {
                        self.cancelRetryTimerOnMain()
                    } else {
                        self.scheduleSwitchForCurrentTrack()
                    }
                }
        }
    }

    func cancelRetryTimer() {
        DispatchQueue.main.async { [weak self] in self?.cancelRetryTimerOnMain() }
    }

    private func cancelRetryTimerOnMain() {
        timerCalls = 0
        timerCancellable?.cancel()
        timerCancellable = nil
    }
    

    static func resolveBundleIdentifier(track: MediaTrack?) -> String? {
        if let bundleID = track?.bundleIdentifier { return bundleID }
        guard let pid = track?.pid, pid > 0 else { return nil }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    }

    static func resolveProcessName(track: MediaTrack?) -> String? {
        if let pid = track?.pid, pid > 0,
           let url = NSRunningApplication(processIdentifier: pid)?.executableURL {
            return url.lastPathComponent
        }
        return resolveBundleIdentifier(track: track).flatMap { PlayerProfile.profile(for: $0)?.processName }
    }

    var isAppleMusicSource: Bool {
        Self.resolveBundleIdentifier(track: currentTrack) == PlayerProfile.appleMusic.bundleIdentifier
    }

    func shouldPollCurrentTrack(_ track: MediaTrack, on device: AudioDevice?, treatingNotPlayingAsWaiting: Bool = false) -> Bool {
        let effectiveState = (treatingNotPlayingAsWaiting && appleMusicState.sampleRateState == .notPlaying)
            ? .waiting : appleMusicState.sampleRateState
        return SteadyStatePollingPolicy.shouldPollTrack(
            hasCurrentTrack: true,
            isTrackLocked: isTrackLockedOnDevice(track, device: device),
            isDeviceMatched: isCurrentDeviceMatched(for: track, device: device),
            hasPendingCandidate: pendingCandidate != nil,
            appleMusicState: effectiveState,
            trackStartedAt: currentTrackRequeryStartedAt ?? currentTrackStartedAt,
            now: Date(),
            isPlaybackPaused: !isAppleMusicSource && formatProbeBudget.isPaused
        )
    }

    func updateWidgetNowPlayingIfNeeded(_ trackInfo: TrackInfo, eventDate: Date?, reason: String, force: Bool = false) {
        let payload = trackInfo.payload
        let shared = RateSyncWidgetConfiguration.loadNowPlayingTrack()
        let decision = RateSyncWidgetConfiguration.resolvedTrackUpdate(
            existing: shared,
            incomingTitle: payload.title,
            incomingArtist: payload.artist,
            incomingAlbum: payload.album,
            incomingArtworkBase64: payload.artworkDataBase64,
            force: force
        )
        guard decision.shouldPersist else { return }
        RateSyncWidgetConfiguration.saveNowPlayingTrack(
            title: payload.title, artist: payload.artist, album: payload.album,
            artworkDataBase64: decision.artworkBase64, updatedAt: eventDate ?? Date()
        )
        reloadWidgetTimeline(reason: reason)
    }

    func recordConfirmedPlayerFormat(
        bundleIdentifier: String, sampleRate: Double, bitDepth: Int?,
        trackIdentifier: String? = nil, track: MediaTrack? = nil,
        sourceSampleRate: Float64? = nil, sourceBitDepth: Int? = nil, deviceUID: String? = nil
    ) {
        guard let targetTrack = track ?? currentTrack else { return }
        if let trackIdentifier { confirmedPlayerTrackIdentifiers[bundleIdentifier] = trackIdentifier }
        confirmedPlayerFormats[bundleIdentifier] = ConfirmedPlayerSourceFormat(
            track: targetTrack, sampleRate: sampleRate, bitDepth: bitDepth,
            sourceSampleRate: sourceSampleRate ?? sampleRate, sourceBitDepth: sourceBitDepth, deviceUID: deviceUID,
            lastTrackChangeDate: lastTrackChangeDatesByPlayer[bundleIdentifier] ?? lastTrackChangeDate,
            trackStartedAt: trackStartedAtByPlayer[bundleIdentifier] ?? currentTrackStartedAt,
            confirmedAt: Date()
        )
    }

    func isExpectedTrackCurrent(_ expectedTrack: MediaTrack?, generation: UInt64? = nil) -> Bool {
        if let expectedTrack, currentTrack != expectedTrack { return false }
        if let generation, !TrackRequestPolicy.isCurrent(expectedGeneration: generation, currentGeneration: currentTrackGeneration) {
            return false
        }
        return true
    }

    func isPlaybackEvaluationCurrent(processes: [AudioProcessSnapshot], deviceID: AudioObjectID) -> Bool {
        arbitrationEvaluatedDeviceID == deviceID && PlaybackWriteAuthorityPolicy.isEvaluationCurrent(
            evaluatedAt: arbitrationEvaluatedAt, evaluatedOutputPIDs: arbitrationEvaluatedOutputPIDs,
            activeOutputPIDs: PlaybackWriteAuthorityPolicy.activeOutputPIDs(in: processes, on: deviceID), now: Date()
        )
    }

    func canWriteFormatForPlayer(
        _ bundleID: String, activePlayers: Set<String>, processes: [AudioProcessSnapshot], deviceID: AudioObjectID
    ) -> Bool {
        isPlaybackEvaluationCurrent(processes: processes, deviceID: deviceID) && PlaybackWriteAuthorityPolicy.canWrite(
            targetBundleIdentifier: bundleID, activePlayers: activePlayers,
            evaluatedPlayers: arbitrationTracker.lastKnownActivePlayers,
            confirmedSinglePlayer: arbitrationConfirmedSinglePlayer,
            isArbitrationPending: isArbitrationPending,
            playbackStatus: resolvedPlaybackStatuses[bundleID] ?? .unknown
        )
    }

    func invalidatePendingFormatWrites(reason: String) {
        cancelRetryTimer()
        coreAudioController.cancelPendingDirectWrite()
        currentTrackGeneration &+= 1
        pendingCandidate = nil
        writeConfirmationCoordinator.invalidate()
        RateSyncLog.switching.info("[PlaybackAuthority] invalidated pending format writes: \(reason, privacy: .public)")
    }

    private func scheduleSwitchForCurrentTrack() {
        processQueue.async { [weak self] in
            guard let self, let currentTrack = self.currentTrack,
                  let activeDeviceID = self.controlledOutputDevice?.id,
                  let trackBundleID = Self.resolveBundleIdentifier(track: currentTrack) else { return }
            let processes = self.audioProcessMonitor.currentAudioProcesses()
            let activePlayers = MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(
                processes: processes, controlledDeviceID: activeDeviceID
            )
            guard activePlayers.contains(trackBundleID),
                  self.canWriteFormatForPlayer(trackBundleID, activePlayers: activePlayers, processes: processes, deviceID: activeDeviceID),
                  self.isAppleMusicSource || !self.formatProbeBudget.isPaused else { return }
            self.switchLatestSampleRate(for: currentTrack)
        }
    }

    private func schedulePollingCheckForCurrentTrack() {
        processQueue.async { [weak self] in
            guard let self, let activeDevice = self.controlledOutputDevice else { return }
            let activeDeviceID = activeDevice.id
            let processes = self.audioProcessMonitor.currentAudioProcesses()
            let activePlayers = MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(
                processes: processes, controlledDeviceID: activeDeviceID
            )
            let activeOutputPIDs = PlaybackWriteAuthorityPolicy.activeOutputPIDs(in: processes, on: activeDeviceID)
            if let currentTrack = self.currentTrack,
               let trackBundleID = Self.resolveBundleIdentifier(track: currentTrack),
               !self.isArbitrationPending, !self.isMultiPlayerConflictActiveOnProcessQueue,
               activePlayers == self.arbitrationTracker.lastKnownActivePlayers,
               activeOutputPIDs == self.arbitrationEvaluatedOutputPIDs,
               self.arbitrationEvaluatedDeviceID == activeDeviceID,
               self.arbitrationConfirmedSinglePlayer == trackBundleID,
               self.resolvedPlaybackStatuses[trackBundleID] == .playing,
               !activePlayers.contains(where: { (self.resolvedPlaybackStatuses[$0] ?? .unknown) == .unknown }),
               self.isTrackLockedOnDevice(currentTrack, device: activeDevice),
               self.isCurrentDeviceMatched(for: currentTrack, device: activeDevice),
               !self.shouldPollCurrentTrack(currentTrack, on: activeDevice) {
                return
            }
            if PlaybackWriteAuthorityPolicy.needsPollingQuery(
                activePlayers: activePlayers, evaluatedPlayers: self.arbitrationTracker.lastKnownActivePlayers,
                statuses: self.resolvedPlaybackStatuses, isPending: self.isArbitrationPending,
                isEvaluationCurrent: self.isPlaybackEvaluationCurrent(processes: processes, deviceID: activeDeviceID)
            ) {
                self.evaluateMultiPlayerActivityInternal(
                    controlledDeviceID: activeDeviceID, processes: processes, activeOutputPlayers: activePlayers,
                    requiresLiveEvidence: true, fromSteadyStatePolling: true
                )
                return
            }
            guard let currentTrack = self.currentTrack,
                  let trackBundleID = Self.resolveBundleIdentifier(track: currentTrack),
                  self.canWriteFormatForPlayer(trackBundleID, activePlayers: activePlayers, processes: processes, deviceID: activeDeviceID),
                  self.shouldPollCurrentTrack(currentTrack, on: activeDevice) else { return }
            self.switchLatestSampleRate(for: currentTrack)
        }
    }
    
    
    func switchLatestSampleRate(for expectedTrack: MediaTrack? = nil, recursion: Bool = false, generation: UInt64? = nil) {
        guard dacSwitch == nil, !coreAudioController.isDirectWritePending else { return }
        let requestGeneration = generation ?? currentTrackGeneration
        let requestTrack = expectedTrack ?? currentTrack
        guard isExpectedTrackCurrent(requestTrack, generation: requestGeneration) else {
            RateSyncLog.switching.info("stale switch task for previous track, skip")
            return
        }
        guard !isMultiPlayerConflictActiveOnProcessQueue, !arbitrationTracker.isStabilizationScheduled else {
            RateSyncLog.switching.info("[MultiPlayer] active conflict or stabilization scheduled, skipping switchLatestSampleRate")
            return
        }
        guard let requestTrack else { return }

        if isAppleMusicSource {
            scheduleAppleMusicAtmosProbeIfNeeded(expectedTrack: requestTrack, generation: requestGeneration)
            if let atmosphere = activePriorityAppleMusicFormat(for: requestTrack),
               AppleMusicFormatPolicy.canOverrideConfirmedTrackRate(
                formatEvidence: atmosphere, expectedTrackID: requestTrack.id,
                expectedTrackTitle: requestTrack.title, trackStartedAt: currentTrackStartedAt
               ) {
                applyStats([atmosphere], source: .appleMusicFormatLog, expectedTrack: requestTrack, generation: requestGeneration, recursion: recursion)
                return
            }
            resolveAppleMusicCurrentTrackSampleRate(expectedTrack: requestTrack, generation: requestGeneration, recursion: recursion)
            return
        }

        let bundleID = Self.resolveBundleIdentifier(track: requestTrack)
        if let profile = PlayerProfile.profile(for: bundleID), profile.formatDetection == .cogHTTP {
            probeCogFormat(expectedTrack: requestTrack, generation: requestGeneration)
            return
        }
        if let profile = PlayerProfile.profile(for: bundleID), profile.formatDetection == .audioQueueLogs {
            RateSyncLog.switching.info("[FastPath] \(profile.bundleIdentifier, privacy: .public) -> direct AudioQueue chain")
            runLogChain(expectedTrack: requestTrack, generation: requestGeneration, recursion: recursion)
            return
        }
        guard formatProbeBudget.shouldProbeMediaRemote(now: Date()) else {
            if let bundleID, formatProbeBudget.mediaRemoteMisses >= FormatProbeBudget.maxMediaRemoteMissesPerWindow {
                RateSyncLog.switching.info("[MRProbe] skipping probe for \(bundleID, privacy: .public) in current window after \(self.formatProbeBudget.mediaRemoteMisses) misses")
            }
            runLogChain(probeSampleRate: cachedMediaRemoteSampleRate, probeBitDepth: nil, expectedTrack: requestTrack, generation: requestGeneration, recursion: recursion)
            return
        }
        MediaRemoteSampleRateProbe.fetchAudioFormat(expectedPID: requestTrack.pid, expectedBundleIdentifier: bundleID) { [weak self] sampleRate, reportedBitDepth in
            self?.processQueue.async {
                guard let self else { return }
                guard self.isExpectedTrackCurrent(requestTrack, generation: requestGeneration) else {
                    RateSyncLog.switching.info("stale switch task after probe, skip")
                    return
                }
                let now = Date()
                let validRate = TrackFormatResolutionPolicy.validSampleRate(sampleRate)
                let validDepth = TrackFormatResolutionPolicy.validBitDepth(reportedBitDepth)
                if let validRate { self.cachedMediaRemoteSampleRate = validRate }
                self.recordMediaRemoteBitDepthEvidence(validDepth, at: now)
                self.formatProbeBudget.recordMediaRemoteAttempt(hasSampleRate: validRate != nil, hasBitDepth: validDepth != nil, now: now)
                self.applyMediaRemoteProbe(sampleRate: validRate, reportedBitDepth: validDepth, expectedTrack: requestTrack, generation: requestGeneration, recursion: recursion)
            }
        }
    }

    private func probeCogFormat(expectedTrack: MediaTrack, generation: UInt64) {
        guard cogFormatProbeGeneration != generation else { return }
        cogFormatProbeGeneration = generation
        attemptCogFormatProbe(expectedTrack: expectedTrack, generation: generation, retryAttempt: 0)
    }

    private func attemptCogFormatProbe(expectedTrack: MediaTrack, generation: UInt64, retryAttempt: Int) {
        guard isExpectedTrackCurrent(expectedTrack, generation: generation) else {
            if cogFormatProbeGeneration == generation { cogFormatProbeGeneration = nil }
            return
        }
        guard dacSwitch == nil, !coreAudioController.isDirectWritePending else {
            if cogFormatProbeGeneration == generation { cogFormatProbeGeneration = nil }
            return
        }

        CogFormatProbe.fetch { [weak self] format in
            guard let self else { return }
            self.processQueue.async { [self] in
                guard self.isExpectedTrackCurrent(expectedTrack, generation: generation),
                      self.cogFormatProbeGeneration == generation else { return }

                guard let format else {
                    let delays = Self.cogFormatProbeRetryDelays
                    guard retryAttempt < delays.count else {
                        self.cogFormatProbeGeneration = nil
                        return
                    }
                    self.processQueue.asyncAfter(deadline: .now() + delays[retryAttempt]) { [weak self] in
                        self?.attemptCogFormatProbe(
                            expectedTrack: expectedTrack, generation: generation, retryAttempt: retryAttempt + 1
                        )
                    }
                    return
                }

                self.cogFormatProbeGeneration = nil
                guard let sampleRate = TrackFormatResolutionPolicy.validSampleRate(format.sampleRate) else { return }
                let bitDepth = TrackFormatResolutionPolicy.validBitDepth(format.bitDepth)
                self.applyStats(
                    [CMPlayerStats(sampleRate: sampleRate, bitDepth: bitDepth, date: Date())],
                    source: .mediaRemoteProbe, expectedTrack: expectedTrack,
                    generation: generation, recursion: retryAttempt > 0
                )
            }
        }
    }

    func reloadWidgetTimeline(reason: String, reloadAll: Bool = false) {
        let reload = {
            RateSyncLog.switching.info("[Widget] reload: \(reason, privacy: .public)")
            WidgetCenter.shared.reloadTimelines(ofKind: RateSyncWidgetConfiguration.widgetKind)
            if reloadAll { WidgetCenter.shared.reloadAllTimelines() }
        }
        if Thread.isMainThread { reload() } else { DispatchQueue.main.async(execute: reload) }
    }

    func refreshWidgetTimelineOnLaunch() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            RateSyncWidgetConfiguration.migrateLegacyState()
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
            process.arguments = ["-TERM", RateSyncWidgetConfiguration.widgetExecutableName]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                process.waitUntilExit()
                RateSyncLog.switching.info("[Widget] stale host cleanup exited with status \(process.terminationStatus, privacy: .public)")
            } catch {
                RateSyncLog.switching.error("[Widget] stale host cleanup failed: \(error.localizedDescription, privacy: .public)")
            }

            for (attempt, delay) in RateSyncWidgetConfiguration.launchRefreshDelays.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.reloadWidgetTimeline(
                        reason: attempt == 0 ? "app launched" : "app launch retry \(attempt)",
                        reloadAll: attempt == 0
                    )
                }
            }
        }
    }

    var formattedSampleRate: String? {
        guard let currentSampleRate else { return nil }
        if let bitDepth = currentBitDepth, enableBitDepthDetection {
            return String(format: "%.1f kHz / %d bit", currentSampleRate, bitDepth)
        }
        return String(format: "%.1f kHz", currentSampleRate)
    }

    func reevaluateNowPlaying() {
        MediaRemoteSampleRateProbe.fetchLiveNowPlayingInfo { [weak self] trackInfo in
            guard let self, let trackInfo else {
                RateSyncLog.switching.info("[Reevaluate] now playing snapshot unavailable, preserving current widget track")
                return
            }
            self.processQueue.async {
                guard let bundleID = trackInfo.payload.bundleIdentifier,
                      PlayerProfile.registeredBundleIdentifiers.contains(bundleID) else {
                    RateSyncLog.switching.info("[Reevaluate] \(trackInfo.payload.bundleIdentifier ?? "?") is not a registered player, preserve target metadata")
                    return
                }
                RateSyncLog.switching.info("[Reevaluate] re-evaluating switch for \(bundleID)")
                self.playerTrackInfoDidChange(trackInfo, bundleIdentifier: bundleID, eventDate: nil)
            }
        }
    }

    func bitDepthPreferenceDidChange(isEnabled: Bool) {
        processQueue.async { [weak self] in
            guard let self else { return }
            self.isBitDepthDetectionEnabledOnProcessQueue = isEnabled
            guard isEnabled, let track = self.currentTrack else { return }
            self.trackFormatCache.remove(track)
            self.resetNonAppleMusicProbeWindow()
            self.previousSampleRate = nil
            self.previousBitDepth = nil
            self.pendingCandidate = nil
            self.renewTimer()
            self.switchLatestSampleRate(for: track)
        }
    }

    func resetTrackWindow(
        trackStartedAt: Date?,
        resetAppleMusic: Bool = true,
        clearTrackIdentifiers: Bool = false,
        updatePlayerMaps: Bool = false,
        renewRetryTimer: Bool = true
    ) {
        coreAudioController.cancelPendingDirectWrite()
        currentTrackGeneration &+= 1
        pendingCandidate = nil
        resetNonAppleMusicProbeWindow()
        clearLogStatsCache()
        currentTrackStartedAt = trackStartedAt
        currentTrackRequeryStartedAt = trackStartedAt
        lastTrackChangeDate = trackStartedAt?.addingTimeInterval(-0.5)
        if updatePlayerMaps, let trackStartedAt, let bundleID = Self.resolveBundleIdentifier(track: currentTrack) {
            trackStartedAtByPlayer[bundleID] = trackStartedAt
            lastTrackChangeDatesByPlayer[bundleID] = lastTrackChangeDate
            confirmedPlayerFormats.removeValue(forKey: bundleID)
            if clearTrackIdentifiers { confirmedPlayerTrackIdentifiers.removeValue(forKey: bundleID) }
        }
        if resetAppleMusic {
            appleMusic.invalidatePlaybackStateCache()
            appleMusicState.sampleRateState = (trackStartedAt != nil && isAppleMusicSource) ? .waiting : .inactive
            appleMusicState.waitStartedAt = (trackStartedAt != nil && isAppleMusicSource) ? trackStartedAt : nil
            appleMusicState.lastQueriedAt = nil
            appleMusicState.cancelTimersAndInvalidateQuery(resetAtmosLatches: true)
            appleMusicState.clearEvidence(clearRateBoundTrack: trackStartedAt == nil || isAppleMusicSource, minimumLogDate: .some(nil))
        }
        if renewRetryTimer { renewTimer() } else { cancelRetryTimer() }
    }

    func handleTrackDidChange(_ newTrack: TrackInfo, eventDate: Date?, hasResumedFromPause: Bool = false) {
        let incomingTrack = MediaTrack(trackInfo: newTrack)
        if consumesDACTrackEvent(incomingTrack, player: Self.resolveBundleIdentifier(track: incomingTrack), isPlaying: newTrack.payload.isPlaying) { return }
        if dacSwitch != nil { cancelDACSwitch() }
        pendingNowPlayingClear?.cancel()
        pendingNowPlayingClear = nil
        previousTrack = currentTrack
        currentTrack = incomingTrack
        let trackChanged = previousTrack != currentTrack
        updateWidgetNowPlayingIfNeeded(
            newTrack, eventDate: eventDate,
            reason: trackChanged ? "now playing track changed" : "now playing metadata updated", force: trackChanged
        )

        if trackChanged {
            if let currentTrack { trackFormatCache.remove(currentTrack) }
            if let previousTrack { trackFormatCache.remove(previousTrack) }
            let newTrackStartedAt = eventDate ?? Date()
            if let bundleID = Self.resolveBundleIdentifier(track: incomingTrack) {
                if let consumedDate = currentTrackAudioQueueLogDateByPlayer[bundleID] {
                    if let previousDate = previousTrackAudioQueueLogDateByPlayer[bundleID] {
                        previousTrackAudioQueueLogDateByPlayer[bundleID] = max(previousDate, consumedDate)
                    } else {
                        previousTrackAudioQueueLogDateByPlayer[bundleID] = consumedDate
                    }
                }
                currentTrackAudioQueueLogDateByPlayer.removeValue(forKey: bundleID)
                if let previousStartedAt = trackStartedAtByPlayer[bundleID], previousStartedAt < newTrackStartedAt {
                    if let existing = previousTrackStartedAtByPlayer[bundleID] {
                        previousTrackStartedAtByPlayer[bundleID] = max(existing, previousStartedAt)
                    } else {
                        previousTrackStartedAtByPlayer[bundleID] = previousStartedAt
                    }
                }
            }
            resetTrackWindow(trackStartedAt: newTrackStartedAt, clearTrackIdentifiers: true, updatePlayerMaps: true)
            scheduleAppleMusicEQUpdate()
        } else if isAppleMusicSource {
            appleMusic.invalidatePlaybackStateCache()
            if newTrack.payload.isPlaying == false {
                coreAudioController.cancelPendingDirectWrite()
                appleMusicState.sampleRateState = .notPlaying
                appleMusicState.waitStartedAt = nil
                appleMusicState.cancelTimersAndInvalidateQuery()
                currentTrackGeneration &+= 1
                pendingCandidate = nil
                return
            }
            let wasNotPlaying = appleMusicState.sampleRateState == .notPlaying
            appleMusicState.resumeRetryWorkItem?.cancel()
            appleMusicState.resumeRetryWorkItem = nil
            appleMusicState.resumeCheckAttempts = 0
            let eventTime = eventDate ?? Date()
            currentTrackRequeryStartedAt = eventTime
            if wasNotPlaying || hasResumedFromPause {
                coreAudioController.cancelPendingDirectWrite()
                currentTrackGeneration &+= 1
                currentTrackStartedAt = eventTime
                appleMusicState.beginWaiting(at: eventTime, resetQueryID: true, resetAtmosCompletion: true)
                if let currentTrack { trackFormatCache.remove(currentTrack) }
            } else {
                appleMusicState.beginWaiting(at: eventTime, resetQueryID: false, resetAtmosCompletion: true)
                if let currentTrack { trackFormatCache.removeConfirmedMatch(for: currentTrack) }
            }
            pendingCandidate = nil
            renewTimer()
        } else if newTrack.payload.isPlaying == false {
            coreAudioController.cancelPendingDirectWrite()
            formatProbeBudget.setPaused(true)
            currentTrackGeneration &+= 1
            pendingCandidate = nil
            return
        } else if formatProbeBudget.isPaused || hasResumedFromPause {
            resumeFormatProbing(at: eventDate ?? Date())
        }

        if trackChanged && !isAppleMusicSource && newTrack.payload.isPlaying == false {
            if !hasActiveCoreAudioOutput(for: incomingTrack, on: controlledOutputDevice) {
                formatProbeBudget.setPaused(true)
                return
            }
            RateSyncLog.switching.info("[Probe] ignoring transient paused track transition while CoreAudio output remains active")
        }
        if !isMultiPlayerConflictActiveOnProcessQueue {
            switchLatestSampleRate(for: incomingTrack, generation: currentTrackGeneration)
        }
    }

    func hasActiveCoreAudioOutput(
        for track: MediaTrack,
        on device: AudioDevice?,
        in processes: [AudioProcessSnapshot]? = nil
    ) -> Bool {
        ActiveCoreAudioOutputPolicy.hasActiveOutput(
            in: processes ?? audioProcessMonitor.currentAudioProcesses(),
            on: device?.id,
            pid: track.pid,
            bundleIdentifier: Self.resolveBundleIdentifier(track: track)
        )
    }

    func resumeFormatProbing(at resumedAt: Date) {
        guard let track = currentTrack else { return }
        trackFormatCache.remove(track)
        resetTrackWindow(trackStartedAt: resumedAt, resetAppleMusic: false, updatePlayerMaps: true)
    }

    func clearNowPlayingTrack() {
        processQueue.async { [weak self] in self?.handleClearNowPlayingTrack() }
    }

    func handleClearNowPlayingTrack() {
        if let op = dacSwitch, op.state.ownsPause {
            op.deferredNowPlayingClear = true
            return
        }
        cancelDACSwitch()
        signalProbe.invalidate(deviceID: nil)
        pendingNowPlayingClear?.cancel()
        pendingNowPlayingClear = nil
        currentTrack = nil
        previousTrack = nil
        trackFormatCache.removeAll()
        confirmedPlayerTrackIdentifiers.removeAll()
        resetTrackWindow(trackStartedAt: nil, renewRetryTimer: false)
        cancelArbitrationStabilization(reason: "clear now playing")
        let clearWork = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingNowPlayingClear = nil
            RateSyncWidgetConfiguration.clearNowPlayingTrack()
            self.reloadWidgetTimeline(reason: "now playing stopped")
        }
        pendingNowPlayingClear = clearWork
        processQueue.asyncAfter(deadline: .now() + Self.nowPlayingClearGracePeriod, execute: clearWork)
        evaluateMultiPlayerActivity()
    }

}
