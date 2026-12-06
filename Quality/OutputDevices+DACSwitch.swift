import Foundation
import SimplyCoreAudio

/// Owned exclusively by processQueue. Timers, player replies and HAL completions
/// capture this particular attempt so a callback cannot finish a later switch.
final class DACSwitchOperation {
    let token: DACSwitchToken<MediaTrack>
    let change: DeviceFormatChange
    let scriptRate: Double?
    let expectedTrackIdentifier: String?
    let sampleRateMatchMode: SampleRateMatchMode
    let delay: TimeInterval
    let recordResult: (Bool) -> Void
    let playback: DACPlaybackSession
    var state = DACSwitchState()
    var ticket: DACCommandTicket?
    var write: DispatchWorkItem?
    var timeout: DispatchWorkItem?
    var deferredNowPlayingClear = false

    init(token: DACSwitchToken<MediaTrack>, change: DeviceFormatChange, scriptRate: Double?,
         expectedTrackIdentifier: String? = nil, sampleRateMatchMode: SampleRateMatchMode = .ignore,
         delay: TimeInterval, playback: DACPlaybackSession, recordResult: @escaping (Bool) -> Void) {
        self.token = token
        self.change = change
        self.scriptRate = scriptRate
        self.expectedTrackIdentifier = expectedTrackIdentifier
        self.sampleRateMatchMode = sampleRateMatchMode
        self.playback = playback
        self.delay = delay
        self.recordResult = recordResult
    }
}

extension OutputDevices {
    func externalPlaybackDidBecomeActive() {
        processQueue.async { [weak self] in
            self?.cancelDACSwitch()
        }
    }

    private func playbackSession(for track: MediaTrack, player: String) -> DACPlaybackSession? {
        guard let target = DACNativePlayer(bundleID: player, pid: track.pid) else { return nil }
        return DACPlaybackSession(player: target, journal: dacPlayback.journal,
                                  eventDate: currentTrackStartedAt ?? Date(),
                                  title: track.title, artist: track.artist, album: track.album)
    }

    /// The first Music rate read can continue straight into a pause on the same
    /// worker. applyStats still owns format selection, arbitration and the token.
    /// Lock ordering invariant: `dacPlayback.queue` may dispatch synchronously onto
    /// `processQueue`; `processQueue` must never wait synchronously on `dacPlayback.queue`.
    func queryInitialDACRate(track: MediaTrack, generation: UInt64,
                             finish: @escaping (AppleMusicSampleRateQueryResult, AppleMusicService.PlaybackState?) -> Void) -> Bool {
        let music = PlayerProfile.appleMusic.bundleIdentifier
        guard isPauseBeforeSwitchEnabledOnProcessQueue, dacTerminationCompletion == nil, dacSwitch == nil,
              Self.resolveBundleIdentifier(track: track) == music, trackAndSample[track] == nil,
              lastDACPauseGeneration != generation, !isMultiPlayerConflictActiveOnProcessQueue, !isArbitrationPending,
              !arbitrationTracker.isStabilizationScheduled,
              let device = controlledOutputDevice, device.nominalSampleRate != nil else { return false }

        let processes = audioProcessMonitor.currentAudioProcesses()
        let activePlayers = MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(
            processes: processes, controlledDeviceID: device.id)
        let hasOtherAudioSource = processes.contains {
            $0.isRunningOutput && $0.outputDeviceIDs.contains(device.id) && $0.bundleIdentifier != music
        }
        guard activePlayers == [music], !hasOtherAudioSource,
              canWriteFormatForPlayer(music, activePlayers: activePlayers, processes: processes, deviceID: device.id),
              let session = playbackSession(for: track, player: music) else { return false }

        dacPlayback.queue.async { [weak self] in
            guard let self else { return }
            session.queryRateAndSnapshotThenPauseIfNeeded { result, snapshot in
                let playbackState = snapshot.map {
                    AppleMusicService.PlaybackState(
                        isPlaying: true,
                        sampleRate: $0.sampleRate,
                        trackIdentifier: $0.id,
                        title: $0.title,
                        artist: $0.artist,
                        album: $0.album
                    )
                }
                return self.processQueue.sync { () -> DACPlaybackSession.AuthorizedPause? in
                    guard self.dacTerminationCompletion == nil else { return nil }
                    if case .sampleRate = result { self.authorizingDACProbe = session }
                    defer { self.authorizingDACProbe = nil }
                    finish(result, playbackState)
                    guard let op = self.dacSwitch, op.playback === session, let ticket = op.ticket else { return nil }
                    return .init(rate: op.scriptRate, ticket: ticket) { event in
                        self.completeDACCommand(event, op: op, phase: .pausing)
                    }
                }
            }
        }
        return true
    }

