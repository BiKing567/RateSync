import Carbon
import CoreAudio
import XCTest

final class DACSwitchTests: XCTestCase {
    private let music = PlayerProfile.appleMusic.bundleIdentifier
    private let spotify = PlayerProfile.spotify.bundleIdentifier

    private func fastGate(_ player: String, rate: Double = 96_000, source: RateSource = .appleMusicCurrentTrack,
                          enabled: Bool = true, initial: Bool = true) -> Bool {
        DACSwitchPolicy.allowsFastGate(enabled: enabled, initialSoloSwitch: initial, player: player,
                                      source: source, rate: rate)
    }

    func testDisabledUsesLegacyGateAndDirectWriteForBothPlayers() {
        for player in [music, spotify] {
            XCTAssertEqual(DACSwitchPolicy.mode(enabled: false, formatChanged: true, player: player), .direct)
            XCTAssertFalse(fastGate(player, rate: player == music ? 96_000 : 44_100, enabled: false))
        }
        let policy = RateSwitchingPolicy.gatePolicy(for: .appleMusicCurrentTrack)
        XCTAssertEqual(policy.boundary, 3.5)
        XCTAssertEqual(policy.stability, 2)
        XCTAssertEqual(policy.lockedOverride, 12)
    }

    func testMatchingRateOnlyPausesForAnEnabledDepthChange() {
        for enabled in [false, true] {
            let change = RateSwitchingPolicy.shouldApplyBitDepthChange(
                isEnabled: enabled, reportedBitDepth: 24, currentBitDepth: 16, selectedBitDepth: 24)
            XCTAssertEqual(DACSwitchPolicy.mode(enabled: true, formatChanged: change, player: music),
                           enabled ? .pause : .unchanged)
        }
        XCTAssertEqual(DACSwitchPolicy.mode(enabled: true, formatChanged: false, player: spotify), .unchanged)
    }

    func testOnlyScriptablePlayersPause() {
        for player in [music, spotify] {
            XCTAssertEqual(DACSwitchPolicy.mode(enabled: true, formatChanged: true, player: player), .pause)
        }
        for profile in [PlayerProfile.neteaseMusic, .qqMusic] {
            XCTAssertEqual(DACSwitchPolicy.mode(enabled: true, formatChanged: true,
                                                player: profile.bundleIdentifier), .direct)
            XCTAssertFalse(fastGate(profile.bundleIdentifier))
        }
    }

    func testFastGateUsesOnlyInitialSoloPlayerEvidence() {
        XCTAssertTrue(fastGate(spotify, rate: 44_100, source: .preset))
        XCTAssertFalse(fastGate(spotify, rate: 48_000, source: .mediaRemoteProbe))
        XCTAssertTrue(fastGate(music))
        XCTAssertFalse(fastGate(music, initial: false))
        XCTAssertFalse(fastGate(music, source: .decoderLog))
        XCTAssertFalse(fastGate(music, rate: .infinity))
    }

    func testFirstAppleMusicScriptReplyImmediatelyAllows44100And48000InEitherDirection() {
        for (device, target) in [(44_100.0, 48_000.0), (48_000.0, 44_100.0)] {
            XCTAssertTrue(fastGate(music, rate: target))
            XCTAssertEqual(DACSwitchPolicy.mode(enabled: true, formatChanged: target != device, player: music), .pause)
            XCTAssertFalse(fastGate(music, rate: target, enabled: false))
            XCTAssertFalse(fastGate(music, rate: target, initial: false))
        }
    }

    func testPauseWriteSettleRewindAndPlayExactlyOnce() {
        var state = DACSwitchState()
        XCTAssertNil(state.playerTrackID)
        XCTAssertFalse(state.advance(.settled))
        XCTAssertEqual(state.phase, .pausing)
        XCTAssertTrue(state.ownsPause)
        XCTAssertTrue(state.advance(.paused("native ID")))
        XCTAssertEqual(state.playerTrackID, "native ID")
        XCTAssertEqual(state.phase, .writing)
        XCTAssertFalse(state.advance(.paused("native ID")))
        XCTAssertTrue(state.advance(.written(true)))
        XCTAssertEqual(state.phase, .settling)
        XCTAssertTrue(state.advance(.settled))
        XCTAssertEqual(state.phase, .restarting)
        XCTAssertTrue(state.advance(.played(true)))
        XCTAssertEqual(state.phase, .finished)
        XCTAssertFalse(state.ownsPause)
        XCTAssertFalse(state.advance(.settled))
    }

