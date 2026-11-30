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
            [.pauseReply("uncertain", succeeded: true, issuedTrackID: "native ID"), .played(true)],
            [.pauseReply("", succeeded: false, issuedTrackID: "native ID"), .played(true)],
            [.pauseReply("", succeeded: false, issuedTrackID: nil)], [.timeout],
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
