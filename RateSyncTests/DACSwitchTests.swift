import XCTest

final class DACSwitchTests: XCTestCase {
    private let music = PlayerProfile.appleMusic.bundleIdentifier
    private let spotify = PlayerProfile.spotify.bundleIdentifier

    private func fastGate(_ player: String, rate: Double = 96_000, source: RateSource = .appleMusicCurrentTrack,
                          enabled: Bool = true, initial: Bool = true, scanned: Bool = true,
                          repeated: Bool = false, evidence: CMPlayerStats? = nil) -> Bool {
        DACSwitchPolicy.allowsFastGate(enabled: enabled, initialSoloSwitch: initial, player: player,
                                      source: source, rate: rate, scannedForAtmos: scanned,
                                      repeatedScriptRate: repeated, formatEvidence: evidence,
                                      trackID: "current", title: "Current song")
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
        XCTAssertFalse(fastGate(music, scanned: false))
        XCTAssertFalse(fastGate(music, source: .decoderLog))
        XCTAssertFalse(fastGate(music, rate: 44_100))
        XCTAssertTrue(fastGate(music, rate: 44_100, repeated: true))
    }

    func testAtmosConflictingAndMismatchedEvidenceKeepNormalGate() {
        func evidence(_ id: String, rate: Double = 44_100, atmos: Bool = false) -> CMPlayerStats {
            CMPlayerStats(sampleRate: rate, bitDepth: nil, date: Date(), isAppleMusicFormat: true,
                          isDolbyAtmos: atmos, trackIdentifier: id)
        }
        XCTAssertFalse(fastGate(music, rate: 44_100, repeated: true, evidence: evidence("previous")))
        XCTAssertFalse(fastGate(music, rate: 44_100, repeated: true, evidence: evidence("current", atmos: true)))
        XCTAssertFalse(fastGate(music, rate: 44_100, repeated: true, evidence: evidence("current", rate: 96_000)))
        XCTAssertTrue(fastGate(music, rate: 44_100, evidence: evidence("current")))
    }

    func testRepeatedScriptRateRequiresTwoFreshRepliesInSameGeneration() {
        var evidence = DACScriptRateEvidence()
        evidence.observe(44_100, generation: 1)
        XCTAssertFalse(evidence.confirms(44_100, generation: 1))
        evidence.observe(44_100, generation: 2)
        XCTAssertFalse(evidence.confirms(44_100, generation: 2))
        evidence.observe(44_100, generation: 2)
        XCTAssertTrue(evidence.confirms(44_100, generation: 2))
        evidence.observe(96_000, generation: 2)
        XCTAssertFalse(evidence.confirms(44_100, generation: 2))
        XCTAssertFalse(evidence.confirms(96_000, generation: 2))
    }

    func testPauseWriteSettleRewindAndPlayExactlyOnce() {
        var state = DACSwitchState()
        XCTAssertFalse(state.ownsPause)
        XCTAssertFalse(state.advance(.settled))
        XCTAssertTrue(state.advance(.identified("native ID")))
        XCTAssertEqual(state.playerTrackID, "native ID")
        XCTAssertEqual(state.phase, .pausing)
        XCTAssertTrue(state.ownsPause)
        XCTAssertTrue(state.advance(.paused))
        XCTAssertEqual(state.phase, .writing)
        XCTAssertFalse(state.advance(.paused))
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
        XCTAssertFalse(state.consumesTrackEvent(isCurrent: true, isPlaying: false))
        XCTAssertTrue(state.advance(.identified("native ID")))
        for event in [DACSwitchState.Event.paused, .written(true), .settled] {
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
            for event in [DACSwitchState.Event.identified("native ID"), .paused, .written(true)] {
                XCTAssertTrue(state.advance(event))
            }
            XCTAssertTrue(state.advance(valid ? .settled : .cancelled))
            XCTAssertEqual(state.phase, .finished)
            XCTAssertFalse(state.advance(.settled))
        }
    }

    func testManualPlayAfterInternalPauseRelinquishesOwnership() {
        var state = DACSwitchState()
        XCTAssertTrue(state.advance(.identified("native ID")))
        XCTAssertTrue(state.consumesTrackEvent(isCurrent: true, isPlaying: false))
        XCTAssertTrue(state.advance(.paused))
        XCTAssertFalse(state.consumesTrackEvent(isCurrent: true, isPlaying: true))
        XCTAssertTrue(state.advance(.cancelled))
        XCTAssertFalse(state.advance(.written(true)))
    }

    func testTurningOffModeDuringAnAttemptRestoresPlaybackWithoutRewinding() {
        var state = DACSwitchState()
        XCTAssertTrue(state.advance(.identified("native ID"), enabled: false))
        XCTAssertEqual(state.phase, .finished)
        state = DACSwitchState()
        XCTAssertTrue(state.advance(.identified("native ID")))
        XCTAssertTrue(state.advance(.paused, enabled: false))
        XCTAssertEqual(state.phase, .recovering)
        state = DACSwitchState()
        for event in [DACSwitchState.Event.identified("native ID"), .paused, .written(true)] {
            XCTAssertTrue(state.advance(event))
        }
        XCTAssertTrue(state.advance(.settled, enabled: false))
        XCTAssertEqual(state.phase, .recovering)
    }

    func testUnsuccessfulIdentifyOrRefusedPauseNeverPlays() {
        for event in [DACSwitchState.Event.identified(""), .timeout] {
            var state = DACSwitchState()
            XCTAssertTrue(state.advance(event))
            XCTAssertEqual(state.phase, .finished)
            XCTAssertFalse(state.advance(.paused))
        }
        var state = DACSwitchState()
        XCTAssertTrue(state.advance(.identified("native ID")))
        XCTAssertTrue(state.advance(.skipped))
        XCTAssertEqual(state.phase, .finished)
        XCTAssertFalse(state.ownsPause)
    }

    func testFailedWriteAndTimeoutRecoverWithoutRewindingAndClearOwnership() {
        for failure in [DACSwitchState.Event.written(false), .timeout] {
            var state = DACSwitchState()
            for event in [DACSwitchState.Event.identified("native ID"), .paused, failure] {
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
            for event in [DACSwitchState.Event.identified("native ID"), .paused, .written(true),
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
            [.identified("id")],
            [.identified("id"), .paused, .written(true)],
            [.identified("id"), .paused, .written(true), .settled]
        ]
        for path in paths {
            var state = DACSwitchState()
            for event in path { XCTAssertTrue(state.advance(event)) }
            XCTAssertTrue(state.advance(.timeout))
            XCTAssertEqual(state.phase, .recovering)
            XCTAssertFalse(state.advance(.paused))
            XCTAssertFalse(state.advance(.settled))
            XCTAssertTrue(state.advance(.timeout))
            XCTAssertFalse(state.ownsPause)
            XCTAssertFalse(state.advance(.played(true)))
        }
    }
}