    func testOnlyOwnedMatchingPauseNotificationsAreConsumed() {
        var state = DACSwitchState()
        for event in [DACSwitchState.Event.paused("native ID"), .written(true), .settled] {
            XCTAssertTrue(state.consumesTrackEvent(isCurrent: true, isPlaying: false))
            XCTAssertFalse(state.consumesTrackEvent(isCurrent: false, isPlaying: false))
            XCTAssertTrue(state.advance(event))
        }
        XCTAssertTrue(state.advance(.played(true)))
        XCTAssertFalse(state.consumesTrackEvent(isCurrent: true, isPlaying: false))
    }

    func testInternalSilencePreservesTokenAndAuthorityChangesCancelResume() {
        let token = DACSwitchToken(track: "song", generation: 2, player: music, deviceUID: "dac",
                                   sampleRate: 96_000, bitDepth: 24)
        func current(_ track: String? = "song", generation: UInt64 = 2, device: String? = "dac",
                     players: Set<String> = [], conflict: Bool = false) -> Bool {
            token.isCurrent(track: track, generation: generation, deviceUID: device,
                            activePlayers: players, conflict: conflict)
        }
        XCTAssertTrue(current())
        XCTAssertTrue(current(players: [music]))
        for valid in [current(nil), current("next"), current(generation: 3), current(device: "other"),
                      current(device: nil), current(players: [spotify]), current(players: [music, spotify]),
                      current(conflict: true)] {
            XCTAssertFalse(valid)
            var state = DACSwitchState()
            for event in [DACSwitchState.Event.paused("native ID"), .written(true)] {
                XCTAssertTrue(state.advance(event))
            }
            XCTAssertTrue(state.advance(valid ? .settled : .cancelled))
            XCTAssertEqual(state.phase, .finished)
            XCTAssertFalse(state.advance(.settled))
        }
    }

    func testManualPlayAfterInternalPauseRelinquishesOwnership() {
        var state = DACSwitchState()
        XCTAssertTrue(state.consumesTrackEvent(isCurrent: true, isPlaying: false))
        XCTAssertTrue(state.advance(.paused("native ID")))
        XCTAssertFalse(state.consumesTrackEvent(isCurrent: true, isPlaying: true))
        XCTAssertTrue(state.advance(.cancelled))
        XCTAssertFalse(state.advance(.written(true)))
    }

    func testTurningOffModeDuringAnAttemptRestoresPlaybackWithoutRewinding() {
        var state = DACSwitchState()
        XCTAssertTrue(state.advance(.paused("native ID"), enabled: false))
        XCTAssertEqual(state.phase, .recovering)
        state = DACSwitchState()
        for event in [DACSwitchState.Event.paused("native ID"), .written(true)] {
            XCTAssertTrue(state.advance(event))
        }
        XCTAssertTrue(state.advance(.settled, enabled: false))
        XCTAssertEqual(state.phase, .recovering)
    }

    func testRefusedPauseAndTimeoutWithoutReceiptNeverPlay() {
        for event in [DACSwitchState.Event.skipped, .timeout] {
            var state = DACSwitchState()
            XCTAssertTrue(state.advance(event))
            XCTAssertEqual(state.phase, .finished)
            XCTAssertFalse(state.advance(.paused("native ID")))
        }
    }

    private func token(generation: UInt64 = 1, rate: Double = 44_100) -> DACSwitchToken<String> {
        DACSwitchToken(track: "song", generation: generation, player: music,
                       deviceUID: "ZD3", sampleRate: rate, bitDepth: 24)
    }

    func testUncertainPauseRecoversOnceAndFailedTargetsStayBlockedOnEveryPoll() {
        let failures: [[DACSwitchState.Event]] = [
            [.uncertainPause("native ID"), .played(true)],
            [.skipped], [.timeout],
            [.paused("native ID"), .written(false), .played(true)]
        ]
        for path in failures {
            var history = DACSwitchHistory<String>()
            var state = DACSwitchState()
            XCTAssertTrue(history.begin(token(), formatAlreadyApplied: false))
            for event in path {
                XCTAssertTrue(state.advance(event))
                if case .uncertainPause = event {
                    XCTAssertEqual(state.phase, .recovering)
                    XCTAssertEqual(state.playerTrackID, "native ID")
                }
            }
            XCTAssertEqual(state.phase, .finished)
            // Another candidate in the same generation cannot overwrite the
            // original failure and re-enable the pause/recover loop.
            XCTAssertTrue(history.begin(token(rate: 48_000), formatAlreadyApplied: false))
            for _ in 0..<4 {
                XCTAssertFalse(history.begin(token(), formatAlreadyApplied: false))
            }
            XCTAssertTrue(history.begin(token(generation: 2), formatAlreadyApplied: false))
        }
    }