    func prepareDACForTermination(completion: @escaping () -> Void) {
        processQueue.async {
            self.dacTerminationCompletion = completion
            guard let op = self.dacSwitch else {
                self.dacPlayback.restoreBeforeQuit(completion: completion)
                return
            }
            // Resume an owned pause at the existing position on orderly quit.
            // User/route changes still revoke ownership through the normal path.
            switch op.state.phase {
            case .pausing, .writing, .settling:
                self.interruptDACPhase(op)
            case .restarting, .recovering, .finished:
                break
            }
        }
    }

    func beginDACSwitch(_ token: DACSwitchToken<MediaTrack>, change: DeviceFormatChange,
                        scriptRate: Double?, expectedTrackIdentifier: String? = nil,
                        sampleRateMatchMode: SampleRateMatchMode = .ignore,
                        onSkippedToDirectFallback: (() -> Void)? = nil,
                        recordResult: @escaping (Bool) -> Void) {
        guard dacTerminationCompletion == nil, dacSwitch == nil else { return }
        if change.isApplied() {
            dacHistory.verifiedWrite(token)
            recordResult(true)
            return
        }
        guard dacHistory.begin(token, formatAlreadyApplied: false),
              let session = authorizingDACProbe ?? playbackSession(for: token.track, player: token.player) else {
            onSkippedToDirectFallback?()
            return
        }
        let op = DACSwitchOperation(token: token, change: change, scriptRate: scriptRate,
                                    expectedTrackIdentifier: expectedTrackIdentifier,
                                    sampleRateMatchMode: sampleRateMatchMode,
                                    delay: dacSettleDelayOnProcessQueue, playback: session, recordResult: recordResult)
        dacSwitch = op
        dacArbitrationCutoff = arbitrationTracker.beginQuery()
        if token.player == PlayerProfile.appleMusic.bundleIdentifier, appleMusicSampleRateState == .querying {
            // An Atmos decision can win while a script rate query is still
            // pending. Its ensuing "not playing" answer belongs to our pause.
            appleMusicSampleRateQueryID &+= 1
            appleMusicSampleRateState = appleMusicLastKnownCurrentTrackSampleRate.map {
                .resolved($0)
            } ?? .waiting
        }
        runDACPhase(op)
    }

    func cancelDACSwitch() {
        guard let op = dacSwitch else { return }
        advanceDACSwitch(op, .cancelled)
    }

    /// During our own pause the player can disappear from HAL's active
    /// outputs. Another player on the controlled device still invalidates it.
    func dacContextIsCurrent(_ op: DACSwitchOperation, processes: [AudioProcessSnapshot]? = nil) -> Bool {
        guard let device = controlledOutputDevice else { return false }
        let processes = processes ?? audioProcessMonitor.currentAudioProcesses()
        let players = MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(
            processes: processes, controlledDeviceID: device.id)
        if !players.contains(op.token.player),
           processes.contains(where: { $0.bundleIdentifier == op.token.player && $0.isRunningOutput
                                        && !$0.outputDeviceIDs.isEmpty }) { return false }
        return op.token.isCurrent(track: currentTrack, generation: currentTrackGeneration, deviceUID: device.uid,
                                  activePlayers: players,
                                  conflict: isMultiPlayerConflictActiveOnProcessQueue || arbitrationTracker.isStabilizationScheduled)
    }

    func consumesDACTrackEvent(_ track: MediaTrack, player: String?, isPlaying: Bool?) -> Bool {
        guard let op = dacSwitch else {
            return dacHistory.consumesPlaybackEcho(track: track, generation: currentTrackGeneration,
                                                   player: player, deviceUID: controlledOutputDevice?.uid,
                                                   isPlaying: isPlaying, now: Date())
        }
        guard player == op.token.player else { return false }
        let current = track == op.token.track && dacContextIsCurrent(op)
        guard op.state.consumesTrackEvent(isCurrent: current, isPlaying: isPlaying) else {
            cancelDACSwitch()
            return false
        }
        op.deferredNowPlayingClear = false
        return true
    }

    private func armDACTimeout(_ op: DACSwitchOperation, after interval: TimeInterval) {
        op.timeout?.cancel()
        let timeout = DispatchWorkItem { [weak self, weak op] in
            guard let self, let op, self.dacSwitch === op else { return }
            RateSyncLog.switching.error("[DAC] watchdog expired in \(String(describing: op.state.phase), privacy: .public) after \(interval)s")
            self.interruptDACPhase(op)
        }
        op.timeout = timeout
        processQueue.asyncAfter(deadline: .now() + interval, execute: timeout)
    }

    private func interruptDACPhase(_ op: DACSwitchOperation) {
        let issuedID = op.ticket?.cancel()
        if op.state.phase == .pausing, let issuedID {
            advanceDACSwitch(op, .uncertainPause(issuedID))
        } else {
            advanceDACSwitch(op, .timeout)
        }
    }

