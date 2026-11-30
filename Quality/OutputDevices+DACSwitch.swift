import Foundation
import Darwin

/// Owned exclusively by processQueue. Timers, scripts and HAL completions
/// capture this particular attempt so a callback cannot finish a later switch.
final class DACSwitchOperation {
    let token: DACSwitchToken<MediaTrack>
    let change: DeviceFormatChange
    let scriptRate: Double?
    let delay: TimeInterval
    let recordResult: (Bool) -> Void
    var state = DACSwitchState()
    var script: Process?
    var write: DispatchWorkItem?
    var timeout: DispatchWorkItem?
    var deferredNowPlayingClear = false
    var pauseTimedOut = false

    init(token: DACSwitchToken<MediaTrack>, change: DeviceFormatChange, scriptRate: Double?,
         delay: TimeInterval, recordResult: @escaping (Bool) -> Void) {
        self.token = token
        self.change = change
        self.scriptRate = scriptRate
        self.delay = delay
        self.recordResult = recordResult
    }
}

extension OutputDevices {
    func beginDACSwitch(_ token: DACSwitchToken<MediaTrack>, change: DeviceFormatChange,
                        scriptRate: Double?, recordResult: @escaping (Bool) -> Void) {
        guard dacSwitch == nil, dacHistory.begin(token, formatAlreadyApplied: change.isApplied()) else { return }
        let op = DACSwitchOperation(token: token, change: change, scriptRate: scriptRate,
                                    delay: Defaults.shared.dacSettleDelay, recordResult: recordResult)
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
        guard let device = selectedOutputDevice ?? defaultOutputDevice else { return false }
        let processes = processes ?? audioProcessMonitor.currentAudioProcesses()
        let players = MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(
            processes: processes, controlledDeviceID: device.id)
        if !players.contains(op.token.player),
           processes.contains(where: { $0.bundleIdentifier == op.token.player && $0.isRunningOutput
                                        && !$0.outputDeviceIDs.isEmpty }) { return false }
        return op.token.isCurrent(track: currentTrack, generation: currentTrackGeneration, deviceUID: device.uid,
                                  activePlayers: players,
                                  conflict: isMultiPlayerConflictActive || arbitrationTracker.isStabilizationScheduled)
    }

    func consumesDACTrackEvent(_ track: MediaTrack, player: String?, isPlaying: Bool?) -> Bool {
        guard let op = dacSwitch else {
            return dacHistory.consumesPlaybackEcho(track: track, generation: currentTrackGeneration,
                                                   player: player, deviceUID: (selectedOutputDevice ?? defaultOutputDevice)?.uid,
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
            if op.state.phase == .pausing, let process = op.script {
                // The child reports whether it reached the pause command
                // before the deadline. Only that receipt authorizes recovery.
                op.pauseTimedOut = true
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                return
            }
            self.advanceDACSwitch(op, .timeout)
        }
        op.timeout = timeout
        processQueue.asyncAfter(deadline: .now() + interval, execute: timeout)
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
        guard op.state.advance(next, enabled: Defaults.shared.pauseBeforeSampleRateSwitch && !superseded) else { return }
        if case .played(true) = next {
            op.deferredNowPlayingClear = false
            dacHistory.didResume(op.token, at: Date())
        }
        if op.script?.isRunning == true { op.script?.terminate() }
        op.script = nil
        if case .written(let success) = next {
            if success { dacHistory.verifiedWrite(op.token) }
            op.recordResult(success)
        }
        runDACPhase(op)
    }

    private func runDACPhase(_ op: DACSwitchOperation) {
        let phase = op.state.phase
        RateSyncLog.switching.info("[DAC] \(op.token.player, privacy: .public) target \(op.token.sampleRate, privacy: .public) Hz: \(String(describing: phase), privacy: .public)")
        let command: DACPlaybackCommand
        switch phase {
        case .pausing:
            armDACTimeout(op, after: DACSwitchPolicy.commandDeadline)
            command = .pause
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
        case .restarting: command = .restart
        case .recovering:
            op.write?.cancel()
            armDACTimeout(op, after: DACSwitchPolicy.commandDeadline)
            command = .recover
        case .finished:
            op.timeout?.cancel()
            op.write?.cancel()
            op.write = nil
            dacSwitch = nil
            appleMusic.invalidatePlaybackStateCache()
            if op.deferredNowPlayingClear {
                handleClearNowPlayingTrack()
            } else {
                evaluateMultiPlayerActivity()
            }
            return
        }
        op.script = command.run(token: op.token, playerTrackID: op.state.playerTrackID,
                                scriptRate: op.scriptRate) { [weak self, weak op] event in
            self?.processQueue.async { [weak self, weak op] in
                guard let self, let op, self.dacSwitch === op, op.state.phase == phase else { return }
                if case .paused(let id) = event, op.pauseTimedOut {
                    self.advanceDACSwitch(op, .uncertainPause(id))
                } else {
                    self.advanceDACSwitch(op, event)
                }
            }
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