    func testLateRestartNotificationPreservesGenerationAndVerifiedFormat() {
        var history = DACSwitchHistory<String>()
        var state = DACSwitchState()
        let now = Date()
        let target = token()
        XCTAssertTrue(history.begin(target, formatAlreadyApplied: false))
        for event in [DACSwitchState.Event.paused("native ID"), .written(true), .settled, .played(true)] {
            XCTAssertTrue(state.advance(event))
        }
        history.verifiedWrite(target)
        history.didResume(target, at: now)
        func consumes(_ playing: Bool, after delay: TimeInterval, track: String = "song") -> Bool {
            history.consumesPlaybackEcho(track: track, generation: target.generation, player: music,
                                         deviceUID: "ZD3", isPlaying: playing, now: now.addingTimeInterval(delay))
        }
        XCTAssertTrue(history.awaitingPlaybackEcho(track: "song", generation: 1, player: music,
                                                   deviceUID: "ZD3", now: now))
        XCTAssertTrue(consumes(true, after: 0.2))
        XCTAssertTrue(consumes(true, after: 0.5))
        XCTAssertFalse(consumes(true, after: 0.5, track: "next"))
        XCTAssertFalse(consumes(true, after: 3))
        XCTAssertFalse(history.begin(target, formatAlreadyApplied: true))
        XCTAssertFalse(consumes(false, after: 0.8))
        XCTAssertFalse(consumes(true, after: 0.9))
    }

    func testWatchdogAllowsFullReadbackSettleAndPlaybackConfirmation() {
        let readback = Double(DACSwitchPolicy.readbackRetries) * DACSwitchPolicy.readbackInterval
        XCTAssertEqual(readback, 1.5, accuracy: 0.001)
        XCTAssertGreaterThan(DACSwitchPolicy.commandDeadline, 2.5 + 0.8)
        for delay in [0.3, 0.5, 0.8, 1.0] {
            let deadline = DACSwitchPolicy.writeThroughRestartDeadline(settleDelay: delay)
            XCTAssertGreaterThan(deadline, readback + delay + DACSwitchPolicy.commandDeadline)
            XCTAssertEqual(deadline - DACSwitchPolicy.writeThroughRestartDeadline(settleDelay: 0),
                           delay, accuracy: 0.001)
        }
    }

    func testAcceptedUSBWriteWaitsForDelayedReadback() {
        for attempt in 0..<15 {
            XCTAssertTrue(DACSwitchPolicy.shouldRetryReadback(accepted: true, applied: false, attempt: attempt))
        }
        XCTAssertFalse(DACSwitchPolicy.shouldRetryReadback(accepted: true, applied: false, attempt: 15))
        XCTAssertFalse(DACSwitchPolicy.shouldRetryReadback(accepted: true, applied: true, attempt: 12))
        XCTAssertFalse(DACSwitchPolicy.shouldRetryReadback(accepted: false, applied: false, attempt: 0))
    }

    func testFailedWriteAndTimeoutRecoverWithoutRewindingAndClearOwnership() {
        for failure in [DACSwitchState.Event.written(false), .timeout] {
            var state = DACSwitchState()
            for event in [DACSwitchState.Event.paused("native ID"), failure] {
                XCTAssertTrue(state.advance(event))
            }
            XCTAssertEqual(state.phase, .recovering)
            XCTAssertFalse(state.advance(.written(true)))
            XCTAssertFalse(state.advance(.settled))
            XCTAssertTrue(state.advance(.played(true)))
            XCTAssertFalse(state.ownsPause)
        }
    }

    func testFailedRestartGetsOneBoundedRecovery() {
        for end in [DACSwitchState.Event.played(false), .timeout, .skipped] {
            var state = DACSwitchState()
            for event in [DACSwitchState.Event.paused("native ID"), .written(true),
                          .settled, .played(false)] {
                XCTAssertTrue(state.advance(event))
            }
            XCTAssertEqual(state.phase, .recovering)
            XCTAssertTrue(state.advance(end))
            XCTAssertEqual(state.phase, .finished)
            XCTAssertFalse(state.advance(.timeout))
        }
    }