    private func advanceDACSwitch(_ op: DACSwitchOperation, _ event: DACSwitchState.Event) {
        guard dacSwitch === op else { return }
        let next: DACSwitchState.Event
        switch event {
        case .cancelled: next = .cancelled
        default: next = dacContextIsCurrent(op) ? event : .cancelled
        }
        // A newly attributed Atmos format can arrive while the AppleScript
        // identity query is in flight. Stop before writing that obsolete rate
        // and return an owned pause to playback without an unnecessary seek.
        let superseded = op.scriptRate != nil && appleMusicFormatEvidence.map {
            $0.sampleRate != op.scriptRate && AppleMusicFormatPolicy.canOverrideConfirmedTrackRate(
                formatEvidence: $0, expectedTrackID: op.token.track.id, expectedTrackTitle: op.token.track.title,
                trackStartedAt: currentTrackStartedAt)
        } == true
        let previousPhase = op.state.phase
        guard op.state.advance(next, enabled: isPauseBeforeSwitchEnabledOnProcessQueue && !superseded) else { return }
        if case .played(true) = next {
            op.playback.timing(previousPhase == .restarting ? "restart done" : "recovery done")
            op.deferredNowPlayingClear = false
            dacHistory.didResume(op.token, at: Date())
        }
        op.ticket?.cancel()
        op.ticket = nil
        if case .written(let success) = next {
            if success {
                op.playback.timing("write verified")
                dacHistory.verifiedWrite(op.token)
            }
            op.recordResult(success)
        }
        runDACPhase(op)
    }

    private func runDACPhase(_ op: DACSwitchOperation) {
        let phase = op.state.phase
        RateSyncLog.switching.info("[DAC] \(op.token.player, privacy: .public) target \(op.token.sampleRate, privacy: .public) Hz: \(String(describing: phase), privacy: .public)")
        switch phase {
        case .pausing:
            armDACTimeout(op, after: DACSwitchPolicy.commandDeadline)
        case .writing:
            lastDACPauseGeneration = op.token.generation
            armDACTimeout(op, after: DACSwitchPolicy.writeThroughRestartDeadline(settleDelay: op.delay))
            applyDACFormat(op)
            return
        case .settling:
            processQueue.asyncAfter(deadline: .now() + op.delay) { [weak self] in
                self?.advanceDACSwitch(op, .settled)
            }
            return
        case .restarting: break
        case .recovering:
            op.write?.cancel()
            armDACTimeout(op, after: DACSwitchPolicy.commandDeadline)
        case .finished:
            op.timeout?.cancel()
            op.write?.cancel()
            op.write = nil
            dacPlayback.finish(op.playback)
            dacSwitch = nil
            appleMusic.invalidatePlaybackStateCache()
            if let completion = dacTerminationCompletion {
                dacPlayback.restoreBeforeQuit(completion: completion)
                return
            }
            if op.deferredNowPlayingClear {
                handleClearNowPlayingTrack()
            } else {
                evaluateMultiPlayerActivity()
            }
            return
        }
        let ticket = DACCommandTicket()
        op.ticket = ticket
        if phase == .pausing, op.playback === authorizingDACProbe { return }
        let id = op.state.playerTrackID
        dacPlayback.queue.async { [weak self] in
            guard let self else { return }
            let expectedRate = op.sampleRateMatchMode == .ignore ? nil : op.token.sampleRate
            let event = phase == .pausing
                ? op.playback.pause(
                    snapshot: nil,
                    scriptRate: op.scriptRate,
                    ticket: ticket,
                    expectedTrackIdentifier: op.expectedTrackIdentifier,
                    expectedSampleRate: expectedRate,
                    sampleRateMatchMode: op.sampleRateMatchMode,
                    enforceAppleMusicWritePolicy: true
                )
                : op.playback.resume(id: id, rewind: phase == .restarting, ticket: ticket)
            self.completeDACCommand(event, op: op, phase: phase)
        }
    }

    private func completeDACCommand(_ event: DACSwitchState.Event, op: DACSwitchOperation,
                                    phase: DACSwitchState.Phase) {
        processQueue.async {
            guard self.dacSwitch === op, op.state.phase == phase else { return }
            self.advanceDACSwitch(op, event)
        }
    }

    /// Some USB drivers acknowledge the write before publishing the new
    /// stream format. Retry only readback, without blocking or writing twice.
    private func applyDACFormat(_ op: DACSwitchOperation, readbackAttempt: Int = 0) {
        let work = DispatchWorkItem { [weak self] in
            let accepted = readbackAttempt > 0 || op.change.write()
            let applied = accepted && op.change.isApplied()
            self?.processQueue.async { [weak self] in
                guard let self, self.dacSwitch === op, op.state.phase == .writing else { return }
                if DACSwitchPolicy.shouldRetryReadback(accepted: accepted, applied: applied, attempt: readbackAttempt),
                   self.dacContextIsCurrent(op) {
                    self.applyDACFormat(op, readbackAttempt: readbackAttempt + 1)
                } else {
                    self.advanceDACSwitch(op, .written(applied))
                }
            }
        }
        op.write = work
        if readbackAttempt == 0 {
            dacWriteQueue.async(execute: work)
        } else {
            dacWriteQueue.asyncAfter(deadline: .now() + DACSwitchPolicy.readbackInterval, execute: work)
        }
    }
}
