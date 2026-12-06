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
    var consecutiveOSLogFailures: Int = 0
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

    func setMultiPlayerConflictActive(_ active: Bool) {
        isMultiPlayerConflictActiveOnProcessQueue = active
        if Thread.isMainThread {
            if isMultiPlayerConflictActive != active {
                isMultiPlayerConflictActive = active
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isMultiPlayerConflictActive != active else { return }
                self.isMultiPlayerConflictActive = active
            }
        }
    }
    
    func applySystemAccessStatus(_ status: SystemAccessStatus) {
        let available = status.isOSLogAvailable
        syncOSLogAvailableOnMain(available)
        osLogAccessLock.withLock {
            isOSLogAvailableOnProcessQueue = available
            if available {
                consecutiveOSLogFailures = 0
            }
        }
        processQueue.async { [weak self] in
            guard let self else { return }
            self.osLogAccessLock.withLock {
                self.isOSLogAvailableOnProcessQueue = available
                if available {
                    self.consecutiveOSLogFailures = 0
                }
            }
        }
    }

    func syncOSLogAvailableOnMain(_ available: Bool) {
        if Thread.isMainThread {
            if isOSLogAvailable != available {
                isOSLogAvailable = available
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isOSLogAvailable != available else { return }
                self.isOSLogAvailable = available
            }
        }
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
    struct QueuedTrackEvent {
        let track: TrackInfo
        let eventDate: Date?
        var hasResumedFromPause: Bool = false
    }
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
    private let pendingTrackChangeCoalescer = PendingTrackEventCoalescer<QueuedTrackEvent>()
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
    static let emptyLogStatsTTL: TimeInterval = 0.45
    let logStatsCacheLock = NSLock()
    private var logStatsCacheEpoch: UInt64 = 0
    /// Caches parsed OSLog stats keyed by `(process, generation, since)`.
    /// Protected by `logStatsCacheLock` so both `processQueue` and
    /// `appleMusicAtmosProbeQueue` share results without duplicate scans.
    var logStatsCache: [String : (stats: [CMPlayerStats], at: Date)] = [:]

    func clearLogStatsCache() {
        logStatsCacheLock.lock()
        logStatsCacheEpoch &+= 1
        logStatsCache.removeAll()
        logStatsCacheLock.unlock()
    }

    func fetchCachedLogStats(
        key: String,
        generation: UInt64,
        ttl: TimeInterval = OutputDevices.logStatsTTL,
        emptyTTL: TimeInterval = OutputDevices.emptyLogStatsTTL,
        fetch: () -> [CMPlayerStats]
    ) -> [CMPlayerStats] {
        let now = Date()
        logStatsCacheLock.lock()
        let epochBefore = logStatsCacheEpoch
        LogStatsCachePolicy.prune(
            &logStatsCache,
            currentGeneration: generation,
            now: now,
            ttl: ttl
        )
        if let cached = logStatsCache[key] {
            let effectiveTTL = cached.stats.isEmpty ? emptyTTL : ttl
            if now.timeIntervalSince(cached.at) < effectiveTTL {
                logStatsCacheLock.unlock()
                RateSyncLog.switching.info("[LogCache] hit key=\(key, privacy: .public) (\(cached.stats.count) stats)")
                return cached.stats
            }
        }
        logStatsCacheLock.unlock()

        let stats = fetch()
        let storedAt = Date()
        logStatsCacheLock.lock()
        if logStatsCacheEpoch == epochBefore {
            logStatsCache[key] = (stats, storedAt)
        }
        logStatsCacheLock.unlock()
        return stats
    }

    /// Bounded MediaRemote and OSLog format probe budget for the active
    /// non-Apple-Music track or resume window. Prevents repeated 1.0 s timeouts
    /// and unbounded OSLog queries while keeping probing re-enabled on track
    /// changes, playback resume, and valid bit-depth-only reports.
    var formatProbeBudget = FormatProbeBudget()
    var cachedMediaRemoteSampleRate: Double?
    var cachedBitDepthEvidence: TrackFormatResolutionPolicy.BitDepthEvidence?

    func resetNonAppleMusicProbeWindow() {
        formatProbeBudget.resetForNewWindow()
        cachedMediaRemoteSampleRate = nil
        cachedBitDepthEvidence = nil
    }
    var trackFormatCache = TrackFormatCache<MediaTrack>()
    var confirmedPlayerFormats = [String: ConfirmedPlayerSourceFormat]()
    var lastTrackChangeDatesByPlayer = [String: Date]()
    var trackStartedAtByPlayer = [String: Date]()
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
        self.coreAudioController = CoreAudioDeviceController(
            processQueue: processQueue,
            dacWriteQueue: dacWriteQueue
        )
        self.outputDevices = self.coreAudioController.allOutputDevices
        self.defaultOutputDevice = self.coreAudioController.defaultOutputDevice
        self.activeDefaultOutputDevice = self.defaultOutputDevice
        self.activeSelectedOutputDevice = self.selectedOutputDevice
        self.isBitDepthDetectionEnabledOnProcessQueue = self.enableBitDepthDetection

        if startImmediately {
            start()
        }
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true

        // Order orphaned mute restoration before any track/route monitoring.
        dacPlayback.restorePending()
        // Restore the device the user picked in a previous session.
        // The UID is persisted but was never read back, so the selection
        // silently reverted to "Default Device" on every launch.
        self.restoreSelectedDevice()
        self.activeSelectedOutputDevice = self.selectedOutputDevice
        self.getDeviceSampleRate()

        audioProcessMonitor.onProcessActivityChanged = { [weak self] in
            self?.evaluateMultiPlayerActivity()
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
                    let nextDevice = reconciliation.selectedDeviceID.flatMap { id in
                        devices.first(where: { $0.id == id })
                    }
                    self.selectedOutputDevice = nextDevice
                }
            },
            onDefaultDeviceChanged: { [weak self] newDefault in
                guard let self else { return }
                self.defaultOutputDevice = newDefault
                self.outputDeviceDidChange(updatedDefaultDevice: newDefault)
            },
            onDeviceRateOrStreamChanged: { [weak self] _, deviceUID in
                guard let self,
                      let monitoredDevice = self.controlledOutputDevice,
                      deviceUID == monitoredDevice.uid else { return }
                self.refreshCurrentOutputFormat()
            }
        )

        $selectedOutputDevice.dropFirst()
            .sink { [weak self] newDevice in
                self?.outputDeviceDidChange(updatedSelectedDevice: newDevice)
            }
            .store(in: &cancellables)

        bindPreference(
            Defaults.shared.$userPreferBitDepthDetection,
            mirrorKeyPath: \.isBitDepthDetectionEnabledOnProcessQueue,
            mainThreadUpdate: { outputDevices, newValue in
                outputDevices.enableBitDepthDetection = newValue
            }
        )
        bindPreference(Defaults.shared.$userPreferSampleRateMultiples, mirrorKeyPath: \.isSampleRateMultiplesPreferredOnProcessQueue)
        bindPreference(Defaults.shared.$autoEQEnabled, mirrorKeyPath: \.isAutoEQEnabledOnProcessQueue)
        bindPreference(Defaults.shared.$pauseBeforeSampleRateSwitch, mirrorKeyPath: \.isPauseBeforeSwitchEnabledOnProcessQueue)
        bindPreference(Defaults.shared.$dacSettleDelay, mirrorKeyPath: \.dacSettleDelayOnProcessQueue)
        bindPreference(
            Defaults.shared.$enableProcessTapConflictProbe,
            mirrorKeyPath: \.isProcessTapConflictProbeEnabledOnProcessQueue,
            processQueueUpdate: { outputDevices, isEnabled in
                if !isEnabled {
                    outputDevices.signalProbe.invalidate(deviceID: nil)
                }
            }
        )

        startPolling()
    }

    private func bindPreference<Value, P: Publisher>(
        _ publisher: P,
        mirrorKeyPath: ReferenceWritableKeyPath<OutputDevices, Value>,
        mainThreadUpdate: ((OutputDevices, Value) -> Void)? = nil,
        processQueueUpdate: ((OutputDevices, Value) -> Void)? = nil
    ) where P.Output == Value, P.Failure == Never {
        publisher
            .sink { [weak self] newValue in
                guard let self else { return }
                if let mainThreadUpdate {
                    if Thread.isMainThread {
                        mainThreadUpdate(self, newValue)
                    } else {
                        DispatchQueue.main.async { [weak self] in
                            guard let self else { return }
                            mainThreadUpdate(self, newValue)
                        }
                    }
                }
                self.processQueue.async { [weak self] in
                    guard let self else { return }
                    self[keyPath: mirrorKeyPath] = newValue
                    processQueueUpdate?(self, newValue)
                }
            }
            .store(in: &cancellables)
    }

    /// Re-applies the persisted output device selection at launch.
    /// Falls back to "Default Device" when the saved device is gone
    /// (unplugged, renamed) or when none was ever chosen.
    private func restoreSelectedDevice() {
        guard let uid = Defaults.shared.selectedDeviceUID else { return }
        guard let device = self.outputDevices.first(where: { $0.uid == uid }) else {
            RateSyncLog.switching.info("[Restore] saved device \(uid, privacy: .public) no longer present, using default")
            Defaults.shared.selectedDeviceUID = nil
            return
        }
        self.selectedOutputDevice = device
        RateSyncLog.switching.info("[Restore] restored selected device \(device.name, privacy: .public)")
    }

    deinit {
        cancellables.removeAll()
        timerCancellable?.cancel()
        pollCancellable?.cancel()
        appleMusicState.cancelTimersAndInvalidateQuery()
        signalProbe.invalidate(deviceID: nil)
        if hasStarted {
            audioProcessMonitor.stopMonitoring()
        }
    }
    
    func renewTimer() {
        DispatchQueue.main.async { [weak self] in
            self?.renewTimerOnMain()
        }
    }

    func cancelRetryTimer() {
        DispatchQueue.main.async { [weak self] in
            self?.timerCalls = 0
            self?.timerCancellable?.cancel()
            self?.timerCancellable = nil
        }
    }

    private func renewTimerOnMain() {
        timerCalls = 0
        if timerCancellable != nil { return }
        timerCancellable = Timer
            .publish(every: 2, on: .main, in: .default)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self = self else { return }
                self.timerCalls += 1
                if self.timerCalls >= 5 {
                    self.timerCalls = 0
                    self.timerCancellable?.cancel()
                    self.timerCancellable = nil
                }
                else {
                    self.scheduleSwitchForCurrentTrack()
                }
            }
    }
    
    /// Always-on safety net alongside the event-driven path and the
    /// renewTimer retries: catches evaluations missed when no MediaRemote
    /// event fires (e.g. playback already running before launch). In steady
    /// state each tick hits the same-track lock in applyStats and skips cheaply.
    private func startPolling() {
        pollCancellable = Timer.publish(every: 3, on: .main, in: .default)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self else { return }
                self.schedulePollingCheckForCurrentTrack()
            }
    }
    

    /// Resolves the playing app's bundle identifier, falling back to the
    /// process identifier when the MediaRemote event did not carry one
    /// (the adapter's PID lookup can race and return no bundle id).
    static func resolveBundleIdentifier(track: MediaTrack?) -> String? {
        if let bundleID = track?.bundleIdentifier {
            return bundleID
        }
        guard let pid = track?.pid, pid > 0,
              let app = NSRunningApplication(processIdentifier: pid) else {
            return nil
        }
        return app.bundleIdentifier
    }

    /// Resolves the process name (executable basename) of the playing app.
    /// OSLog entries are filtered by this name (e.g. "Music",
    /// "NeteaseMusic", "Spotify").
    static func resolveProcessName(track: MediaTrack?) -> String? {
        if let pid = track?.pid, pid > 0,
           let url = NSRunningApplication(processIdentifier: pid)?.executableURL {
            return url.lastPathComponent
        }
        if let bundleID = resolveBundleIdentifier(track: track),
           let profile = PlayerProfile.profile(for: bundleID) {
            return profile.processName
        }
        return nil
    }

    /// AppleScript queries the Music app specifically, and the decoder log
    /// parsing targets the Music process (see Console.EntryType.coreAudio).
    /// Both are therefore only valid when the current track actually comes
    /// from Apple Music. For any other (or unknown) source they would apply
    /// Apple Music's sample rate to a track playing in a different app.
    var isAppleMusicSource: Bool {
        Self.resolveBundleIdentifier(track: currentTrack) == PlayerProfile.appleMusic.bundleIdentifier
    }

    func shouldPollCurrentTrack(
        _ track: MediaTrack,
        on device: AudioDevice?,
        treatingNotPlayingAsWaiting: Bool = false
    ) -> Bool {
        let effectiveAppleMusicState: AppleMusicSampleRateState
        if treatingNotPlayingAsWaiting, appleMusicState.sampleRateState == .notPlaying {
            effectiveAppleMusicState = .waiting
        } else {
            effectiveAppleMusicState = appleMusicState.sampleRateState
        }
        return SteadyStatePollingPolicy.shouldPollTrack(
            hasCurrentTrack: true,
            isTrackLocked: isTrackLockedOnDevice(track, device: device),
            isDeviceMatched: isCurrentDeviceMatched(for: track, device: device),
            hasPendingCandidate: pendingCandidate != nil,
            appleMusicState: effectiveAppleMusicState,
            trackStartedAt: currentTrackRequeryStartedAt ?? currentTrackStartedAt,
            now: Date(),
            isPlaybackPaused: !isAppleMusicSource && formatProbeBudget.isPaused
        )
    }

    func updateWidgetNowPlayingIfNeeded(
        _ trackInfo: TrackInfo,
        eventDate: Date?,
        reason: String,
        force: Bool = false
    ) {
        let incomingSanitizedArtwork = RateSyncWidgetConfiguration.sanitizedArtworkDataBase64(
            trackInfo.payload.artworkDataBase64
        )
        let sharedTrack = RateSyncWidgetConfiguration.loadNowPlayingTrack()
        let widgetMetadataChanged = sharedTrack?.title != trackInfo.payload.title
            || sharedTrack?.artist != trackInfo.payload.artist
            || !(sharedTrack?.matchesArtwork(base64: incomingSanitizedArtwork) ?? (incomingSanitizedArtwork == nil))
        guard force || widgetMetadataChanged else { return }

        RateSyncWidgetConfiguration.saveNowPlayingTrack(
            title: trackInfo.payload.title,
            artist: trackInfo.payload.artist,
            artworkDataBase64: trackInfo.payload.artworkDataBase64,
            updatedAt: eventDate ?? Date()
        )
        reloadWidgetTimeline(reason: reason)
    }

    func recordConfirmedPlayerFormat(
        bundleIdentifier: String,
        sampleRate: Double,
        bitDepth: Int?,
        trackIdentifier: String? = nil,
        track: MediaTrack? = nil,
        sourceSampleRate: Float64? = nil,
        sourceBitDepth: Int? = nil,
        deviceUID: String? = nil
    ) {
        guard let targetTrack = track ?? currentTrack else { return }
        if let trackIdentifier {
            confirmedPlayerTrackIdentifiers[bundleIdentifier] = trackIdentifier
        }
        confirmedPlayerFormats[bundleIdentifier] = ConfirmedPlayerSourceFormat(
            track: targetTrack,
            sampleRate: sampleRate,
            bitDepth: bitDepth,
            sourceSampleRate: sourceSampleRate ?? sampleRate,
            sourceBitDepth: sourceBitDepth,
            deviceUID: deviceUID,
            lastTrackChangeDate: lastTrackChangeDatesByPlayer[bundleIdentifier] ?? lastTrackChangeDate,
            trackStartedAt: trackStartedAtByPlayer[bundleIdentifier] ?? currentTrackStartedAt,
            confirmedAt: Date()
        )
    }

    func isExpectedTrackCurrent(_ expectedTrack: MediaTrack?, generation: UInt64? = nil) -> Bool {
        if let expectedTrack, currentTrack != expectedTrack {
            return false
        }
        if let generation,
           !TrackRequestPolicy.isCurrent(
            expectedGeneration: generation,
            currentGeneration: currentTrackGeneration
           ) {
            return false
        }
        return true
    }

    func isPlaybackEvaluationCurrent(processes: [AudioProcessSnapshot], deviceID: AudioObjectID) -> Bool {
        arbitrationEvaluatedDeviceID == deviceID && PlaybackWriteAuthorityPolicy.isEvaluationCurrent(
            evaluatedAt: arbitrationEvaluatedAt,
            evaluatedOutputPIDs: arbitrationEvaluatedOutputPIDs,
            activeOutputPIDs: PlaybackWriteAuthorityPolicy.activeOutputPIDs(in: processes, on: deviceID),
            now: Date()
        )
    }

    func canWriteFormatForPlayer(
        _ bundleID: String, activePlayers: Set<String>, processes: [AudioProcessSnapshot], deviceID: AudioObjectID
    ) -> Bool {
        isPlaybackEvaluationCurrent(processes: processes, deviceID: deviceID) && PlaybackWriteAuthorityPolicy.canWrite(
            targetBundleIdentifier: bundleID,
            activePlayers: activePlayers,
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
            guard let self else { return }
            guard let currentTrack = self.currentTrack else { return }
            let activeDevice = self.controlledOutputDevice
            guard let activeDeviceID = activeDevice?.id else { return }

            let processes = self.audioProcessMonitor.currentAudioProcesses()
            let activePlayers = MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(
                processes: processes,
                controlledDeviceID: activeDeviceID
            )
            guard let trackBundleID = Self.resolveBundleIdentifier(track: currentTrack),
                  activePlayers.contains(trackBundleID),
                  self.canWriteFormatForPlayer(
                    trackBundleID, activePlayers: activePlayers, processes: processes, deviceID: activeDeviceID
                  ) else {
                return
            }

            if !self.isAppleMusicSource && self.formatProbeBudget.isPaused {
                return
            }
            self.switchLatestSampleRate(for: currentTrack)
        }
    }

    private func schedulePollingCheckForCurrentTrack() {
        processQueue.async { [weak self] in
            guard let self else { return }
            let activeDevice = self.controlledOutputDevice
            guard let activeDeviceID = activeDevice?.id else { return }

            let processes = self.audioProcessMonitor.currentAudioProcesses()
            let activePlayers = MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(
                processes: processes,
                controlledDeviceID: activeDeviceID
            )
            let activeOutputPIDs = PlaybackWriteAuthorityPolicy.activeOutputPIDs(
                in: processes,
                on: activeDeviceID
            )
            if let currentTrack = self.currentTrack,
               let trackBundleID = Self.resolveBundleIdentifier(track: currentTrack),
               !self.isArbitrationPending,
               !self.isMultiPlayerConflictActiveOnProcessQueue,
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
                activePlayers: activePlayers,
                evaluatedPlayers: self.arbitrationTracker.lastKnownActivePlayers,
                statuses: self.resolvedPlaybackStatuses,
                isPending: self.isArbitrationPending,
                isEvaluationCurrent: self.isPlaybackEvaluationCurrent(processes: processes, deviceID: activeDeviceID)
            ) {
                self.evaluateMultiPlayerActivityInternal(
                    controlledDeviceID: activeDeviceID, processes: processes, activeOutputPlayers: activePlayers,
                    requiresLiveEvidence: true,
                    fromSteadyStatePolling: true
                )
                return
            }
            guard let currentTrack = self.currentTrack,
                  let trackBundleID = Self.resolveBundleIdentifier(track: currentTrack),
                  self.canWriteFormatForPlayer(
                    trackBundleID, activePlayers: activePlayers, processes: processes, deviceID: activeDeviceID
                  ),
                  self.shouldPollCurrentTrack(currentTrack, on: activeDevice) else {
                return
            }
            self.switchLatestSampleRate(for: currentTrack)
        }
    }
    
    
    func switchLatestSampleRate(
        for expectedTrack: MediaTrack? = nil,
        recursion: Bool = false,
        generation: UInt64? = nil
    ) {
        guard dacSwitch == nil, !coreAudioController.isDirectWritePending else { return }
        let requestGeneration = generation ?? currentTrackGeneration
        let requestTrack = expectedTrack ?? currentTrack
        // P1: stale-task guard. The switch task is queued on the serial processQueue
        // with a snapshot of the track it was scheduled for. If the track changed
        // before the task ran, discard it - otherwise its parsed sample rate (from
        // the newer track's log entries) could be applied to the older track.
        if !isExpectedTrackCurrent(requestTrack, generation: requestGeneration) {
            RateSyncLog.switching.info("stale switch task for previous track, skip")
            return
        }
        if isMultiPlayerConflictActiveOnProcessQueue || arbitrationTracker.isStabilizationScheduled {
            RateSyncLog.switching.info("[MultiPlayer] active conflict or stabilization scheduled, skipping switchLatestSampleRate")
            return
        }
        guard let requestTrack else { return }

        // Apple Music's current-track AppleScript value is the primary rate
        // evidence. Atmos and active spatial-rendering logs remain higher-priority overrides
        // only when attributed to the current playback track.
        if isAppleMusicSource {
            scheduleAppleMusicAtmosProbeIfNeeded(expectedTrack: requestTrack, generation: requestGeneration)
            if let atmosphere = appleMusicState.formatEvidence, atmosphere.isPriorityAppleMusicFormat {
                let isFresh = currentTrackStartedAt.map { atmosphere.date >= $0 } ?? true
                let isMismatched = atmosphere.isMismatched(trackID: requestTrack.id, title: requestTrack.title)
                if isMismatched || (!isFresh && !atmosphere.isAttributed(trackID: requestTrack.id, title: requestTrack.title)) {
                    appleMusicState.formatEvidence = nil
                } else if AppleMusicFormatPolicy.canOverrideConfirmedTrackRate(
                    formatEvidence: atmosphere,
                    expectedTrackID: requestTrack.id,
                    expectedTrackTitle: requestTrack.title,
                    trackStartedAt: currentTrackStartedAt
                ) {
                    applyStats(
                        [atmosphere],
                        source: .appleMusicFormatLog,
                        expectedTrack: requestTrack,
                        generation: requestGeneration,
                        recursion: recursion
                    )
                    return
                }
            }
            resolveAppleMusicCurrentTrackSampleRate(
                expectedTrack: requestTrack,
                generation: requestGeneration,
                recursion: recursion
            )
            return
        }

        // Preferred source: the playing app's own Now Playing audio format
        // (sample rate / bit depth), when it reports it. This avoids OSLog
        // parsing entirely and works without admin privileges. Apps that do
        // not report it fall through to the log-based chain below.
        //
        // Fast-path for NetEase / QQ: independent AudioQueue chain.
        // These apps never report NowPlaying sampleRate and do not need the
        // Apple Music priority dance (which costs AppleScript + 1.0s probe timeout).
        if let profile = PlayerProfile.profile(for: Self.resolveBundleIdentifier(track: requestTrack)),
           profile.formatDetection == .audioQueueLogs {
            RateSyncLog.switching.info("[FastPath] \(profile.bundleIdentifier, privacy: .public) -> direct AudioQueue chain")
            self.runLogChain(expectedTrack: requestTrack, generation: requestGeneration, recursion: recursion)
            return
        }
        let bundleID = Self.resolveBundleIdentifier(track: requestTrack)
        guard formatProbeBudget.shouldProbeMediaRemote(now: Date()) else {
            if let bundleID,
               formatProbeBudget.mediaRemoteMisses >= FormatProbeBudget.maxMediaRemoteMissesPerWindow {
                RateSyncLog.switching.info("[MRProbe] skipping probe for \(bundleID, privacy: .public) in current window after \(self.formatProbeBudget.mediaRemoteMisses) misses")
            }
            self.runLogChain(
                probeSampleRate: self.cachedMediaRemoteSampleRate,
                probeBitDepth: nil,
                expectedTrack: requestTrack,
                generation: requestGeneration,
                recursion: recursion
            )
            return
        }
        MediaRemoteSampleRateProbe.fetchAudioFormat(
            expectedPID: requestTrack.pid,
            expectedBundleIdentifier: bundleID
        ) { [weak self] sampleRate, reportedBitDepth in
            guard let self else { return }
            // The probe callback arrives on an arbitrary queue; hop back to
            // the serial processQueue and re-check the track snapshot, since
            // the track may have changed while the probe was in flight.
            self.processQueue.async {
                if !self.isExpectedTrackCurrent(requestTrack, generation: requestGeneration) {
                    RateSyncLog.switching.info("stale switch task after probe, skip")
                    return
                }
                let now = Date()
                let validRate = TrackFormatResolutionPolicy.validSampleRate(sampleRate)
                let validDepth = TrackFormatResolutionPolicy.validBitDepth(reportedBitDepth)
                if let validRate {
                    self.cachedMediaRemoteSampleRate = validRate
                }
                self.recordMediaRemoteBitDepthEvidence(validDepth, at: now)
                self.formatProbeBudget.recordMediaRemoteAttempt(
                    hasSampleRate: validRate != nil,
                    hasBitDepth: validDepth != nil,
                    now: now
                )
                self.applyMediaRemoteProbe(
                    sampleRate: validRate,
                    reportedBitDepth: validDepth,
                    expectedTrack: requestTrack,
                    generation: requestGeneration,
                    recursion: recursion
                )
            }
        }
    }


    func reloadWidgetTimeline(reason: String, reloadAll: Bool = false) {
        let reload = {
            RateSyncLog.switching.info("[Widget] reload: \(reason, privacy: .public)")
            WidgetCenter.shared.reloadTimelines(ofKind: RateSyncWidgetConfiguration.widgetKind)
            if reloadAll {
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
        if Thread.isMainThread {
            reload()
        } else {
            DispatchQueue.main.async(execute: reload)
        }
    }

    func refreshWidgetTimelineOnLaunch() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            RateSyncWidgetConfiguration.migrateLegacyState()
            self?.terminateStaleWidgetHost()

            for (attempt, delay) in RateSyncWidgetConfiguration.launchRefreshDelays.enumerated() {
                let refresh: () -> Void = { [weak self] in
                    guard let self else { return }
                    self.reloadWidgetTimeline(
                        reason: attempt == 0 ? "app launched" : "app launch retry \(attempt)",
                        reloadAll: attempt == 0
                    )
                }
                if delay == 0 {
                    DispatchQueue.main.async(execute: refresh)
                } else {
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + delay,
                        execute: refresh
                    )
                }
            }
        }
    }

    private func terminateStaleWidgetHost() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        process.arguments = ["-TERM", RateSyncWidgetConfiguration.widgetExecutableName]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            process.waitUntilExit()
            RateSyncLog.switching.info(
                "[Widget] stale host cleanup exited with status \(process.terminationStatus, privacy: .public)"
            )
        } catch {
            RateSyncLog.switching.error(
                "[Widget] stale host cleanup failed: \(error.localizedDescription, privacy: .public)"
            )
        }
    }
    
    /// Shared formatted text for the menu bar label and the menu content view.
    var formattedSampleRate: String? {
        guard let currentSampleRate = currentSampleRate else { return nil }
        if let bitDepth = currentBitDepth, enableBitDepthDetection {
            return String(format: "%.1f kHz / %d bit", currentSampleRate, bitDepth)
        } else {
            return String(format: "%.1f kHz", currentSampleRate)
        }
    }

    /// Re-evaluates the currently playing track immediately. Called when
    /// the user changes the monitoring source while something is already
    /// playing - without this, no new MediaRemote event would arrive and
    /// the sample rate would never switch until the next track change.
    func reevaluateNowPlaying() {
        MediaRemoteSampleRateProbe.fetchNowPlayingInfo { [weak self] trackInfo in
            guard let self else { return }
            guard let trackInfo else {
                RateSyncLog.switching.info("[Reevaluate] now playing snapshot unavailable, preserving current widget track")
                return
            }
            self.processQueue.async {
                let bundleID = trackInfo.payload.bundleIdentifier
                guard let bundleID, PlayerProfile.registeredBundleIdentifiers.contains(bundleID) else {
                    RateSyncLog.switching.info("[Reevaluate] \(bundleID ?? "?") is not a registered player, preserve target metadata")
                    return
                }
                RateSyncLog.switching.info("[Reevaluate] re-evaluating switch for \(bundleID)")
                self.playerTrackInfoDidChange(trackInfo, bundleIdentifier: bundleID, eventDate: nil)
            }
        }
    }

    /// Re-applies the current track when bit depth detection is enabled so stale pre-toggle state cannot make the next evaluation a no-op.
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

    func trackDidChange(_ newTrack: TrackInfo, eventDate: Date? = nil) {
        let queued = QueuedTrackEvent(track: newTrack, eventDate: eventDate)
        guard pendingTrackChangeCoalescer.enqueue(
            queued,
            merge: { existing, new in
                let isSameTrack = MediaTrack(trackInfo: existing.track) == MediaTrack(trackInfo: new.track)
                let resumed = isSameTrack && (
                    existing.hasResumedFromPause ||
                    (existing.track.payload.isPlaying == false && new.track.payload.isPlaying != false)
                )
                return QueuedTrackEvent(
                    track: new.track,
                    eventDate: new.eventDate,
                    hasResumedFromPause: resumed
                )
            }
        ) else {
            return
        }
        processQueue.async { [weak self] in
            self?.drainPendingTrackChanges()
        }
    }

    private func drainPendingTrackChanges() {
        while let action = pendingTrackChangeCoalescer.takeNextAction() {
            autoreleasepool {
                switch action {
                case .event(let next):
                    handleTrackDidChange(next.track, eventDate: next.eventDate, hasResumedFromPause: next.hasResumedFromPause)
                case .clear:
                    handleClearNowPlayingTrack()
                case .clearThenEvent(let next):
                    handleClearNowPlayingTrack()
                    handleTrackDidChange(next.track, eventDate: next.eventDate, hasResumedFromPause: next.hasResumedFromPause)
                case .resetArbitration:
                    break
                case .resetArbitrationThenEvent(let next):
                    handleTrackDidChange(next.track, eventDate: next.eventDate, hasResumedFromPause: next.hasResumedFromPause)
                }
            }
        }
    }

    func handleTrackDidChange(_ newTrack: TrackInfo, eventDate: Date?, hasResumedFromPause: Bool = false) {
        let incomingTrack = MediaTrack(trackInfo: newTrack)
        if consumesDACTrackEvent(incomingTrack, player: Self.resolveBundleIdentifier(track: incomingTrack),
                                 isPlaying: newTrack.payload.isPlaying) { return }
        if dacSwitch != nil { cancelDACSwitch() }
        pendingNowPlayingClear?.cancel()
        pendingNowPlayingClear = nil
        self.previousTrack = self.currentTrack
        self.currentTrack = incomingTrack
        let trackChanged = self.previousTrack != self.currentTrack
        updateWidgetNowPlayingIfNeeded(
            newTrack,
            eventDate: eventDate,
            reason: trackChanged ? "now playing track changed" : "now playing metadata updated",
            force: trackChanged
        )

        if trackChanged {
            coreAudioController.cancelPendingDirectWrite()
            currentTrackGeneration &+= 1
            appleMusic.invalidatePlaybackStateCache()

            // Unlock the new track so its sample rate can be applied. The lock is
            // per-track and must not leak across replays of the same song.
            // Also drop the PREVIOUS track's entry: the lookup tables are
            // only ever consulted for `currentTrack`, so any other entry is
            // dead weight that would otherwise accumulate one per distinct
            // track played for the lifetime of the process.
            if let currentTrack = currentTrack {
                self.trackFormatCache.remove(currentTrack)
            }
            if let previousTrack = previousTrack {
                self.trackFormatCache.remove(previousTrack)
            }
            // Decoder log entries are timestamped when the new track starts decoding,
            // which can be slightly before the MediaRemote event arrives. Use the event
            // time minus a small tolerance, so the new track's logs pass the filter
            // while stale logs from the previous track are discarded.
            let trackStartedAt = eventDate ?? Date()
            self.currentTrackStartedAt = trackStartedAt
            self.currentTrackRequeryStartedAt = trackStartedAt
            self.lastTrackChangeDate = trackStartedAt.addingTimeInterval(-0.5)
            if let bundleID = Self.resolveBundleIdentifier(track: self.currentTrack) {
                self.trackStartedAtByPlayer[bundleID] = trackStartedAt
                self.lastTrackChangeDatesByPlayer[bundleID] = self.lastTrackChangeDate
                self.confirmedPlayerFormats.removeValue(forKey: bundleID)
                self.confirmedPlayerTrackIdentifiers.removeValue(forKey: bundleID)
                if bundleID == PlayerProfile.appleMusic.bundleIdentifier {
                    self.appleMusicState.rateBoundTrack = nil
                }
            }
            self.appleMusicState.sampleRateState = isAppleMusicSource ? .waiting : .inactive
            self.appleMusicState.waitStartedAt = isAppleMusicSource ? trackStartedAt : nil
            self.appleMusicState.lastQueriedAt = nil
            self.appleMusicState.cancelTimersAndInvalidateQuery(resetAtmosLatches: true)
            self.appleMusicState.clearEvidence(minimumLogDate: .some(nil))
            self.resetNonAppleMusicProbeWindow()
            self.clearLogStatsCache()
            self.pendingCandidate = nil
            self.renewTimer()
            // Track change: apply Apple Music's EQ preset for the new genre
            // (Apple Music only; no-op unless the auto-EQ switch is on).
            // The dedupe is intentionally NOT reset here: tracks mapping to
            // the same preset must not re-open the EQ window.
            self.scheduleAppleMusicEQUpdate()
        } else if isAppleMusicSource {
            self.appleMusic.invalidatePlaybackStateCache()
            if newTrack.payload.isPlaying == false {
                self.coreAudioController.cancelPendingDirectWrite()
                self.appleMusicState.sampleRateState = .notPlaying
                self.appleMusicState.waitStartedAt = nil
                self.appleMusicState.cancelTimersAndInvalidateQuery()
                self.currentTrackGeneration &+= 1
                self.pendingCandidate = nil
                return
            } else {
                let wasNotPlaying = (self.appleMusicState.sampleRateState == .notPlaying)
                self.appleMusicState.resumeRetryWorkItem?.cancel()
                self.appleMusicState.resumeRetryWorkItem = nil
                self.appleMusicState.resumeCheckAttempts = 0
                let eventTime = eventDate ?? Date()
                if wasNotPlaying || hasResumedFromPause {
                    self.coreAudioController.cancelPendingDirectWrite()
                    self.currentTrackGeneration &+= 1
                    self.currentTrackStartedAt = eventTime
                    self.currentTrackRequeryStartedAt = eventTime
                    self.appleMusicState.beginWaiting(at: eventTime, resetQueryID: true, resetAtmosCompletion: true)
                    if let currentTrack = self.currentTrack {
                        self.trackFormatCache.remove(currentTrack)
                    }
                } else {
                    self.currentTrackRequeryStartedAt = eventTime
                    self.appleMusicState.beginWaiting(at: eventTime, resetQueryID: false, resetAtmosCompletion: true)
                    if let currentTrack = self.currentTrack {
                        self.trackFormatCache.removeConfirmedMatch(for: currentTrack)
                    }
                }
                self.pendingCandidate = nil
                self.renewTimer()
            }
        } else {
            if newTrack.payload.isPlaying == false {
                self.coreAudioController.cancelPendingDirectWrite()
                self.formatProbeBudget.setPaused(true)
                self.currentTrackGeneration &+= 1
                self.pendingCandidate = nil
                return
            }
            let wasPaused = self.formatProbeBudget.isPaused
            if wasPaused || hasResumedFromPause {
                self.resumeFormatProbing(at: eventDate ?? Date())
            }
        }
        // Snapshot the track this task was scheduled for, so the stale-task guard
        // in switchLatestSampleRate can discard it if the track changes first.
        if trackChanged && !isAppleMusicSource && newTrack.payload.isPlaying == false {
            self.formatProbeBudget.setPaused(true)
            self.evaluateMultiPlayerActivity()
            return
        }
        let trackSnapshot = MediaTrack(trackInfo: newTrack)
        if !isMultiPlayerConflictActiveOnProcessQueue {
            self.switchLatestSampleRate(for: trackSnapshot, generation: currentTrackGeneration)
        }
        self.evaluateMultiPlayerActivity()
    }

    func resumeFormatProbing(at resumedAt: Date) {
        guard let track = currentTrack else { return }
        coreAudioController.cancelPendingDirectWrite()
        currentTrackGeneration &+= 1
        resetNonAppleMusicProbeWindow()
        currentTrackStartedAt = resumedAt
        currentTrackRequeryStartedAt = resumedAt
        lastTrackChangeDate = resumedAt.addingTimeInterval(-0.5)
        if let bundleID = Self.resolveBundleIdentifier(track: track) {
            trackStartedAtByPlayer[bundleID] = resumedAt
            lastTrackChangeDatesByPlayer[bundleID] = lastTrackChangeDate
            confirmedPlayerFormats.removeValue(forKey: bundleID)
        }
        clearLogStatsCache()
        trackFormatCache.remove(track)
        pendingCandidate = nil
        renewTimer()
    }

    func clearNowPlayingTrack() {
        guard pendingTrackChangeCoalescer.enqueueClear() else {
            return
        }
        processQueue.async { [weak self] in
            self?.drainPendingTrackChanges()
        }
    }

    func handleClearNowPlayingTrack() {
        // MediaRemote may briefly emit NIL as our paused player relinquishes
        // Now Playing. Its native track ID and paused/stopped state decide
        // whether we can restore it. Deliver a genuine clear after that check.
        if let op = dacSwitch, op.state.ownsPause {
            op.deferredNowPlayingClear = true
            return
        }
        cancelDACSwitch()
        coreAudioController.cancelPendingDirectWrite()
        self.currentTrackGeneration &+= 1
        self.appleMusic.invalidatePlaybackStateCache()
        self.appleMusicState.sampleRateState = .inactive
        self.appleMusicState.waitStartedAt = nil
        self.appleMusicState.lastQueriedAt = nil
        self.appleMusicState.cancelTimersAndInvalidateQuery(resetAtmosLatches: true)
        self.signalProbe.invalidate(deviceID: nil)
        self.pendingNowPlayingClear?.cancel()
        self.pendingNowPlayingClear = nil
        self.currentTrack = nil
        self.previousTrack = nil
        self.trackFormatCache.removeAll()
        self.clearLogStatsCache()
        self.appleMusicState.clearEvidence(clearRateBoundTrack: true, minimumLogDate: .some(nil))
        self.confirmedPlayerTrackIdentifiers.removeAll()
        self.resetNonAppleMusicProbeWindow()
        self.currentTrackStartedAt = nil
        self.currentTrackRequeryStartedAt = nil
        self.lastTrackChangeDate = nil
        self.pendingCandidate = nil
        self.arbitrationTracker.cancelStabilization(reason: "clear now playing")
        self.multiPlayerStabilizationWorkItem?.cancel()
        self.multiPlayerStabilizationWorkItem = nil
        self.cancelRetryTimer()
        let clearWork = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingNowPlayingClear = nil
            RateSyncWidgetConfiguration.clearNowPlayingTrack()
            self.reloadWidgetTimeline(reason: "now playing stopped")
        }
        self.pendingNowPlayingClear = clearWork
        self.processQueue.asyncAfter(
            deadline: .now() + Self.nowPlayingClearGracePeriod,
            execute: clearWork
        )
        self.evaluateMultiPlayerActivity()
    }

}