    func testTimeoutDuringAnIssuedPauseOrSettleRecoversAndIgnoresLateCallbacks() {
        let paths: [[DACSwitchState.Event]] = [
            [.paused("id"), .written(true)],
            [.paused("id"), .written(true), .settled]
        ]
        for path in paths {
            var state = DACSwitchState()
            for event in path { XCTAssertTrue(state.advance(event)) }
            XCTAssertTrue(state.advance(.timeout))
            XCTAssertEqual(state.phase, .recovering)
            XCTAssertFalse(state.advance(.paused("native ID")))
            XCTAssertFalse(state.advance(.settled))
            XCTAssertTrue(state.advance(.timeout))
            XCTAssertFalse(state.ownsPause)
            XCTAssertFalse(state.advance(.played(true)))
        }
    }
}

private final class TestDACPlayer: DACPlayerAccess {
    let bundleID: String
    var volume: Int
    var muted = false
    var currentID = "id"
    var title = "Song"
    var sampleRate = 192_000.0
    var overrideReportedSampleRate: Double?? = nil
    var playback = PlayerPlaybackStatus.playing
    var snapshotCount = 0
    var actions = [String]()
    var afterSilencing: (() throws -> Void)?
    var afterRestoring: (() -> Void)?
    var failPauseReply = false

    init(_ bundleID: String, volume: Int) {
        self.bundleID = bundleID
        self.volume = volume
    }

    func snapshot() -> DACPlayerSnapshot {
        snapshotCount += 1
        let rate = overrideReportedSampleRate ?? sampleRate
        return .init(id: currentID, title: title, artist: "Artist", album: "Album", sampleRate: rate)
    }
    func trackID() -> String? { currentID }
    func state() -> PlayerPlaybackStatus { playback }
    func level() -> Int { volume }
    func isMuted() -> Bool { muted }
    func clearMute() {
        actions.append("unmute")
        muted = false
    }
    func setLevel(_ level: Int) throws {
        actions.append("level \(level)")
        volume = level
        if level == 0 { try afterSilencing?() } else { afterRestoring?() }
    }
    func pause() throws {
        actions.append("pause")
        playback = .paused
        if failPauseReply { throw CocoaError(.userCancelled) }
    }
    func play() {
        actions.append("play")
        playback = .playing
    }
    func rewind() { actions.append("rewind") }
}

extension DACSwitchTests {
    private func makeDefaults() -> UserDefaults {
        let suite = "DACSwitchTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func session(_ player: TestDACPlayer, defaults: UserDefaults? = nil) -> DACPlaybackSession {
        DACPlaybackSession(player: player, journal: DACSilenceJournal(defaults: defaults ?? makeDefaults()),
                           eventDate: Date(), title: "Song", artist: "Artist", album: "Album")
    }

    private func finish(_ session: DACPlaybackSession) {
        let worker = DACPlaybackWorker(journal: session.journal)
        worker.finish(session)
        worker.queue.sync {}
    }

    func testNativeMusicSilenceUsesIntegerSoundVolumeAndHonorsMuteFlag() throws {
        let pVol = NSHFSTypeCodeFromFileType("'pVol'")
        let pMut = NSHFSTypeCodeFromFileType("'pMut'")
        for (initiallyMuted, muteAtZero) in [(false, false), (false, true), (true, false)] {
            var volume: Int32 = 41
            var muted = initiallyMuted
            var volumeWrites: [Int32] = []
            let player = DACNativePlayer(bundleID: music, processID: getpid()) { event in
                let object = event.paramDescriptor(forKeyword: keyDirectObject)
                let property = object?.forKeyword(OSType(keyAEKeyData))?.typeCodeValue
                let data = event.paramDescriptor(forKeyword: keyAEData)
                switch (event.eventID, property) {
                case (kAEGetData, pVol):
                    event.setParam(.init(int32: volume), forKeyword: keyDirectObject)
                case (kAEGetData, pMut):
                    event.setParam(.init(boolean: muted), forKeyword: keyDirectObject)
                case (kAESetData, pVol):
                    let data = try XCTUnwrap(data)
                    XCTAssertEqual(data.descriptorType, typeSInt32)
                    volume = data.int32Value
                    volumeWrites.append(volume)
                    if volume == 0 { muted = muteAtZero }
                case (kAESetData, pMut):
                    let data = try XCTUnwrap(data)
                    XCTAssertFalse(data.booleanValue)
                    muted = data.booleanValue
                default:
                    XCTFail("Unexpected Music event \(event)")
                }
                return event
            }
            let journal = DACSilenceJournal(defaults: makeDefaults())
            XCTAssertEqual(try journal.silence(player, owner: "switch"), !initiallyMuted)
            XCTAssertEqual(journal.receipt(for: music)?.level, initiallyMuted ? nil : 41)
            try journal.restore(player, owner: "switch")
            XCTAssertEqual(volumeWrites, initiallyMuted ? [] : [0, 41])
            XCTAssertEqual(volume, 41)
            XCTAssertEqual(muted, initiallyMuted)
            XCTAssertNil(journal.receipt(for: music))
        }
    }

    func testOwnedSilenceBracketsRestartInPlayerSpecificOrder() {
        for (bundle, volume) in [(music, 1), (music, 41), (music, 100), (spotify, 63)] {
            let player = TestDACPlayer(bundle, volume: volume)
            let session = session(player)
            XCTAssertEqual(session.pause(snapshot: nil, scriptRate: nil, ticket: .init()), .paused("id"))
            XCTAssertEqual(session.journal.receipt(for: bundle)?.level, volume)
            XCTAssertEqual(player.volume, 0)
            XCTAssertEqual(session.resume(id: "id", rewind: true, ticket: .init()), .played(true))
            XCTAssertEqual(player.volume, volume)
            finish(session)
            let resume = bundle == music ? ["rewind", "play", "level \(volume)"] : ["level 63", "rewind", "play"]
            XCTAssertEqual(player.actions, ["level 0", "pause"] + resume)
            XCTAssertNil(session.journal.receipt(for: bundle))
        }
    }

    func testExistingMuteOrZeroVolumeIsPreservedOnRestartRecoveryAndCancel() {
        for (bundle, volume, muted) in [(music, 41, true), (music, 0, false), (spotify, 0, false)] {
            for end in [DACSwitchState.Event.settled, .written(false), .cancelled] {
                let player = TestDACPlayer(bundle, volume: volume)
                player.muted = muted
                let session = session(player)
                XCTAssertEqual(session.pause(snapshot: nil, scriptRate: nil, ticket: .init()), .paused("id"))
                XCTAssertNil(session.journal.receipt(for: bundle))
                if end != .cancelled {
                    XCTAssertEqual(session.resume(id: "id", rewind: end == .settled, ticket: .init()), .played(true))
                }
                finish(session)
                XCTAssertFalse(player.actions.contains { $0.hasPrefix("level") })
                XCTAssertEqual(player.volume, volume)
                XCTAssertEqual(player.muted, muted)
                XCTAssertNil(session.journal.receipt(for: bundle))
            }
        }
    }

    func testWriteFailureAndTimeoutRestoreSilenceAndRecoverWithoutSeeking() {
        for failure in [DACSwitchState.Event.written(false), .timeout] {
            for (bundle, volume) in [(music, 41), (spotify, 48)] {
                let player = TestDACPlayer(bundle, volume: volume)
                let session = session(player)
                var state = DACSwitchState()
                XCTAssertTrue(state.advance(session.pause(snapshot: nil, scriptRate: nil, ticket: .init())))
                XCTAssertTrue(state.advance(failure))
                XCTAssertEqual(state.phase, .recovering)
                XCTAssertTrue(state.advance(session.resume(id: state.playerTrackID, rewind: false, ticket: .init())))
                finish(session)
                XCTAssertEqual(player.playback, .playing)
                XCTAssertEqual(player.volume, volume)
                XCTAssertNil(session.journal.receipt(for: bundle))
                XCTAssertFalse(player.actions.contains("rewind"))
            }
        }
    }

    func testSkipDeviceChangeAndManualResumeRestoreGuardWithoutRestarting() {
        for (bundle, volume) in [(music, 57), (spotify, 41)] {
            for reason in ["skip", "device", "manual play"] {
                let player = TestDACPlayer(bundle, volume: volume)
                let session = session(player)
                var state = DACSwitchState()
                XCTAssertTrue(state.advance(session.pause(snapshot: nil, scriptRate: nil, ticket: .init())))
                if reason == "skip" { player.currentID = "next" }
                if reason == "manual play" { player.playback = .playing }
                XCTAssertTrue(state.advance(.cancelled))
                if reason != "device" {
                    XCTAssertEqual(session.resume(id: "id", rewind: true, ticket: .init()), .skipped)
                }
                finish(session)
                XCTAssertEqual(player.actions, ["level 0", "pause", "level \(volume)"])
            }
        }
    }

    func testCancellationOrLostMuteReplyBetweenMuteAndPauseRestoresWithoutPlaying() {
        for cancelled in [true, false] {
            let player = TestDACPlayer(spotify, volume: 67)
            let session = session(player)
            let ticket = DACCommandTicket()
            player.afterSilencing = {
                if cancelled { ticket.cancel() } else { throw CocoaError(.userCancelled) }
            }
            XCTAssertEqual(session.pause(snapshot: nil, scriptRate: nil, ticket: ticket), .skipped)
            finish(session)
            XCTAssertEqual(player.actions, ["level 0", "level 67"])
        }
    }

    func testUserSkipDuringMuteAcknowledgementCannotPauseTheNewTrack() {
        let player = TestDACPlayer(music, volume: 1)
        let session = session(player)
        player.afterSilencing = { player.currentID = "another song" }
        XCTAssertEqual(session.pause(snapshot: nil, scriptRate: player.sampleRate, ticket: .init()), .skipped)
        finish(session)
        XCTAssertEqual(player.actions, ["level 0", "level 1"])
    }

    func testSkipDuringSpotifyVolumeRestoreCannotRewindTheNewTrack() {
        let player = TestDACPlayer(spotify, volume: 48)
        let session = session(player)
        XCTAssertEqual(session.pause(snapshot: nil, scriptRate: nil, ticket: .init()), .paused("id"))
        player.afterRestoring = { player.currentID = "another song" }
        XCTAssertEqual(session.resume(id: "id", rewind: true, ticket: .init()), .skipped)
        finish(session)
        XCTAssertEqual(player.actions, ["level 0", "pause", "level 48"])
    }

    func testShutdownRestoresOwnedGuardEvenWhenTrackAndPlaybackHaveChanged() {
        for bundle in [music, spotify] {
            let player = TestDACPlayer(bundle, volume: 45)
            let session = session(player)
            let worker = DACPlaybackWorker(journal: session.journal, runningPlayer: { _ in player })
            XCTAssertEqual(session.pause(snapshot: nil, scriptRate: nil, ticket: .init()), .paused("id"))
            player.currentID = "next"
            player.playback = .playing
            let restored = expectation(description: "Restored before quit")
            worker.restoreBeforeQuit {
                XCTAssertEqual(player.volume, 45)
                XCTAssertNil(session.journal.receipt(for: bundle))
                restored.fulfill()
            }
            wait(for: [restored], timeout: 1)
            XCTAssertEqual(player.actions, ["level 0", "pause", "level 45"])
        }
    }

    func testUncertainPauseRestoresAndRetainsFailureReservation() {
        let player = TestDACPlayer(music, volume: 1)
        let session = session(player)
        player.failPauseReply = true
        var state = DACSwitchState()
        var history = DACSwitchHistory<String>()
        XCTAssertTrue(history.begin(token(), formatAlreadyApplied: false))
        let event = session.pause(snapshot: nil, scriptRate: nil, ticket: .init())
        XCTAssertEqual(event, .uncertainPause("id"))
        XCTAssertTrue(state.advance(event))
        XCTAssertTrue(state.advance(session.resume(id: state.playerTrackID, rewind: false, ticket: .init())))
        finish(session)
        XCTAssertEqual(player.actions, ["level 0", "pause", "play", "level 1"])
        for _ in 0..<4 { XCTAssertFalse(history.begin(token(), formatAlreadyApplied: false)) }
    }

    func testDurableReceiptSurvivesWorkerReplacementAndPreservesManualVolume() throws {
        for (bundle, userVolume) in [(music, 0), (music, 33), (spotify, 0), (spotify, 33)] {
            let defaults = makeDefaults()
            let player = TestDACPlayer(bundle, volume: 76)
            let session = session(player, defaults: defaults)
            XCTAssertEqual(session.pause(snapshot: nil, scriptRate: nil, ticket: .init()), .paused("id"))
            player.volume = userVolume
            let journal = DACSilenceJournal(defaults: defaults)
            try journal.restore(player, owner: "stale owner")
            XCTAssertNotNil(journal.receipt(for: bundle))
            let worker = DACPlaybackWorker(journal: journal, runningPlayer: { _ in player })
            worker.restorePending()
            worker.queue.sync {}
            XCTAssertEqual(player.volume, userVolume == 0 ? 76 : userVolume)
            XCTAssertNil(journal.receipt(for: bundle))
        }
    }

    func testMusicMuteLatchedByZeroVolumeIsClearedOnlyDuringOwnedRestore() throws {
        let player = TestDACPlayer(music, volume: 41)
        let journal = DACSilenceJournal(defaults: makeDefaults())
        XCTAssertTrue(try journal.silence(player, owner: "current"))
        player.muted = true
        try journal.restore(player, owner: "other")
        XCTAssertTrue(player.muted)
        XCTAssertEqual(player.volume, 0)
        try journal.restore(player, owner: "current")
        XCTAssertFalse(player.muted)
        XCTAssertEqual(player.volume, 41)
        XCTAssertNil(journal.receipt(for: music))
    }

    func testMusicRestorePreservesManualVolumeEvenWhenMuteFlagIsSet() throws {
        let player = TestDACPlayer(music, volume: 41)
        let journal = DACSilenceJournal(defaults: makeDefaults())
        XCTAssertTrue(try journal.silence(player, owner: "session"))
        player.volume = 33
        player.muted = true
        try journal.restore(player, owner: "session")
        XCTAssertTrue(player.muted)
        XCTAssertEqual(player.volume, 33)
        XCTAssertEqual(player.actions, ["level 0"])
        XCTAssertNil(journal.receipt(for: music))
    }

    func testMusicRestoreWithZeroReadbackKeepsReceiptForRelaunch() throws {
        let player = TestDACPlayer(music, volume: 53)
        let defaults = makeDefaults()
        let journal = DACSilenceJournal(defaults: defaults)
        XCTAssertTrue(try journal.silence(player, owner: "session"))
        player.afterRestoring = { player.volume = 0 }
        XCTAssertThrowsError(try journal.restore(player, owner: "session"))
        XCTAssertEqual(journal.receipt(for: music)?.level, 53)
        player.afterRestoring = nil
        try DACSilenceJournal(defaults: defaults).restore(player, owner: "session")
        XCTAssertEqual(player.volume, 53)
        XCTAssertNil(journal.receipt(for: music))
    }

    func testLegacyMusicReceiptOwnsOnlyMuteAndLegacySpotifyReceiptOwnsVolume() throws {
        for (bundle, muted) in [(music, false), (music, true), (spotify, false)] {
            let defaults = makeDefaults()
            let legacyLevel = bundle == music ? 1 : 61
            defaults.set(["owner": "previous", "level": legacyLevel, "pid": Int32(123)],
                         forKey: "RateSync.DACPendingVolume.\(bundle)")
            let player = TestDACPlayer(bundle, volume: 0)
            player.muted = muted
            let journal = DACSilenceJournal(defaults: defaults)
            try journal.restore(player, owner: "previous")
            XCTAssertFalse(player.muted)
            XCTAssertEqual(player.volume, bundle == music ? 0 : 61)
            XCTAssertNil(journal.receipt(for: bundle))
        }
    }

    func testCombinedProbeUsesOneSnapshotAndOnlyPausesForResolvedFormatChange() {
        for deviceRate in [96_000.0, 48_000.0] {
            let player = TestDACPlayer(music, volume: 1)
            let session = session(player)
            let supported = [48_000.0, 96_000.0]
            let formats = supported.map { rate in
                var format = AudioStreamBasicDescription()
                format.mSampleRate = rate
                format.mBitsPerChannel = 24
                return format
            }
            session.queryRateAndPauseIfNeeded { result in
                guard case .sampleRate(let rate) = result else {
                    XCTFail("Expected current track rate")
                    return nil
                }
                let format = AudioFormatSelector.nearestFormat(sampleRate: rate, bitDepth: 24,
                    supportedSampleRates: supported, formats: formats, preferSampleRateMultiples: true)
                XCTAssertEqual(format?.mSampleRate, 96_000)
                guard let format, DACSwitchPolicy.mode(enabled: true,
                    formatChanged: format.mSampleRate != deviceRate, player: music) == .pause else { return nil }
                return .init(rate: rate, ticket: .init()) { XCTAssertEqual($0, .paused("id")) }
            }
            XCTAssertEqual(player.snapshotCount, 1)
            XCTAssertEqual(player.actions, deviceRate == 96_000 ? [] : ["level 0", "pause"])
            finish(session)
        }
    }

    func testCombinedProbeChecksMetadataAndLiveIdentityBeforeSilencing() {
        let player = TestDACPlayer(music, volume: 1)
        let session = session(player)
        player.title = "Previous track"
        session.queryRateAndPauseIfNeeded { result in
            XCTAssertEqual(result, .missingValue)
            return nil
        }
        player.title = "Song"
        session.queryRateAndPauseIfNeeded { result in
            XCTAssertEqual(result, .sampleRate(player.sampleRate))
            player.currentID = "skip during format selection"
            return .init(rate: player.sampleRate, ticket: .init()) { XCTAssertEqual($0, .skipped) }
        }
        XCTAssertTrue(player.actions.isEmpty)
    }

    func testPauseSessionEnforcesTrackIDSampleRateModeAndAtmosAttribution() {
        // 1. Mismatched expectedTrackIdentifier prevents pausing stale track
        let stalePlayer = TestDACPlayer(music, volume: 50)
        stalePlayer.currentID = "track-B"
        stalePlayer.sampleRate = 48_000
        let staleSession = session(stalePlayer)
        XCTAssertEqual(
            staleSession.pause(
                snapshot: nil,
                scriptRate: nil,
                ticket: .init(),
                expectedTrackIdentifier: "track-A",
                expectedSampleRate: 96_000,
                sampleRateMatchMode: .rejectMismatchIfReported,
                enforceAppleMusicWritePolicy: true
            ),
            .skipped
        )
        XCTAssertTrue(stalePlayer.actions.isEmpty)

        // 2. Same-label switch detected via live sample-rate mismatch blocks decoder/PCM pause
        let mismatchPlayer = TestDACPlayer(music, volume: 50)
        mismatchPlayer.currentID = "track-B"
        mismatchPlayer.sampleRate = 48_000
        let mismatchSession = session(mismatchPlayer)
        XCTAssertEqual(
            mismatchSession.pause(
                snapshot: nil,
                scriptRate: nil,
                ticket: .init(),
                expectedTrackIdentifier: nil,
                expectedSampleRate: 96_000,
                sampleRateMatchMode: .rejectMismatchIfReported,
                enforceAppleMusicWritePolicy: true
            ),
            .skipped
        )
        XCTAssertTrue(mismatchPlayer.actions.isEmpty)

        // 3. Unbound Atmos candidate discovering a track ID for the first time skips pause for recollection
        let unboundAtmosPlayer = TestDACPlayer(music, volume: 50)
        unboundAtmosPlayer.currentID = "track-B"
        unboundAtmosPlayer.sampleRate = 96_000
        let unboundAtmosSession = session(unboundAtmosPlayer)
        XCTAssertEqual(
            unboundAtmosSession.pause(
                snapshot: nil,
                scriptRate: nil,
                ticket: .init(),
                expectedTrackIdentifier: nil,
                expectedSampleRate: nil,
                sampleRateMatchMode: .ignore,
                enforceAppleMusicWritePolicy: true
            ),
            .skipped
        )
        XCTAssertTrue(unboundAtmosPlayer.actions.isEmpty)

        // 4. Confirmed same-track Atmos (bound ID) pauses cleanly even when track property rate differs
        let boundAtmosPlayer = TestDACPlayer(music, volume: 50)
        boundAtmosPlayer.currentID = "atmos-1"
        boundAtmosPlayer.sampleRate = 96_000
        let boundAtmosSession = session(boundAtmosPlayer)
        XCTAssertEqual(
            boundAtmosSession.pause(
                snapshot: nil,
                scriptRate: nil,
                ticket: .init(),
                expectedTrackIdentifier: "atmos-1",
                expectedSampleRate: nil,
                sampleRateMatchMode: .ignore,
                enforceAppleMusicWritePolicy: true
            ),
            .paused("atmos-1")
        )
        XCTAssertEqual(boundAtmosPlayer.actions, ["level 0", "pause"])
        finish(boundAtmosSession)

        // 5. Combined query exposes snapshot metadata (ID & rate) for Apple Music track-ID binding
        let combinedPlayer = TestDACPlayer(music, volume: 50)
        combinedPlayer.currentID = "persistent-99"
        combinedPlayer.sampleRate = 96_000
        let combinedSession = session(combinedPlayer)
        var capturedSnapshotID: String?
        combinedSession.queryRateAndSnapshotThenPauseIfNeeded { result, snapshot in
            XCTAssertEqual(result, .sampleRate(96_000))
            capturedSnapshotID = snapshot?.id
            return nil
        }
        XCTAssertEqual(capturedSnapshotID, "persistent-99")
    }

    func testCanBeginIsNonMutatingAndPreservesSingleReservationPerGeneration() {
        var history = DACSwitchHistory<String>()
        let first = token(generation: 1)

        XCTAssertFalse(history.canBegin(first, formatAlreadyApplied: true))
        XCTAssertTrue(history.canBegin(first, formatAlreadyApplied: false))
        XCTAssertTrue(history.begin(first, formatAlreadyApplied: false))
        XCTAssertFalse(history.canBegin(first, formatAlreadyApplied: false))
        XCTAssertFalse(history.begin(first, formatAlreadyApplied: false))

        let nextGeneration = token(generation: 2)
        XCTAssertTrue(history.canBegin(nextGeneration, formatAlreadyApplied: false))
        history.verifiedWrite(first)
        XCTAssertTrue(history.begin(nextGeneration, formatAlreadyApplied: false))
    }
}
