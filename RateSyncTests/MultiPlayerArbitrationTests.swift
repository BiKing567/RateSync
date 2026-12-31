//
//  MultiPlayerArbitrationTests.swift
//  RateSyncTests
//
//  Created by Vincent Neo on 1/5/22.
//

import XCTest
import CoreAudio

final class MultiPlayerArbitrationTests: XCTestCase {

    let controlledDeviceID: AudioObjectID = 128
    let otherDeviceID: AudioObjectID = 99

    // MARK: - Process Filtering & Deduplication

    func testDeduplicatesMultipleProcessesForSamePlayer() {
        let processes = [
            AudioProcessSnapshot(
                pid: 101,
                bundleIdentifier: "com.spotify.client",
                isRunningOutput: true,
                outputDeviceIDs: [controlledDeviceID]
            ),
            AudioProcessSnapshot(
                pid: 102,
                bundleIdentifier: "com.spotify.client",
                isRunningOutput: true,
                outputDeviceIDs: [controlledDeviceID]
            )
        ]

        let result = MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(
            processes: processes,
            controlledDeviceID: controlledDeviceID
        )

        XCTAssertEqual(result.count, 1)
        XCTAssertTrue(result.contains("com.spotify.client"))
    }

    func testCogParticipatesInRegisteredOutputAndMultiPlayerArbitration() {
        let cog = PlayerProfile.cog.bundleIdentifier
        let processes = [
            AudioProcessSnapshot(
                pid: 151,
                bundleIdentifier: cog,
                isRunningOutput: true,
                outputDeviceIDs: [controlledDeviceID]
            ),
            AudioProcessSnapshot(
                pid: 152,
                bundleIdentifier: "com.spotify.client",
                isRunningOutput: true,
                outputDeviceIDs: [controlledDeviceID]
            )
        ]

        let active = MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(
            processes: processes,
            controlledDeviceID: controlledDeviceID
        )
        XCTAssertEqual(active, [cog, "com.spotify.client"])

        let action = MultiPlayerArbitrationPolicy.evaluate(
            activeOutputPlayers: active,
            playbackStatuses: [cog: .playing, "com.spotify.client": .playing],
            supportedSampleRates: [44_100, 48_000, 96_000],
            previousWasMultiPlayer: false
        )
        XCTAssertEqual(action, .multiPlayerConflict(targetRate: 48_000, isSupportedByDevice: true))
    }

    func testIgnoresNonRegisteredProcesses() {
        let processes = [
            AudioProcessSnapshot(
                pid: 201,
                bundleIdentifier: "com.apple.Safari",
                isRunningOutput: true,
                outputDeviceIDs: [controlledDeviceID]
            ),
            AudioProcessSnapshot(
                pid: 202,
                bundleIdentifier: "com.google.Chrome",
                isRunningOutput: true,
                outputDeviceIDs: [controlledDeviceID]
            ),
            AudioProcessSnapshot(
                pid: 203,
                bundleIdentifier: "com.apple.systemsoundserverd",
                isRunningOutput: true,
                outputDeviceIDs: [controlledDeviceID]
            )
        ]

        let result = MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(
            processes: processes,
            controlledDeviceID: controlledDeviceID
        )

        XCTAssertTrue(result.isEmpty)
    }

    func testIgnoresProcessesOutputtingToOtherDevices() {
        let processes = [
            AudioProcessSnapshot(
                pid: 301,
                bundleIdentifier: "com.apple.Music",
                isRunningOutput: true,
                outputDeviceIDs: [otherDeviceID] // Outputting to headphones, not controlled DAC
            ),
            AudioProcessSnapshot(
                pid: 302,
                bundleIdentifier: "com.spotify.client",
                isRunningOutput: true,
                outputDeviceIDs: [controlledDeviceID]
            )
        ]

        let result = MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(
            processes: processes,
            controlledDeviceID: controlledDeviceID
        )

        XCTAssertEqual(result, ["com.spotify.client"])
    }

    func testIgnoresProcessesNotRunningOutput() {
        let processes = [
            AudioProcessSnapshot(
                pid: 401,
                bundleIdentifier: "com.apple.Music",
                isRunningOutput: false,
                outputDeviceIDs: [controlledDeviceID]
            )
        ]

        let result = MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(
            processes: processes,
            controlledDeviceID: controlledDeviceID
        )

        XCTAssertTrue(result.isEmpty)
    }

    // MARK: - Arbitration Actions

    func testNoRegisteredPlayerPlayingKeepsCurrent() {
        let action = MultiPlayerArbitrationPolicy.evaluate(
            activeOutputPlayers: [],
            playbackStatuses: [:],
            supportedSampleRates: [44_100, 48_000, 96_000],
            previousWasMultiPlayer: false
        )

        if case .keepCurrent = action {
            // Success
        } else {
            XCTFail("Expected .keepCurrent but got \(action)")
        }
    }

    func testSinglePlayerPlayingFollowsSinglePlayerMode() {
        let action = MultiPlayerArbitrationPolicy.evaluate(
            activeOutputPlayers: ["com.apple.Music"],
            playbackStatuses: ["com.apple.Music": .playing],
            supportedSampleRates: [44_100, 48_000, 96_000],
            previousWasMultiPlayer: false
        )

        XCTAssertEqual(
            action,
            .singlePlayer(bundleIdentifier: "com.apple.Music", isTransitionFromMultiPlayer: false)
        )
    }

    func testPausedPlayerWithRunningStreamDoesNotCountAsPlaying() {
        let action = MultiPlayerArbitrationPolicy.evaluate(
            activeOutputPlayers: ["com.spotify.client"],
            playbackStatuses: ["com.spotify.client": .paused],
            supportedSampleRates: [44_100, 48_000, 96_000],
            previousWasMultiPlayer: false
        )

        if case .keepCurrent = action {
            // Paused player means 0 active playing players -> keep current rate, no extra switch.
        } else {
            XCTFail("Expected .keepCurrent when player is paused, got \(action)")
        }
    }

    func testTwoPlayersPlayingSwitchesTo48kHzWhenSupported() {
        let action = MultiPlayerArbitrationPolicy.evaluate(
            activeOutputPlayers: ["com.apple.Music", "com.spotify.client"],
            playbackStatuses: [
                "com.apple.Music": .playing,
                "com.spotify.client": .playing
            ],
            supportedSampleRates: [44_100, 48_000, 96_000],
            previousWasMultiPlayer: false
        )

        XCTAssertEqual(
            action,
            .multiPlayerConflict(targetRate: 48_000, isSupportedByDevice: true)
        )
    }

    func testTwoPlayersPlayingPreservesFormatWhenDeviceLacks48kHz() {
        // Device only supports 44.1, 88.2, 96 kHz (no 48 kHz support)
        let action = MultiPlayerArbitrationPolicy.evaluate(
            activeOutputPlayers: ["com.apple.Music", "com.spotify.client"],
            playbackStatuses: [
                "com.apple.Music": .playing,
                "com.spotify.client": .playing
            ],
            supportedSampleRates: [44_100, 88_200, 96_000],
            previousWasMultiPlayer: false
        )

        XCTAssertEqual(
            action,
            .multiPlayerConflict(targetRate: 48_000, isSupportedByDevice: false)
        )
    }

    func testUnknownPlaybackStatePreservesCurrentFormat() {
        // Player output is active but state cannot be determined -> wait for confirmation, keep current format
        let action = MultiPlayerArbitrationPolicy.evaluate(
            activeOutputPlayers: ["com.tencent.QQMusicMac"],
            playbackStatuses: ["com.tencent.QQMusicMac": .unknown],
            supportedSampleRates: [44_100, 48_000, 96_000],
            previousWasMultiPlayer: false
        )

        if case .keepCurrent(let reason) = action {
            XCTAssertTrue(reason.contains("cannot be determined"))
        } else {
            XCTFail("Expected .keepCurrent when state cannot be read, got \(action)")
        }
    }

    func testTransitionFromMultipleToSingleSignalsReevaluation() {
        // Apple Music and Spotify were both playing; now Spotify paused.
        let action = MultiPlayerArbitrationPolicy.evaluate(
            activeOutputPlayers: ["com.apple.Music", "com.spotify.client"],
            playbackStatuses: [
                "com.apple.Music": .playing,
                "com.spotify.client": .paused
            ],
            supportedSampleRates: [44_100, 48_000, 96_000],
            previousWasMultiPlayer: true
        )

        XCTAssertEqual(
            action,
            .singlePlayer(bundleIdentifier: "com.apple.Music", isTransitionFromMultiPlayer: true)
        )
    }

    // MARK: - Full End-to-End Acceptance Scenario

    func testCompleteAcceptanceScenario() {
        let supportedRates: [Double] = [44_100, 48_000, 88_200, 96_000, 192_000]

        // 1. Apple Music plays 96 kHz
        let step1Action = MultiPlayerArbitrationPolicy.evaluate(
            activeOutputPlayers: ["com.apple.Music"],
            playbackStatuses: ["com.apple.Music": .playing],
            supportedSampleRates: supportedRates,
            previousWasMultiPlayer: false
        )
        XCTAssertEqual(step1Action, .singlePlayer(bundleIdentifier: "com.apple.Music", isTransitionFromMultiPlayer: false))

        // 2. Spotify joins playing -> 2 players active -> output switches to 48 kHz
        let step2Action = MultiPlayerArbitrationPolicy.evaluate(
            activeOutputPlayers: ["com.apple.Music", "com.spotify.client"],
            playbackStatuses: [
                "com.apple.Music": .playing,
                "com.spotify.client": .playing
            ],
            supportedSampleRates: supportedRates,
            previousWasMultiPlayer: false
        )
        XCTAssertEqual(step2Action, .multiPlayerConflict(targetRate: 48_000, isSupportedByDevice: true))

        // 3. Pause Spotify -> Apple Music remains -> immediate match back to 96 kHz without song change
        let step3Action = MultiPlayerArbitrationPolicy.evaluate(
            activeOutputPlayers: ["com.apple.Music", "com.spotify.client"],
            playbackStatuses: [
                "com.apple.Music": .playing,
                "com.spotify.client": .paused
            ],
            supportedSampleRates: supportedRates,
            previousWasMultiPlayer: true
        )
        XCTAssertEqual(step3Action, .singlePlayer(bundleIdentifier: "com.apple.Music", isTransitionFromMultiPlayer: true))

        // 4. Both pause -> 0 players playing -> keep current format (96 kHz preserved, no extra switch)
        let step4Action = MultiPlayerArbitrationPolicy.evaluate(
            activeOutputPlayers: ["com.apple.Music", "com.spotify.client"],
            playbackStatuses: [
                "com.apple.Music": .paused,
                "com.spotify.client": .paused
            ],
            supportedSampleRates: supportedRates,
            previousWasMultiPlayer: false
        )
        if case .keepCurrent = step4Action {
            // Preserves 96 kHz
        } else {
            XCTFail("Step 4: expected .keepCurrent when both paused, got \(step4Action)")
        }
    }

    // MARK: - Regression Tests for Arbitration Call Chain (P1 & P2s)

    /// [P1] Multiple evaluations within the 1-second stabilization window must not cancel
    /// the running stabilization timer or leave the device stuck at previous sample rate.
    func testP1_RepeatedEvaluationsWithinStabilizationWindowDoNotInvalidateTimer() {
        let tracker = MultiPlayerArbitrationTracker()

        // 1. Initial detection of multi-player conflict
        let q1 = tracker.beginQuery()
        XCTAssertEqual(q1, 1)

        // Conflict confirmed by first query -> schedules timer at version 1
        let (firstScheduled, v1) = tracker.scheduleStabilization(targetRate: 48_000)
        XCTAssertTrue(firstScheduled, "First conflict evaluation must schedule a stabilization timer")
        XCTAssertTrue(tracker.isStabilizationScheduled)
        XCTAssertEqual(v1, 1)

        // 2. Second evaluation occurs within 1 second (e.g. at 300ms)
        let q2 = tracker.beginQuery()
        XCTAssertEqual(q2, 2)

        // Late result from q1 arrives after q2 started -> discarded as stale
        XCTAssertFalse(tracker.isQueryResultValid(queryGen: q1))

        // q2 result arrives -> valid
        XCTAssertTrue(tracker.isQueryResultValid(queryGen: q2))

        // Duplicate conflict confirmation must NOT reschedule or cancel running timer
        let (secondScheduled, v2) = tracker.scheduleStabilization(targetRate: 48_000)
        XCTAssertFalse(secondScheduled, "Duplicate confirmation must not start a second timer")
        XCTAssertTrue(tracker.isStabilizationScheduled, "Existing stabilization timer must remain active")
        XCTAssertEqual(v1, v2, "State version must not change on duplicate conflict confirmation")

        // 3. Stabilization timer fires after delay
        let activePlayers: Set<String> = ["com.apple.Music", "com.spotify.client"]
        let canCommit = tracker.canCommitStabilization(timerVersion: v1, activeOutputPlayers: activePlayers)
        XCTAssertTrue(canCommit, "Stabilization timer must be valid to commit when active players >= 2")

        let committed = tracker.commitStabilization(timerVersion: v1)
        XCTAssertTrue(committed)
        XCTAssertTrue(tracker.isConflictActive)
        XCTAssertFalse(tracker.isStabilizationScheduled, "Stabilization flag must be cleared on execution")
    }

    /// [P2-New] Pause or state change cancels stabilization, advances stateVersion,
    /// and rejects any delayed timer callbacks.
    func testP2_PauseOrStateChangeAdvancesStateVersionAndRejectsPreviousTimer() {
        let tracker = MultiPlayerArbitrationTracker()

        // 1. Conflict scheduled at version 1
        let (scheduled, v1) = tracker.scheduleStabilization(targetRate: 48_000)
        XCTAssertTrue(scheduled)
        XCTAssertEqual(v1, 1)

        // 2. Player reports pause -> cancels stabilization and advances stateVersion
        tracker.cancelStabilization(reason: "player paused")
        XCTAssertFalse(tracker.isStabilizationScheduled)
        XCTAssertEqual(tracker.stateVersion, 2, "cancelStabilization must bump stateVersion")

        // 3. Delayed timer callback for version 1 attempts commit -> must be rejected
        let activePlayers: Set<String> = ["com.apple.Music", "com.spotify.client"]
        let canCommit = tracker.canCommitStabilization(timerVersion: v1, activeOutputPlayers: activePlayers)
        XCTAssertFalse(canCommit, "Stale timer version must be rejected by canCommitStabilization")

        let committed = tracker.commitStabilization(timerVersion: v1)
        XCTAssertFalse(committed, "commitStabilization must fail for stale timer version")
        XCTAssertFalse(tracker.isConflictActive)
    }

    /// [P2-New] Stabilization timer expiration must abort if a player has reported pause/stop
    /// even if Core Audio process output stream hasn't closed yet.
    func testP2_StabilizationTimerAbortsWhenPlayerReportsPauseWhileAudioStreamStillRunning() {
        let tracker = MultiPlayerArbitrationTracker()

        // 1. Conflict scheduled at version 1
        let (scheduled, v1) = tracker.scheduleStabilization(targetRate: 48_000)
        XCTAssertTrue(scheduled)

        // 2. CoreAudio still reports 2 audio streams (buffer draining):
        let activeStreams: Set<String> = ["com.apple.Music", "com.spotify.client"]

        // But Spotify has already reported pause in its playback record:
        let records: [String: PlayerPlaybackRecordSnapshot] = [
            "com.apple.Music": PlayerPlaybackRecordSnapshot(bundleIdentifier: "com.apple.Music", isPlaying: true),
            "com.spotify.client": PlayerPlaybackRecordSnapshot(bundleIdentifier: "com.spotify.client", isPlaying: false)
        ]

        // 3. Timer checks eligibility before committing:
        let canCommit = tracker.canCommitStabilization(
            timerVersion: v1,
            activeOutputPlayers: activeStreams,
            records: records
        )
        XCTAssertFalse(canCommit, "Must not commit 48 kHz when an active output player has reported isPlaying == false")

        // Once cancelled, conflict is not active
        tracker.cancelStabilization(reason: "condition not met")
        XCTAssertFalse(tracker.isConflictActive)
    }

    /// [P2-New] Unsupported 48 kHz DAC must not leave conflict marked active,
    /// and subsequent switch to a supported DAC must properly trigger 48 kHz stabilization.
    func testP2_UnsupportedRateDoesNotLeaveConflictActiveAndAllowsNewDACSwitch() {
        let tracker = MultiPlayerArbitrationTracker()
        let initialPlayers: Set<String> = ["com.apple.Music", "com.spotify.client"]

        // 1. Initial detection of conflict on DAC 1 (unsupported 48 kHz)
        let (scheduled1, v1) = tracker.scheduleStabilization(targetRate: 48_000, players: initialPlayers)
        XCTAssertTrue(scheduled1)

        // Timer fires for DAC 1, but device does not support 48 kHz
        let canCommit1 = tracker.canCommitStabilization(timerVersion: v1, activeOutputPlayers: initialPlayers)
        XCTAssertTrue(canCommit1)

        // Ending stabilization timer:
        tracker.endStabilizationTimer(timerVersion: v1)
        // Device write fails or is unsupported -> must reset conflict:
        tracker.resetConflict()
        XCTAssertFalse(tracker.isConflictActive, "isConflictActive must remain false when DAC rejects/lacks 48 kHz")

        // 2. User switches to DAC 2 which supports 48 kHz
        // New DAC must NOT be rejected by a stale isConflictActive flag!
        let (scheduled2, v2) = tracker.scheduleStabilization(targetRate: 48_000, players: initialPlayers)
        XCTAssertTrue(scheduled2, "New DAC supporting 48 kHz must successfully schedule stabilization")
        XCTAssertEqual(v2, tracker.stateVersion)

        // DAC 2 timer fires and succeeds:
        let canCommit2 = tracker.canCommitStabilization(timerVersion: v2, activeOutputPlayers: initialPlayers)
        XCTAssertTrue(canCommit2)
        tracker.endStabilizationTimer(timerVersion: v2)
        tracker.markConflictActive()
        XCTAssertTrue(tracker.isConflictActive, "isConflictActive should only be set after verified write")
    }

    /// [P2-New] Playback member set change during stabilization waiting window must invalidate
    /// old timer and reject commit for the unconfirmed player set.
    func testP2_ActivePlayerMemberChangeInvalidatesStabilizationAndRejectsStaleSet() {
        let tracker = MultiPlayerArbitrationTracker()
        let initialPlayers: Set<String> = ["com.apple.Music", "com.spotify.client"]

        // 1. Stabilization scheduled for Music + Spotify
        let (scheduled, v1) = tracker.scheduleStabilization(targetRate: 48_000, players: initialPlayers)
        XCTAssertTrue(scheduled)
        XCTAssertEqual(v1, 1)

        // 2. While waiting, Spotify drops out and QQ Music joins
        let changedPlayers: Set<String> = ["com.apple.Music", "com.tencent.QQMusicMac"]
        let memberChanged = tracker.updateActiveOutputPlayers(changedPlayers)
        XCTAssertTrue(memberChanged)
        XCTAssertFalse(tracker.isStabilizationScheduled, "Member change must cancel waiting stabilization")
        XCTAssertEqual(tracker.stateVersion, 2, "Member change must advance stateVersion")

        // 3. Delayed timer callback for version 1 attempts commit for the changed players -> rejected!
        let canCommit = tracker.canCommitStabilization(timerVersion: v1, activeOutputPlayers: changedPlayers)
        XCTAssertFalse(canCommit, "Must not commit 48 kHz when active players mismatch scheduled players")

        let timerEnded = tracker.endStabilizationTimer(timerVersion: v1)
        XCTAssertFalse(timerEnded)
        XCTAssertFalse(tracker.isConflictActive)

        // 4. Also verify scheduleStabilization with a changed set cancels old and reschedules
        let (rescheduled1, v3) = tracker.scheduleStabilization(targetRate: 48_000, players: initialPlayers)
        XCTAssertTrue(rescheduled1)

        // Duplicate call with SAME set does not reschedule:
        let (duplicate, _) = tracker.scheduleStabilization(targetRate: 48_000, players: initialPlayers)
        XCTAssertFalse(duplicate, "Duplicate call with same player set must not reschedule")

        // Call with DIFFERENT set reschedules with new version:
        let (rescheduled2, v5) = tracker.scheduleStabilization(targetRate: 48_000, players: changedPlayers)
        XCTAssertTrue(rescheduled2, "Call with different player set must reschedule fresh window")
        XCTAssertNotEqual(v3, v5)
        XCTAssertEqual(tracker.scheduledPlayers, changedPlayers)
    }

    /// [P2-2] Track events from players outputting to another audio device must be rejected
    /// before initiating format recognition, preventing them from hijacking the controlled DAC.
    func testP2_OtherDevicePlayerDoesNotHijackControlledDevice() {
        let processes = [
            AudioProcessSnapshot(
                pid: 1001,
                bundleIdentifier: "com.spotify.client",
                isRunningOutput: true,
                outputDeviceIDs: [controlledDeviceID] // Playing to DAC
            ),
            AudioProcessSnapshot(
                pid: 1002,
                bundleIdentifier: "com.apple.Music",
                isRunningOutput: true,
                outputDeviceIDs: [otherDeviceID] // Playing to AirPods
            )
        ]

        // Spotify on controlled DAC must be accepted
        let acceptSpotify = MultiPlayerArbitrationPolicy.shouldAcceptTrackEvent(
            forControlledDeviceID: controlledDeviceID,
            playerBundleIdentifier: "com.spotify.client",
            processes: processes
        )
        XCTAssertTrue(acceptSpotify)

        // Apple Music on AirPods must be rejected for the controlled DAC
        let acceptAppleMusic = MultiPlayerArbitrationPolicy.shouldAcceptTrackEvent(
            forControlledDeviceID: controlledDeviceID,
            playerBundleIdentifier: "com.apple.Music",
            processes: processes
        )
        XCTAssertFalse(acceptAppleMusic, "Apple Music event from another device must not be accepted for controlled DAC")

        // Controlled device active players should contain only Spotify
        let activePlayers = MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(
            processes: processes,
            controlledDeviceID: controlledDeviceID
        )
        XCTAssertEqual(activePlayers, ["com.spotify.client"])
    }

    /// [P2-3] When all playback processes stop, in-flight queries must be invalidated upfront
    /// so delayed query returns cannot switch output to 48 kHz.
    func testP2_InFlightQueryInvalidatedWhenProcessesBecomeEmpty() {
        let tracker = MultiPlayerArbitrationTracker()

        // 1. Query dispatched
        let queryGen = tracker.beginQuery()
        XCTAssertEqual(queryGen, 1)

        // 2. Both players stop playback -> empty active processes
        tracker.handleEmptyProcesses()
        XCTAssertFalse(tracker.isStabilizationScheduled)
        XCTAssertFalse(tracker.isConflictActive)

        // 3. Delayed async query result arrives -> must be rejected
        let isValid = tracker.isQueryResultValid(queryGen: queryGen)
        XCTAssertFalse(isValid, "Delayed query result must be rejected after empty processes event")
    }

    /// [P2-4] Playback cache must validate PID identity, launchDate, and freshness TTL.
    /// Mismatched PID, stale age, or pre-launch date must return invalid (triggering .unknown).
    func testP2_PlaybackRecordValidation_PIDMismatchAndStaleCache() {
        let now = Date()
        let appLaunchDate = now.addingTimeInterval(-60) // App launched 1 min ago

        // 1. Fresh, matching PID, after launch date -> valid
        let valid = PlayerPlaybackRecordValidator.isValid(
            recordPID: 2001,
            recordTimestamp: now.addingTimeInterval(-2), // 2s old
            activeProcessPIDs: [2001],
            appProcessID: 2001,
            appLaunchDate: appLaunchDate,
            now: now,
            maxFreshness: 15.0
        )
        XCTAssertTrue(valid)

        // 2. Stale cache (>15s old) -> invalid
        let stale = PlayerPlaybackRecordValidator.isValid(
            recordPID: 2001,
            recordTimestamp: now.addingTimeInterval(-20), // 20s old
            activeProcessPIDs: [2001],
            appProcessID: 2001,
            appLaunchDate: appLaunchDate,
            now: now,
            maxFreshness: 15.0
        )
        XCTAssertFalse(stale, "Record older than maxFreshness must be rejected")

        // 3. PID mismatch (app restarted with PID 2002, record has old PID 2001) -> invalid
        let pidMismatch = PlayerPlaybackRecordValidator.isValid(
            recordPID: 2001,
            recordTimestamp: now.addingTimeInterval(-1),
            activeProcessPIDs: [2002],
            appProcessID: 2002,
            appLaunchDate: appLaunchDate,
            now: now,
            maxFreshness: 15.0
        )
        XCTAssertFalse(pidMismatch, "Mismatched PID must be rejected")

        // 4. Record predates application launch date -> invalid
        let preLaunch = PlayerPlaybackRecordValidator.isValid(
            recordPID: 2001,
            recordTimestamp: appLaunchDate.addingTimeInterval(-10), // Captured before current app launched
            activeProcessPIDs: [2001],
            appProcessID: 2001,
            appLaunchDate: appLaunchDate,
            now: now,
            maxFreshness: 15.0
        )
        XCTAssertFalse(preLaunch, "Record predating app launch must be rejected")
    }

    func testHelperActivityCannotRestoreAnUnverifiedCachedTrack() {
        for player in [PlayerProfile.neteaseMusic, PlayerProfile.qqMusic] {
            let bundleID = player.bundleIdentifier
            let spotify = PlayerProfile.spotify.bundleIdentifier
            let helper = "com.bilibili.bilibiliPC.helper"
            let playerPID: pid_t = 2001
            let processes = [
                AudioProcessSnapshot(pid: playerPID, bundleIdentifier: bundleID, isRunningOutput: true, outputDeviceIDs: [controlledDeviceID]),
                AudioProcessSnapshot(pid: 2002, bundleIdentifier: spotify, isRunningOutput: true, outputDeviceIDs: [controlledDeviceID]),
                AudioProcessSnapshot(pid: 2003, bundleIdentifier: helper, isRunningOutput: true, outputDeviceIDs: [controlledDeviceID])
            ]
            let activePlayers = MultiPlayerArbitrationPolicy.registeredPlayersWithActiveOutput(
                processes: processes,
                controlledDeviceID: controlledDeviceID
            )
            XCTAssertEqual(activePlayers, [bundleID, spotify])

            let snapshots: [(bundleID: String?, pid: pid_t?, isPlaying: Bool?, isSameTrack: Bool, status: PlayerPlaybackStatus)] = [
                (nil, nil, nil, false, .unknown),
                (helper, 2003, true, false, .unknown),
                (helper, playerPID, true, true, .unknown),
                (bundleID, 2004, true, true, .unknown),
                (bundleID, playerPID, nil, true, .unknown),
                (bundleID, playerPID, false, true, .paused),
                (bundleID, playerPID, true, false, .unknown),
                (bundleID, playerPID, true, true, .playing)
            ]
            for snapshot in snapshots {
                let status = PlayerPlaybackRecordValidator.statusFromLiveSnapshot(
                    recordBundleIdentifier: bundleID,
                    recordPID: playerPID,
                    recordIsPlaying: true,
                    recordTimestamp: Date(timeIntervalSince1970: 100),
                    liveBundleIdentifier: snapshot.bundleID,
                    livePID: snapshot.pid,
                    liveIsPlaying: snapshot.isPlaying,
                    isSameTrack: snapshot.isSameTrack,
                    now: Date(timeIntervalSince1970: 200)
                )
                XCTAssertEqual(status, snapshot.status, bundleID)
                let action = MultiPlayerArbitrationPolicy.evaluate(
                    activeOutputPlayers: activePlayers,
                    playbackStatuses: [bundleID: status, spotify: .paused],
                    supportedSampleRates: [48_000, 88_200, 192_000],
                    previousWasMultiPlayer: true
                )
                if snapshot.status == .playing {
                    XCTAssertEqual(action, .singlePlayer(bundleIdentifier: bundleID, isTransitionFromMultiPlayer: true))
                } else if case .keepCurrent = action {
                    continue
                } else {
                    XCTFail("Unverified or paused playback changed arbitration for \(bundleID): \(action)")
                }
            }
        }
    }

    /// [P2-5] Device hardware verification: if setNominalSampleRate fails or readback
    /// nominal rate does not match target, verification must fail and prevent reporting success.
    func testP2_HardwareVerificationRejectionDoesNotPublishTargetRate() {
        // Driver setNominalSampleRate returns false
        let setFailed = DeviceFormatVerification.isSampleRateApplied(
            targetRate: 48_000,
            nominalRate: 96_000,
            rateSetOk: false
        )
        XCTAssertFalse(setFailed, "Failed setNominalSampleRate must not report success")

        // Driver returned true, but hardware silently kept 96 kHz
        let silentReject = DeviceFormatVerification.isSampleRateApplied(
            targetRate: 48_000,
            nominalRate: 96_000,
            rateSetOk: true
        )
        XCTAssertFalse(silentReject, "Readback nominal rate mismatch must reject application")

        // Driver returned true and nominal rate read back as 48 kHz
        let applied = DeviceFormatVerification.isSampleRateApplied(
            targetRate: 48_000,
            nominalRate: 48_000,
            rateSetOk: true
        )
        XCTAssertTrue(applied, "Matching confirmed nominal rate must succeed")
    }

    func testPollingRetriesAnUnknownStateUntilThePlayerIsConfirmed() {
        let player = PlayerProfile.spotify.bundleIdentifier
        let players: Set<String> = [player]
        func needsQuery(_ statuses: [String: PlayerPlaybackStatus], pending: Bool = false) -> Bool {
            PlaybackWriteAuthorityPolicy.needsPollingQuery(
                activePlayers: players, evaluatedPlayers: players, statuses: statuses, isPending: pending
            )
        }
        XCTAssertTrue(needsQuery([:]))
        XCTAssertTrue(needsQuery([player: .unknown]))
        XCTAssertFalse(needsQuery([player: .unknown], pending: true))
        XCTAssertFalse(needsQuery([player: .playing]))
        XCTAssertFalse(needsQuery([player: .paused]))
    }

    func testSecondOutputRevokesSinglePlayerAuthorityBeforeItsNotification() {
        let spotify = PlayerProfile.spotify.bundleIdentifier
        let players: Set<String> = [spotify, PlayerProfile.neteaseMusic.bundleIdentifier]
        XCTAssertFalse(PlaybackWriteAuthorityPolicy.canWrite(
            targetBundleIdentifier: spotify, activePlayers: players, evaluatedPlayers: [spotify],
            confirmedSinglePlayer: spotify, isArbitrationPending: false, playbackStatus: .playing
        ))
        XCTAssertTrue(PlaybackWriteAuthorityPolicy.needsPollingQuery(
            activePlayers: players, evaluatedPlayers: [spotify], statuses: [spotify: .playing], isPending: false
        ))
    }

    func testForeignOutputRequiresLiveEvidenceEvenForARecentPlayingRecord() {
        XCTAssertNil(PlayerPlaybackRecordValidator.recentStatus(isFresh: true, isPlaying: true, hasOtherAudioSource: true))
        XCTAssertEqual(PlayerPlaybackRecordValidator.recentStatus(isFresh: true, isPlaying: false, hasOtherAudioSource: true), .paused)
        XCTAssertNil(PlayerPlaybackRecordValidator.recentStatus(isFresh: false, isPlaying: true, hasOtherAudioSource: false))
    }

    func testVerifiedPeerRetainsOnlyRecentExplicitPause() {
        let now = Date(timeIntervalSince1970: 100)
        for player in [PlayerProfile.qqMusic, PlayerProfile.neteaseMusic] {
            for (age, expected): (TimeInterval, PlayerPlaybackStatus) in [(15, .paused), (15.001, .unknown)] {
                let status = PlayerPlaybackRecordValidator.statusFromLiveSnapshot(
                    recordBundleIdentifier: player.bundleIdentifier, recordPID: 101, recordIsPlaying: false,
                    recordTimestamp: now.addingTimeInterval(-age),
                    liveBundleIdentifier: PlayerProfile.spotify.bundleIdentifier, livePID: 102, liveIsPlaying: true,
                    isSameTrack: false, now: now
                )
                XCTAssertEqual(status, expected, "\(player.bundleIdentifier), age \(age)")
            }
        }
    }

    func testStrictLiveEvidenceRejectsPeerPauseInferenceButAcceptsTargetPause() {
        let now = Date(timeIntervalSince1970: 100)
        for player in [PlayerProfile.qqMusic, PlayerProfile.neteaseMusic] {
            func status(liveBundle: String, livePID: pid_t, playing: Bool, strict: Bool) -> PlayerPlaybackStatus {
                PlayerPlaybackRecordValidator.statusFromLiveSnapshot(
                    recordBundleIdentifier: player.bundleIdentifier, recordPID: 101, recordIsPlaying: false,
                    recordTimestamp: now.addingTimeInterval(-5),
                    liveBundleIdentifier: liveBundle, livePID: livePID, liveIsPlaying: playing,
                    isSameTrack: false, requiresLiveEvidence: strict, now: now
                )
            }
            let peer = PlayerProfile.spotify.bundleIdentifier
            XCTAssertEqual(status(liveBundle: peer, livePID: 102, playing: true, strict: false), .paused)
            XCTAssertEqual(status(liveBundle: peer, livePID: 102, playing: true, strict: true), .unknown)
            XCTAssertEqual(status(liveBundle: player.bundleIdentifier, livePID: 101, playing: false, strict: true), .paused)
            XCTAssertEqual(status(liveBundle: player.bundleIdentifier, livePID: 101, playing: false, strict: false), .paused)
        }
    }

    func testResidentHelperStartingOutputInvalidatesTheEvaluationForThatDevice() {
        let deviceID: AudioObjectID = 1
        let music = AudioProcessSnapshot(pid: 10, bundleIdentifier: PlayerProfile.neteaseMusic.bundleIdentifier,
                                         isRunningOutput: true, outputDeviceIDs: [deviceID])
        func helper(outputs: Bool, device: AudioObjectID) -> AudioProcessSnapshot {
            AudioProcessSnapshot(pid: 20, bundleIdentifier: "com.bilibili.helper",
                                 isRunningOutput: outputs, outputDeviceIDs: [device])
        }
        func outputPIDs(_ process: AudioProcessSnapshot) -> Set<pid_t> {
            PlaybackWriteAuthorityPolicy.activeOutputPIDs(in: [music, process], on: deviceID)
        }
        let queriedAt = Date(timeIntervalSince1970: 10)
        let idle = outputPIDs(helper(outputs: false, device: deviceID))
        func isCurrent(with process: AudioProcessSnapshot) -> Bool {
            PlaybackWriteAuthorityPolicy.isEvaluationCurrent(
                evaluatedAt: queriedAt, evaluatedOutputPIDs: idle, activeOutputPIDs: outputPIDs(process), now: queriedAt
            )
        }
        XCTAssertFalse(isCurrent(with: helper(outputs: true, device: deviceID)))
        XCTAssertTrue(isCurrent(with: helper(outputs: true, device: 2)))
    }

    func testAnExpiredPauseOrPlayEvaluationIsPolledAgainWithTheSameStreams() {
        let player = PlayerProfile.spotify.bundleIdentifier
        let checkedAt = Date(timeIntervalSince1970: 10)
        let age = PlaybackWriteAuthorityPolicy.maxEvaluationAge
        let recentlyChecked = PlaybackWriteAuthorityPolicy.isEvaluationCurrent(
            evaluatedAt: checkedAt, evaluatedOutputPIDs: [20], activeOutputPIDs: [20],
            now: checkedAt.addingTimeInterval(age - 1)
        )
        let expired = PlaybackWriteAuthorityPolicy.isEvaluationCurrent(
            evaluatedAt: checkedAt, evaluatedOutputPIDs: [20], activeOutputPIDs: [20],
            now: checkedAt.addingTimeInterval(age)
        )
        for status: PlayerPlaybackStatus in [.paused, .playing] {
            XCTAssertFalse(PlaybackWriteAuthorityPolicy.needsPollingQuery(
                activePlayers: [player], evaluatedPlayers: [player], statuses: [player: status],
                isPending: false, isEvaluationCurrent: recentlyChecked
            ))
            XCTAssertTrue(PlaybackWriteAuthorityPolicy.needsPollingQuery(
                activePlayers: [player], evaluatedPlayers: [player], statuses: [player: status],
                isPending: false, isEvaluationCurrent: expired
            ))
        }
    }

    func testPausedPlayerWithRetainedOutputCannotWriteFormat() {
        XCTAssertFalse(
            PlaybackWriteAuthorityPolicy.canWrite(
                targetBundleIdentifier: "com.spotify.client",
                activePlayers: ["com.spotify.client"],
                evaluatedPlayers: ["com.spotify.client"],
                confirmedSinglePlayer: "com.spotify.client",
                isArbitrationPending: false,
                playbackStatus: .paused
            )
        )
    }

    func testFreshPlayingPlayerWithConfirmedAuthorityCanWriteFormat() {
        XCTAssertTrue(
            PlaybackWriteAuthorityPolicy.canWrite(
                targetBundleIdentifier: "com.spotify.client",
                activePlayers: ["com.spotify.client"],
                evaluatedPlayers: ["com.spotify.client"],
                confirmedSinglePlayer: "com.spotify.client",
                isArbitrationPending: false,
                playbackStatus: .playing
            )
        )
    }

    func testUnregisteredBilibiliActivityCannotAuthorizeRegisteredPlayerWrite() {
        XCTAssertFalse(
            PlaybackWriteAuthorityPolicy.canWrite(
                targetBundleIdentifier: "com.netease.163music",
                activePlayers: ["com.bilibili.player"],
                evaluatedPlayers: ["com.bilibili.player"],
                confirmedSinglePlayer: "com.netease.163music",
                isArbitrationPending: false,
                playbackStatus: .playing
            )
        )
    }

    func testPlayerTrackIdentityRejectsSameMetadataWithDifferentTrackIDOrSampleRate() {
        let oldVersion = PlayerTrackIdentity(
            playerTrackID: "AM-96K",
            title: "Same Song",
            artist: "Same Artist",
            album: "Same Album",
            sampleRate: 96_000
        )
        let newVersionDifferentID = PlayerTrackIdentity(
            playerTrackID: "AM-48K",
            title: "Same Song",
            artist: "Same Artist",
            album: "Same Album",
            sampleRate: 48_000
        )
        XCTAssertFalse(
            PlayerTrackIdentity.matches(
                expected: oldVersion,
                live: newVersionDifferentID,
                requiresMatchingSampleRate: true
            )
        )

        let oldNoID = PlayerTrackIdentity(
            playerTrackID: nil,
            title: "Same Song",
            artist: " ",
            album: nil,
            durationMicros: 240_000_000,
            sampleRate: 96_000
        )
        let newNoIDChangedRate = PlayerTrackIdentity(
            playerTrackID: nil,
            title: "Same Song",
            artist: nil,
            album: "",
            durationMicros: 240_000_000,
            sampleRate: 48_000
        )
        XCTAssertFalse(
            PlayerTrackIdentity.matches(
                expected: oldNoID,
                live: newNoIDChangedRate,
                requiresMatchingSampleRate: true
            )
        )
        XCTAssertTrue(
            PlayerTrackIdentity.matches(
                expected: oldNoID,
                live: newNoIDChangedRate,
                requiresMatchingSampleRate: false
            )
        )

        let liveDifferentDuration = PlayerTrackIdentity(
            playerTrackID: nil,
            title: "Same Song",
            artist: nil,
            album: nil,
            durationMicros: 185_000_000,
            sampleRate: 96_000
        )
        XCTAssertFalse(
            PlayerTrackIdentity.matches(
                expected: oldNoID,
                live: liveDifferentDuration,
                requiresMatchingSampleRate: false
            )
        )

        let atmosMatchedID = PlayerTrackIdentity(
            playerTrackID: "AM-ATMOS-1",
            title: "Spatial Song",
            artist: "Artist",
            album: "Album",
            sampleRate: 44_100
        )
        XCTAssertTrue(
            PlayerTrackIdentity.matches(
                expected: PlayerTrackIdentity(
                    playerTrackID: "AM-ATMOS-1",
                    title: "Spatial Song",
                    artist: "Artist",
                    album: "Album",
                    sampleRate: 48_000
                ),
                live: atmosMatchedID,
                requiresMatchingSampleRate: false
            )
        )
    }

    func testAppleMusicOutputParserExtractsTrackIDAndMetadata() {
        let sep = "\u{1F}"
        let parsed = PlayerAppleScriptOutputParser.parseAppleMusicPlaybackState(
            "playing\(sep)96000\(sep)PERSISTENT-123\(sep)Track Name\(sep)Artist Name\(sep)Album Name"
        )
        XCTAssertEqual(
            parsed,
            .playing(
                sampleRate: 96_000,
                trackIdentifier: "PERSISTENT-123",
                title: "Track Name",
                artist: "Artist Name",
                album: "Album Name"
            )
        )

        let missingRate = PlayerAppleScriptOutputParser.parseAppleMusicPlaybackState(
            "playing\(sep)missing value\(sep)PERSISTENT-456\(sep)Song\(sep)\(sep)Album"
        )
        XCTAssertEqual(
            missingRate,
            .playing(
                sampleRate: nil,
                trackIdentifier: "PERSISTENT-456",
                title: "Song",
                artist: nil,
                album: "Album"
            )
        )

        XCTAssertEqual(PlayerAppleScriptOutputParser.parseAppleMusicPlaybackState("not playing"), .notPlaying)
        XCTAssertEqual(PlayerAppleScriptOutputParser.parseAppleMusicPlaybackState("invalid-value"), .unavailable)
    }

    func testSpotifyOutputParserExtractsTrackIDAndMetadata() {
        let sep = "\u{1F}"
        let playing = PlayerAppleScriptOutputParser.parseSpotifyPlaybackState(
            "playing\(sep)spotify:track:abc123\(sep)Song Title\(sep)Artist Name\(sep)Album Name"
        )
        XCTAssertEqual(
            playing,
            SpotifyPlaybackStateSnapshot(
                status: .playing,
                trackIdentifier: "spotify:track:abc123",
                title: "Song Title",
                artist: "Artist Name",
                album: "Album Name"
            )
        )
        XCTAssertEqual(
            PlayerAppleScriptOutputParser.parseSpotifyPlaybackState("paused")?.status,
            .paused
        )
        XCTAssertEqual(
            PlayerAppleScriptOutputParser.parseSpotifyPlaybackState("stopped")?.status,
            .stopped
        )
        XCTAssertEqual(PlayerAppleScriptOutputParser.parseAppleMusicPlaybackState("changing"), .unavailable)
        XCTAssertNil(PlayerAppleScriptOutputParser.parseSpotifyPlaybackState("changing"))
    }

    func testSampleRateMatchModesHandleDecoderFallbackAndAtmosProperly() {
        let candidate = PlayerTrackIdentity(
            playerTrackID: nil,
            title: "Same Label",
            artist: "Artist",
            album: "Album",
            sampleRate: 96_000
        )
        let missingRateLive = PlayerTrackIdentity(
            playerTrackID: "ID-A",
            title: "Same Label",
            artist: "Artist",
            album: "Album",
            sampleRate: nil
        )
        let mismatchRateLive = PlayerTrackIdentity(
            playerTrackID: "ID-B",
            title: "Same Label",
            artist: "Artist",
            album: "Album",
            sampleRate: 48_000
        )
        let matchingRateLive = PlayerTrackIdentity(
            playerTrackID: "ID-A",
            title: "Same Label",
            artist: "Artist",
            album: "Album",
            sampleRate: 96_000
        )

        XCTAssertTrue(PlayerTrackIdentity.matches(expected: candidate, live: missingRateLive, sampleRateMatchMode: .rejectMismatchIfReported))
        XCTAssertFalse(PlayerTrackIdentity.matches(expected: candidate, live: mismatchRateLive, sampleRateMatchMode: .rejectMismatchIfReported))
        XCTAssertTrue(PlayerTrackIdentity.matches(expected: candidate, live: matchingRateLive, sampleRateMatchMode: .rejectMismatchIfReported))

        XCTAssertFalse(PlayerTrackIdentity.matches(expected: candidate, live: missingRateLive, sampleRateMatchMode: .requireExact))
        XCTAssertTrue(PlayerTrackIdentity.matches(expected: candidate, live: mismatchRateLive, sampleRateMatchMode: .ignore))
    }

    func testAppleMusicFormatPolicyMatchModeAndLiveWriteVerification() {
        let now = Date()
        let pcmFormatLog = CMPlayerStats(
            sampleRate: 96_000,
            bitDepth: 24,
            date: now,
            isAppleMusicFormat: true,
            isDolbyAtmos: false,
            isSpatialAudio: false
        )
        let atmosLog = CMPlayerStats(
            sampleRate: 48_000,
            bitDepth: 24,
            date: now,
            isAppleMusicFormat: true,
            isDolbyAtmos: true,
            isSpatialAudio: false,
            trackIdentifier: "ATMOS-1"
        )
        let spatialLog = CMPlayerStats(
            sampleRate: 48_000,
            bitDepth: 24,
            date: now,
            isAppleMusicFormat: true,
            isDolbyAtmos: false,
            isSpatialAudio: true,
            trackIdentifier: "SPATIAL-1"
        )

        XCTAssertEqual(
            AppleMusicFormatPolicy.sampleRateMatchMode(for: .appleMusicFormatLog, format: pcmFormatLog),
            .rejectMismatchIfReported
        )
        XCTAssertEqual(
            AppleMusicFormatPolicy.sampleRateMatchMode(for: .decoderLog, format: pcmFormatLog),
            .rejectMismatchIfReported
        )
        XCTAssertEqual(
            AppleMusicFormatPolicy.sampleRateMatchMode(for: .appleMusicCurrentTrack, format: pcmFormatLog),
            .requireExact
        )
        XCTAssertEqual(
            AppleMusicFormatPolicy.sampleRateMatchMode(
                for: .appleMusicFormatLog,
                format: atmosLog,
                expectedTrackID: "ATMOS-1"
            ),
            .ignore
        )
        XCTAssertEqual(
            AppleMusicFormatPolicy.sampleRateMatchMode(
                for: .appleMusicFormatLog,
                format: spatialLog,
                expectedTrackID: "SPATIAL-1"
            ),
            .ignore
        )
        XCTAssertEqual(
            AppleMusicFormatPolicy.sampleRateMatchMode(
                for: .appleMusicFormatLog,
                format: atmosLog,
                expectedTrackID: "OTHER-TRACK"
            ),
            .rejectMismatchIfReported
        )

        let unboundCandidate = PlayerTrackIdentity(
            playerTrackID: nil,
            title: "Same Label",
            artist: "Artist",
            album: "Album",
            sampleRate: 96_000
        )
        let newTrackLive48 = PlayerTrackIdentity(
            playerTrackID: "ID-B",
            title: "Same Label",
            artist: "Artist",
            album: "Album",
            sampleRate: 48_000
        )
        XCTAssertEqual(
            AppleMusicFormatPolicy.verifyLiveWriteCandidate(
                expected: unboundCandidate,
                live: newTrackLive48,
                sampleRateMatchMode: .rejectMismatchIfReported
            ),
            .rejected
        )

        let discoveredIDMissingRate = PlayerTrackIdentity(
            playerTrackID: "ID-B",
            title: "Same Label",
            artist: "Artist",
            album: "Album",
            sampleRate: nil
        )
        XCTAssertEqual(
            AppleMusicFormatPolicy.verifyLiveWriteCandidate(
                expected: unboundCandidate,
                live: discoveredIDMissingRate,
                sampleRateMatchMode: .rejectMismatchIfReported
            ),
            .requiresEvidenceRecollection(discoveredTrackID: "ID-B")
        )

        let missingIDAndRateLive = PlayerTrackIdentity(
            playerTrackID: nil,
            title: "Same Label",
            artist: "Artist",
            album: "Album",
            sampleRate: nil
        )
        XCTAssertEqual(
            AppleMusicFormatPolicy.verifyLiveWriteCandidate(
                expected: unboundCandidate,
                live: missingIDAndRateLive,
                sampleRateMatchMode: .rejectMismatchIfReported
            ),
            .authorized
        )

        let boundRecollectedCandidate = PlayerTrackIdentity(
            playerTrackID: "ID-B",
            title: "Same Label",
            artist: "Artist",
            album: "Album",
            sampleRate: 88_200
        )
        XCTAssertEqual(
            AppleMusicFormatPolicy.verifyLiveWriteCandidate(
                expected: boundRecollectedCandidate,
                live: discoveredIDMissingRate,
                sampleRateMatchMode: .rejectMismatchIfReported
            ),
            .authorized
        )

        let atmosCandidate = PlayerTrackIdentity(
            playerTrackID: "ATMOS-1",
            title: "Same Label",
            artist: "Artist",
            album: "Album",
            sampleRate: 48_000
        )
        let liveProperty96 = PlayerTrackIdentity(
            playerTrackID: "ATMOS-1",
            title: "Same Label",
            artist: "Artist",
            album: "Album",
            sampleRate: 96_000
        )
        XCTAssertEqual(
            AppleMusicFormatPolicy.verifyLiveWriteCandidate(
                expected: atmosCandidate,
                live: liveProperty96,
                sampleRateMatchMode: .ignore
            ),
            .authorized
        )
        XCTAssertEqual(
            AppleMusicFormatPolicy.verifyLiveWriteCandidate(
                expected: PlayerTrackIdentity(
                    playerTrackID: nil,
                    title: "Same Label",
                    artist: "Artist",
                    album: "Album",
                    sampleRate: 48_000
                ),
                live: discoveredIDMissingRate,
                sampleRateMatchMode: .ignore
            ),
            .requiresEvidenceRecollection(discoveredTrackID: "ID-B")
        )
        XCTAssertEqual(
            AppleMusicFormatPolicy.verifyLiveWriteCandidate(
                expected: PlayerTrackIdentity(
                    playerTrackID: nil,
                    title: "Same Label",
                    artist: "Artist",
                    album: "Album",
                    sampleRate: 48_000
                ),
                live: PlayerTrackIdentity(
                    playerTrackID: "ID-B",
                    title: "Same Label",
                    artist: "Artist",
                    album: "Album",
                    sampleRate: 96_000
                ),
                sampleRateMatchMode: .ignore
            ),
            .requiresEvidenceRecollection(discoveredTrackID: "ID-B")
        )
        XCTAssertEqual(
            AppleMusicFormatPolicy.verifyLiveWriteCandidate(
                expected: atmosCandidate,
                live: PlayerTrackIdentity(
                    playerTrackID: "ATMOS-1",
                    title: "Same Label",
                    artist: "Artist",
                    album: "Album",
                    sampleRate: nil
                ),
                sampleRateMatchMode: .ignore
            ),
            .authorized
        )
        XCTAssertEqual(
            AppleMusicFormatPolicy.verifyLiveWriteCandidate(
                expected: PlayerTrackIdentity(
                    playerTrackID: nil,
                    title: "Same Label",
                    artist: "Artist",
                    album: "Album",
                    sampleRate: 48_000
                ),
                live: missingIDAndRateLive,
                sampleRateMatchMode: .ignore
            ),
            .authorized
        )
    }

    func testOutputDeviceSelectionPolicyReconcilesUnplugAndReplugWithoutLosingUID() {
        let usbUID = "USB-DAC-UID"
        let builtIn = OutputDeviceSelectionPolicy.CandidateDevice(id: 10, uid: "BuiltInSpeakerDeviceID")
        let usbOld = OutputDeviceSelectionPolicy.CandidateDevice(id: 42, uid: usbUID)
        let usbReplugged = OutputDeviceSelectionPolicy.CandidateDevice(id: 88, uid: usbUID)

        // Steady state: same device object ID remains present
        XCTAssertEqual(
            OutputDeviceSelectionPolicy.reconcile(
                savedDeviceUID: usbUID,
                currentSelectedID: 42,
                availableDevices: [builtIn, usbOld]
            ),
            .init(selectedDeviceID: 42, didChange: false)
        )

        // Unplugged: selected device drops back to nil (using default device), saved UID untouched
        XCTAssertEqual(
            OutputDeviceSelectionPolicy.reconcile(
                savedDeviceUID: usbUID,
                currentSelectedID: 42,
                availableDevices: [builtIn]
            ),
            .init(selectedDeviceID: nil, didChange: true)
        )

        // Replugged with new CoreAudio AudioObjectID: automatically rebinds to new ID
        XCTAssertEqual(
            OutputDeviceSelectionPolicy.reconcile(
                savedDeviceUID: usbUID,
                currentSelectedID: nil,
                availableDevices: [builtIn, usbReplugged]
            ),
            .init(selectedDeviceID: 88, didChange: true)
        )

        // Default Device mode (no saved UID): stays nil cleanly, clears stale selection if any
        XCTAssertEqual(
            OutputDeviceSelectionPolicy.reconcile(
                savedDeviceUID: nil,
                currentSelectedID: nil,
                availableDevices: [builtIn, usbReplugged]
            ),
            .init(selectedDeviceID: nil, didChange: false)
        )
        XCTAssertEqual(
            OutputDeviceSelectionPolicy.reconcile(
                savedDeviceUID: nil,
                currentSelectedID: 42,
                availableDevices: [builtIn]
            ),
            .init(selectedDeviceID: nil, didChange: true)
        )
    }

    // MARK: - Signal Probe & Arbitration

    func testSustainedSignalDetectsContinuousAudioAndRejectsTransientsOrDropouts() {
        let full = SignalWindow(observedFrames: 12_000, audibleFrames: 12_000, elapsed: 0.25)
        let quiet = SignalWindow(observedFrames: 12_000, audibleFrames: 0, elapsed: 0.25)
        let chime = SignalWindow(observedFrames: 12_000, audibleFrames: 3_000, elapsed: 0.25)
        let dropout = SignalWindow(observedFrames: 4_000, audibleFrames: 4_000, elapsed: 0.25)
        let missing = SignalWindow(observedFrames: 0, audibleFrames: 0, elapsed: 0.25)
        let invalid = SignalWindow(observedFrames: 12_000, audibleFrames: 12_001, elapsed: 0.25)

        let cases: [(String, [SignalWindow], Bool, Int)] = [
            ("continuous music", Array(repeating: full, count: 8), true, 8),
            ("brief chime", Array(repeating: quiet, count: 8) + [chime], false, 9),
            ("pause tail stops", Array(repeating: full, count: 3) + [quiet], false, 4),
            ("silence at end invalidates an earlier audible run", Array(repeating: full, count: 8) + [quiet], false, 9),
            ("callbacks go missing", Array(repeating: full, count: 6) + [missing] + [full, full], false, 8),
            ("sparse non-silent frames", Array(repeating: dropout, count: 10), false, 0),
            ("inconsistent frame counts", Array(repeating: invalid, count: 8), false, 0)
        ]

        for (name, windows, expectedSustained, expectedValidWindows) in cases {
            var detector = SustainedSignal(sampleRate: 48_000)
            for window in windows {
                _ = detector.observe(window)
            }
            XCTAssertEqual(detector.isSustained, expectedSustained, name)
            XCTAssertEqual(detector.validWindows, expectedValidWindows, name)
        }
    }

    func testSustainedSignalSupportsCustomMinimumRunForTapProbeWindow() {
        let full = SignalWindow(observedFrames: 12_000, audibleFrames: 12_000, elapsed: 0.25)
        let quiet = SignalWindow(observedFrames: 12_000, audibleFrames: 0, elapsed: 0.25)

        var detector = SustainedSignal(sampleRate: 48_000, minimumRun: 1.5)
        for _ in 0..<5 {
            XCTAssertEqual(detector.observe(full), .audible)
        }
        XCTAssertFalse(detector.isSustained)
        XCTAssertEqual(detector.observe(full), .audible)
        XCTAssertTrue(detector.isSustained)
        XCTAssertEqual(detector.longestAudibleTime, 1.5, accuracy: 0.0001)

        XCTAssertEqual(detector.observe(quiet), .quiet)
        XCTAssertFalse(detector.isSustained)
        XCTAssertEqual(detector.longestAudibleTime, 1.5, accuracy: 0.0001)

        // Quick live confirmation (0.20s minimumRun) confirms in a single 0.25s audible window
        // and rejects after two valid quiet windows (0.50s) without false promotion.
        var quickAudible = SustainedSignal(sampleRate: 48_000, minimumRun: 0.20)
        XCTAssertEqual(quickAudible.observe(full), .audible)
        XCTAssertTrue(quickAudible.isSustained)
        XCTAssertEqual(quickAudible.longestAudibleTime, 0.25, accuracy: 0.0001)

        var quickSilent = SustainedSignal(sampleRate: 48_000, minimumRun: 0.20)
        XCTAssertEqual(quickSilent.observe(quiet), .quiet)
        XCTAssertEqual(quickSilent.observe(quiet), .quiet)
        XCTAssertFalse(quickSilent.isSustained)
        XCTAssertEqual(quickSilent.validWindows, 2)
        XCTAssertEqual(quickSilent.longestAudibleTime, 0)
    }

    func testSignalProbeArbitrationPolicyOnlyPromotesUnknownWithSustainedAudible() {
        XCTAssertEqual(
            SignalProbeArbitrationPolicy.effectiveStatus(baseStatus: .unknown, signalVerdict: .sustainedAudible),
            .playing
        )
        XCTAssertEqual(
            SignalProbeArbitrationPolicy.effectiveStatus(baseStatus: .unknown, signalVerdict: .silent),
            .unknown
        )
        XCTAssertEqual(
            SignalProbeArbitrationPolicy.effectiveStatus(baseStatus: .unknown, signalVerdict: .unknown),
            .unknown
        )
        XCTAssertEqual(
            SignalProbeArbitrationPolicy.effectiveStatus(baseStatus: .unknown, signalVerdict: nil),
            .unknown
        )

        for status: PlayerPlaybackStatus in [.playing, .paused, .stopped] {
            for verdict: SignalProbeVerdict? in [.sustainedAudible, .silent, .unknown, nil] {
                XCTAssertEqual(
                    SignalProbeArbitrationPolicy.effectiveStatus(baseStatus: status, signalVerdict: verdict),
                    status
                )
            }
        }
    }

    func testSignalProbePendingQueuePreservesActiveProbeCoalescesDuplicatesAndRespectsInvalidation() {
        let store = SignalProbeCacheStore()
        var queue = SignalProbePendingQueue()

        let neteaseKey = SignalProbeKey(bundleIdentifier: "com.netease.163music", deviceID: controlledDeviceID, activeProcessIDs: [101])
        let qqKey = SignalProbeKey(bundleIdentifier: "com.tencent.QQMusicMac", deviceID: controlledDeviceID, activeProcessIDs: [201])
        let qqRestartedKey = SignalProbeKey(bundleIdentifier: "com.tencent.QQMusicMac", deviceID: controlledDeviceID, activeProcessIDs: [202])

        let neteaseToken = store.captureToken(for: neteaseKey)
        let qqToken = store.captureToken(for: qqKey)
        let qqRestartedToken = store.captureToken(for: qqRestartedKey)

        var received: [(String, SignalProbeVerdict)] = []
        queue.enqueueOrCoalesce(key: qqKey, deviceUID: "DAC-UID", token: qqToken, mode: .sustained) { received.append(("qq-1", $0)) }
        queue.enqueueOrCoalesce(key: qqKey, deviceUID: "DAC-UID", token: qqToken, mode: .sustained) { received.append(("qq-2", $0)) }
        queue.enqueueOrCoalesce(key: qqKey, deviceUID: "DAC-UID", token: qqToken, mode: .quickConfirmation) { received.append(("qq-quick-1", $0)) }
        queue.enqueueOrCoalesce(key: qqKey, deviceUID: "DAC-UID", token: qqToken, mode: .quickConfirmation) { received.append(("qq-quick-2", $0)) }
        queue.enqueueOrCoalesce(key: qqRestartedKey, deviceUID: "DAC-UID", token: qqRestartedToken, mode: .sustained) { received.append(("qq-restarted", $0)) }

        XCTAssertEqual(queue.entries.count, 3, "Duplicate key+token+mode must coalesce; distinct mode stays separate")
        XCTAssertEqual(queue.entries[0].mode, .sustained)
        XCTAssertEqual(queue.entries[0].completions.count, 2)
        XCTAssertEqual(queue.entries[1].mode, .quickConfirmation)
        XCTAssertEqual(queue.entries[1].completions.count, 2)
        XCTAssertTrue(store.isTokenCurrent(neteaseToken, for: neteaseKey), "Enqueuing QQ must not invalidate active NetEase token")

        // Invalidate only the restarted QQ PID entry before pop; original QQ entries remain intact.
        let cancelledOtherDevice = queue.removeMatching(bundleIdentifier: "com.tencent.QQMusicMac", deviceID: otherDeviceID)
        XCTAssertTrue(cancelledOtherDevice.isEmpty)
        XCTAssertEqual(queue.entries.count, 3)

        let firstPop = queue.popFirst()
        XCTAssertEqual(firstPop?.key, qqKey)
        XCTAssertEqual(firstPop?.mode, .sustained)
        for completion in firstPop?.completions ?? [] { completion(.sustainedAudible) }
        XCTAssertEqual(received.map(\.0), ["qq-1", "qq-2"])
        XCTAssertEqual(received.map(\.1), [.sustainedAudible, .sustainedAudible])

        let secondPop = queue.popFirst()
        XCTAssertEqual(secondPop?.key, qqKey)
        XCTAssertEqual(secondPop?.mode, .quickConfirmation)
        for completion in secondPop?.completions ?? [] { completion(.silent) }
        XCTAssertEqual(received.suffix(2).map(\.0), ["qq-quick-1", "qq-quick-2"])
        XCTAssertEqual(received.suffix(2).map(\.1), [.silent, .silent])

        // Device-wide invalidation drains remaining queued probes as unknown.
        let remainingCancelled = queue.removeMatching(deviceID: controlledDeviceID)
        XCTAssertEqual(remainingCancelled.count, 1)
        for completion in remainingCancelled { completion(.unknown) }
        XCTAssertTrue(queue.isEmpty)
        XCTAssertEqual(received.last?.0, "qq-restarted")
        XCTAssertEqual(received.last?.1, .unknown)
    }

    func testSignalProbeReadingPolicyRejectsStaleVerdictsAndUsesRealObservedTimestamp() {
        let nowUptime: TimeInterval = 500.0
        let netease = PlayerProfile.neteaseMusic.bundleIdentifier
        let qq = PlayerProfile.qqMusic.bundleIdentifier

        // Fresh reading (0.20s <= 0.35s) returns exact monotonic observedUptime without Date() or double subtraction.
        let fresh = SignalProbeReading(verdict: .sustainedAudible, observedUptime: nowUptime - 0.20)
        let freshTimestamp = SignalProbeReadingPolicy.confirmedPlayingTimestamp(
            for: netease, reading: fresh, nowUptime: nowUptime
        )
        XCTAssertNotNil(freshTimestamp)
        XCTAssertEqual(freshTimestamp ?? -1, 499.80, accuracy: 0.0001)

        // Near-boundary reading (0.34s <= 0.35s) is accepted with its exact observedUptime.
        let boundary = SignalProbeReading(verdict: .sustainedAudible, observedUptime: nowUptime - 0.34)
        let boundaryTimestamp = SignalProbeReadingPolicy.confirmedPlayingTimestamp(
            for: qq, reading: boundary, nowUptime: nowUptime
        )
        XCTAssertNotNil(boundaryTimestamp)
        XCTAssertEqual(boundaryTimestamp ?? -1, 499.66, accuracy: 0.0001)

        // Stale reading (> 0.35s, e.g. from before stabilization delay) must be rejected.
        let stale = SignalProbeReading(verdict: .sustainedAudible, observedUptime: nowUptime - 0.36)
        XCTAssertNil(SignalProbeReadingPolicy.confirmedPlayingTimestamp(
            for: netease, reading: stale, nowUptime: nowUptime
        ))
        let preStabilization = SignalProbeReading(verdict: .sustainedAudible, observedUptime: nowUptime - 1.2)
        XCTAssertNil(SignalProbeReadingPolicy.confirmedPlayingTimestamp(
            for: qq, reading: preStabilization, nowUptime: nowUptime
        ))

        // Future observedUptime (non-monotonic input) must be rejected.
        let future = SignalProbeReading(verdict: .sustainedAudible, observedUptime: nowUptime + 0.05)
        XCTAssertNil(SignalProbeReadingPolicy.confirmedPlayingTimestamp(
            for: netease, reading: future, nowUptime: nowUptime
        ))

        // Non-audible verdicts and non-audioQueueLogs players are never promoted.
        for verdict: SignalProbeVerdict in [.silent, .unknown] {
            XCTAssertNil(SignalProbeReadingPolicy.confirmedPlayingTimestamp(
                for: netease,
                reading: SignalProbeReading(verdict: verdict, observedUptime: nowUptime),
                nowUptime: nowUptime
            ))
        }
        XCTAssertNil(SignalProbeReadingPolicy.confirmedPlayingTimestamp(
            for: PlayerProfile.appleMusic.bundleIdentifier,
            reading: fresh,
            nowUptime: nowUptime
        ))
    }

    func testSignalProbeCacheStoreSilentBackoffAndInvalidation() {
        var store = SignalProbeCacheStore()
        let t0: TimeInterval = 2_000.0
        let key = SignalProbeKey(bundleIdentifier: "com.netease.163music", deviceID: controlledDeviceID, activeProcessIDs: [301])
        let otherPIDKey = SignalProbeKey(bundleIdentifier: "com.netease.163music", deviceID: controlledDeviceID, activeProcessIDs: [302])
        let otherDeviceKey = SignalProbeKey(bundleIdentifier: "com.netease.163music", deviceID: otherDeviceID, activeProcessIDs: [301])

        // 1st consecutive silent verdict -> 15s TTL.
        let token1 = store.captureToken(for: key)
        XCTAssertEqual(store.recordVerdict(.silent, for: key, token: token1, nowUptime: t0), 15.0)
        XCTAssertEqual(store.cachedReading(for: key, nowUptime: t0 + 14.9)?.verdict, .silent)
        XCTAssertNil(store.cachedReading(for: key, nowUptime: t0 + 15.0))

        // 2nd consecutive silent verdict -> backs off to 30s TTL.
        let t1 = t0 + 15.0
        XCTAssertEqual(store.recordVerdict(.silent, for: key, token: token1, nowUptime: t1), 30.0)
        XCTAssertEqual(store.cachedReading(for: key, nowUptime: t1 + 29.9)?.verdict, .silent)
        XCTAssertNil(store.cachedReading(for: key, nowUptime: t1 + 30.0))

        // 3rd consecutive silent verdict -> capped at 30s TTL.
        let t2 = t1 + 30.0
        XCTAssertEqual(store.recordVerdict(.silent, for: key, token: token1, nowUptime: t2), 30.0)

        // Quick confirmation bypasses normal phase-1 cache, while sustained hits it.
        XCTAssertEqual(store.cachedReading(for: key, nowUptime: t2 + 1.0, mode: .sustained)?.verdict, .silent)
        XCTAssertNil(store.cachedReading(for: key, nowUptime: t2 + 1.0, mode: .quickConfirmation))

        // PID change does not inherit old PID's silent cache or backoff streak.
        let otherPIDToken = store.captureToken(for: otherPIDKey)
        XCTAssertNil(store.cachedReading(for: otherPIDKey, nowUptime: t2 + 1.0))
        XCTAssertEqual(store.recordVerdict(.silent, for: otherPIDKey, token: otherPIDToken, nowUptime: t2 + 1.0), 15.0)

        // Another device remains unaffected by bundle+device invalidation on controlledDeviceID.
        let otherDeviceToken = store.captureToken(for: otherDeviceKey)
        XCTAssertEqual(store.recordVerdict(.silent, for: otherDeviceKey, token: otherDeviceToken, nowUptime: t2), 15.0)

        // Pause / track-change invalidation clears cache AND resets silent backoff back to 15s,
        // and invalidates any in-flight token captured before invalidation.
        store.invalidate(bundleIdentifier: "com.netease.163music", deviceID: controlledDeviceID)
        XCTAssertNil(store.cachedReading(for: key, nowUptime: t2 + 1.0))
        XCTAssertFalse(store.isTokenCurrent(token1, for: key))
        XCTAssertNil(store.recordVerdict(.sustainedAudible, for: key, token: token1, nowUptime: t2 + 1.0))
        XCTAssertEqual(store.cachedReading(for: otherDeviceKey, nowUptime: t2 + 1.0)?.verdict, .silent)

        let freshToken = store.captureToken(for: key)
        XCTAssertEqual(store.recordVerdict(.silent, for: key, token: freshToken, nowUptime: t2 + 2.0), 15.0)

        // Empty-match cooldown and tap-failure cooldown remain honored even in .quickConfirmation mode.
        let cooldownKey = SignalProbeKey(bundleIdentifier: "com.tencent.QQMusicMac", deviceID: controlledDeviceID, activeProcessIDs: [303])
        let cooldownToken = store.captureToken(for: cooldownKey)
        XCTAssertEqual(
            store.recordVerdict(
                .unknown,
                for: cooldownKey,
                token: cooldownToken,
                ttlOverride: SignalProbeCacheStore.emptyMatchCooldown,
                isCooldown: true,
                nowUptime: t2 + 2.0
            ),
            SignalProbeCacheStore.emptyMatchCooldown
        )
        XCTAssertEqual(store.cachedReading(for: cooldownKey, nowUptime: t2 + 10.0, mode: .quickConfirmation)?.verdict, .unknown)

        // Device-wide invalidation when activeOutputPlayers becomes empty clears all entries on controlledDeviceID.
        store.invalidate(deviceID: controlledDeviceID)
        XCTAssertNil(store.cachedReading(for: key, nowUptime: t2 + 2.5))
        XCTAssertNil(store.cachedReading(for: otherPIDKey, nowUptime: t2 + 2.5))
        XCTAssertNil(store.cachedReading(for: cooldownKey, nowUptime: t2 + 10.0, mode: .quickConfirmation))
        XCTAssertEqual(store.cachedReading(for: otherDeviceKey, nowUptime: t2 + 2.5)?.verdict, .silent)

        // Tap failure cooldown blocks both .sustained and .quickConfirmation until expiry.
        store.recordTapFailure(nowUptime: t2 + 3.0)
        XCTAssertEqual(store.cachedReading(for: otherDeviceKey, nowUptime: t2 + 10.0, mode: .quickConfirmation)?.verdict, .unknown)
        XCTAssertEqual(store.cachedReading(for: otherDeviceKey, nowUptime: t2 + 10.0, mode: .quickConfirmation)?.observedUptime, t2 + 3.0)
        store.clearTapFailure()
        XCTAssertEqual(store.cachedReading(for: otherDeviceKey, nowUptime: t2 + 10.0, mode: .sustained)?.verdict, .silent)
    }

    func testMockSignalProbeDualConcurrentQueueAndQuickConfirmationRevalidation() {
        final class MockQueuedSignalProbe: SignalActivityProbing {
            struct ActiveEntry {
                let key: SignalProbeKey
                let token: SignalProbeInvalidationToken
                let mode: SignalProbeMode
                var completions: [(SignalProbeVerdict) -> Void]
            }

            let maxConcurrentProbes = 2
            var nowUptime: TimeInterval = 5_000.0
            var store = SignalProbeCacheStore()
            var queue = SignalProbePendingQueue()
            var active: [SignalProbeKey: ActiveEntry] = [:]
            var startedCalls: [(key: SignalProbeKey, mode: SignalProbeMode)] = []
            var cancelledKeys: [SignalProbeKey] = []

            func cachedReading(
                for bundleIdentifier: String,
                deviceID: AudioObjectID,
                activeProcessIDs: Set<pid_t>,
                nowUptime: TimeInterval
            ) -> SignalProbeReading? {
                store.cachedReading(
                    for: SignalProbeKey(bundleIdentifier: bundleIdentifier, deviceID: deviceID, activeProcessIDs: activeProcessIDs),
                    nowUptime: nowUptime
                )
            }

            func probeIfNeeded(
                for bundleIdentifier: String,
                deviceID: AudioObjectID,
                deviceUID: String,
                activeProcessIDs: Set<pid_t>,
                mode: SignalProbeMode,
                completion: @escaping (SignalProbeVerdict) -> Void
            ) {
                let key = SignalProbeKey(bundleIdentifier: bundleIdentifier, deviceID: deviceID, activeProcessIDs: activeProcessIDs)
                if let cached = store.cachedReading(for: key, nowUptime: nowUptime, mode: mode) {
                    completion(cached.verdict)
                    return
                }
                let token = store.captureToken(for: key)
                if active[key] != nil {
                    active[key]?.completions.append(completion)
                    return
                }
                if active.count >= maxConcurrentProbes {
                    queue.enqueueOrCoalesce(key: key, deviceUID: deviceUID, token: token, mode: mode, completion: completion)
                    return
                }
                start(key: key, token: token, mode: mode, completions: [completion])
            }

            private func start(
                key: SignalProbeKey,
                token: SignalProbeInvalidationToken,
                mode: SignalProbeMode,
                completions: [(SignalProbeVerdict) -> Void]
            ) {
                startedCalls.append((key, mode))
                active[key] = ActiveEntry(key: key, token: token, mode: mode, completions: completions)
            }

            func completeActive(forKey key: SignalProbeKey, with verdict: SignalProbeVerdict) {
                guard let current = active.removeValue(forKey: key) else { return }
                store.recordVerdict(verdict, for: current.key, token: current.token, nowUptime: nowUptime)
                let final = store.isTokenCurrent(current.token, for: current.key) ? verdict : .unknown
                for completion in current.completions { completion(final) }
                startNextQueued()
            }

            private func startNextQueued() {
                while active.count < maxConcurrentProbes, let next = queue.popFirst() {
                    if let cached = store.cachedReading(for: next.key, nowUptime: nowUptime, mode: next.mode) {
                        let final = store.isTokenCurrent(next.token, for: next.key) ? cached.verdict : .unknown
                        for completion in next.completions { completion(final) }
                        continue
                    }
                    start(key: next.key, token: next.token, mode: next.mode, completions: next.completions)
                }
            }

            func invalidate(deviceID: AudioObjectID?) {
                store.invalidate(deviceID: deviceID)
                for completion in queue.removeMatching(deviceID: deviceID) { completion(.unknown) }
                let matchingKeys = active.keys.filter { deviceID == nil || $0.deviceID == deviceID }
                for key in matchingKeys {
                    guard let current = active.removeValue(forKey: key) else { continue }
                    cancelledKeys.append(key)
                    for completion in current.completions { completion(.unknown) }
                }
                startNextQueued()
            }

            func invalidate(bundleIdentifier: String, deviceID: AudioObjectID?) {
                store.invalidate(bundleIdentifier: bundleIdentifier, deviceID: deviceID)
                for completion in queue.removeMatching(bundleIdentifier: bundleIdentifier, deviceID: deviceID) { completion(.unknown) }
                let matchingKeys = active.keys.filter {
                    $0.bundleIdentifier == bundleIdentifier && (deviceID == nil || $0.deviceID == deviceID)
                }
                for key in matchingKeys {
                    guard let current = active.removeValue(forKey: key) else { continue }
                    cancelledKeys.append(key)
                    for completion in current.completions { completion(.unknown) }
                }
                startNextQueued()
            }
        }

        let probe = MockQueuedSignalProbe()
        let netease = PlayerProfile.neteaseMusic.bundleIdentifier
        let qq = PlayerProfile.qqMusic.bundleIdentifier
        let neteaseKey = SignalProbeKey(bundleIdentifier: netease, deviceID: controlledDeviceID, activeProcessIDs: [401])
        let qqKey = SignalProbeKey(bundleIdentifier: qq, deviceID: controlledDeviceID, activeProcessIDs: [402])
        let thirdKey = SignalProbeKey(bundleIdentifier: qq, deviceID: controlledDeviceID, activeProcessIDs: [403])
        var reevaluationCount = 0

        func simulateArbitrationEvaluation() {
            let players: [(String, Set<pid_t>)] = [(netease, [401]), (qq, [402])]
            for (player, pids) in players {
                if probe.cachedVerdict(for: player, deviceID: controlledDeviceID, activeProcessIDs: pids, nowUptime: probe.nowUptime) == nil {
                    probe.probeIfNeeded(for: player, deviceID: controlledDeviceID, deviceUID: "DAC", activeProcessIDs: pids) { verdict in
                        if verdict == .sustainedAudible {
                            reevaluationCount += 1
                            simulateArbitrationEvaluation()
                        }
                    }
                }
            }
        }

        // Dual-unknown evaluation starts NetEase and QQ CONCURRENTLY (no mutual cancellation, no serial wait).
        simulateArbitrationEvaluation()
        XCTAssertEqual(probe.active.count, 2)
        XCTAssertEqual(probe.startedCalls.map(\.key.bundleIdentifier), [netease, qq])
        XCTAssertTrue(probe.cancelledKeys.isEmpty)
        XCTAssertTrue(probe.queue.isEmpty)

        // A 3rd distinct key queues FIFO cleanly without cancelling either active probe.
        var thirdVerdicts: [SignalProbeVerdict] = []
        probe.probeIfNeeded(for: qq, deviceID: controlledDeviceID, deviceUID: "DAC", activeProcessIDs: [403], mode: .sustained) {
            thirdVerdicts.append($0)
        }
        XCTAssertEqual(probe.queue.entries.map(\.key), [thirdKey])
        XCTAssertTrue(probe.cancelledKeys.isEmpty)

        // Re-requesting an already-active key coalesces onto it.
        var coalescedQQ: [SignalProbeVerdict] = []
        probe.probeIfNeeded(for: qq, deviceID: controlledDeviceID, deviceUID: "DAC", activeProcessIDs: [402], mode: .quickConfirmation) {
            coalescedQQ.append($0)
        }
        XCTAssertEqual(probe.queue.entries.map(\.key), [thirdKey])
        XCTAssertEqual(probe.active[qqKey]?.completions.count, 2)

        // NetEase resolves .silent -> does NOT re-trigger arbitration, and dequeues the 3rd FIFO key.
        probe.completeActive(forKey: neteaseKey, with: .silent)
        XCTAssertEqual(reevaluationCount, 0)
        XCTAssertEqual(probe.startedCalls.map(\.key), [neteaseKey, qqKey, thirdKey])
        XCTAssertTrue(probe.queue.isEmpty)

        // Drain the 3rd key cleanly.
        probe.completeActive(forKey: thirdKey, with: .silent)
        XCTAssertEqual(thirdVerdicts, [.silent])

        // QQ resolves .sustainedAudible at t0 -> triggers 1 re-evaluation; NetEase hits .silent cache without re-probing.
        probe.completeActive(forKey: qqKey, with: .sustainedAudible)
        XCTAssertEqual(coalescedQQ, [.sustainedAudible])
        XCTAssertEqual(reevaluationCount, 1)
        XCTAssertEqual(probe.startedCalls.count, 3)

        // Fresh QQ reading (0.15s old) confirms playing timestamp; after 1.15s (e.g. post-stabilization delay) it is rejected.
        probe.nowUptime += 0.15
        let freshQQ = probe.cachedReading(for: qq, deviceID: controlledDeviceID, activeProcessIDs: [402], nowUptime: probe.nowUptime)
        XCTAssertEqual(
            SignalProbeReadingPolicy.confirmedPlayingTimestamp(for: qq, reading: freshQQ, nowUptime: probe.nowUptime),
            5_000.0
        )

        probe.nowUptime += 1.00 // 1.15s total age > 0.35s maxLiveAnswerAge
        let stalePhase1QQ = probe.cachedReading(for: qq, deviceID: controlledDeviceID, activeProcessIDs: [402], nowUptime: probe.nowUptime)
        XCTAssertEqual(stalePhase1QQ?.verdict, .sustainedAudible, "Phase-1 4.0s cache is still present")
        XCTAssertNil(SignalProbeReadingPolicy.confirmedPlayingTimestamp(for: qq, reading: stalePhase1QQ, nowUptime: probe.nowUptime))

        // .quickConfirmation bypasses >0.35s phase-1 cache and updates observedUptime when live audio continues.
        var quickConfirmVerdicts: [SignalProbeVerdict] = []
        probe.probeIfNeeded(for: qq, deviceID: controlledDeviceID, deviceUID: "DAC", activeProcessIDs: [402], mode: .quickConfirmation) {
            quickConfirmVerdicts.append($0)
        }
        XCTAssertEqual(probe.startedCalls.last?.key, qqKey)
        XCTAssertEqual(probe.startedCalls.last?.mode, .quickConfirmation)

        probe.nowUptime += 0.25 // 1st 0.25s live audible window
        probe.completeActive(forKey: qqKey, with: .sustainedAudible)
        XCTAssertEqual(quickConfirmVerdicts, [.sustainedAudible])
        let refreshedQQ = probe.cachedReading(for: qq, deviceID: controlledDeviceID, activeProcessIDs: [402], nowUptime: probe.nowUptime)
        XCTAssertEqual(refreshedQQ?.observedUptime, 5_001.40)
        XCTAssertEqual(
            SignalProbeReadingPolicy.confirmedPlayingTimestamp(for: qq, reading: refreshedQQ, nowUptime: probe.nowUptime),
            5_001.40
        )

        // .quickConfirmation also rejects cleanly if audio stopped before conflict confirmation.
        probe.nowUptime += 0.50 // 0.50s old > 0.35s
        var quickSilentVerdicts: [SignalProbeVerdict] = []
        probe.probeIfNeeded(for: qq, deviceID: controlledDeviceID, deviceUID: "DAC", activeProcessIDs: [402], mode: .quickConfirmation) {
            quickSilentVerdicts.append($0)
        }
        probe.nowUptime += 0.50 // 0.50s quick-confirmation window returns .silent
        probe.completeActive(forKey: qqKey, with: .silent)
        XCTAssertEqual(quickSilentVerdicts, [.silent])
        let silentQQ = probe.cachedReading(for: qq, deviceID: controlledDeviceID, activeProcessIDs: [402], nowUptime: probe.nowUptime)
        XCTAssertEqual(silentQQ?.verdict, .silent)
        XCTAssertEqual(silentQQ?.observedUptime, 5_002.40)
        XCTAssertNil(SignalProbeReadingPolicy.confirmedPlayingTimestamp(for: qq, reading: silentQQ, nowUptime: probe.nowUptime))
    }

    // MARK: - ProcessTapSignalProbe Integration Tests

    private final class FakeTapSession: ProcessTapSessionControlling {
        let sampleRate: Double
        private let lock = NSLock()
        private let isAudible: Bool
        private var lastUptime: TimeInterval?
        private(set) var stopCount = 0

        init(sampleRate: Double = 48_000, isAudible: Bool) {
            self.sampleRate = sampleRate
            self.isAudible = isAudible
        }

        func takeReading(at nowUptime: TimeInterval) -> TapReading? {
            lock.withLock {
                defer { lastUptime = nowUptime }
                guard let previous = lastUptime else {
                    return TapReading(observedFrames: 0, audibleFrames: 0)
                }
                let elapsed = max(0, nowUptime - previous)
                let frames = UInt64((elapsed * sampleRate).rounded())
                return TapReading(observedFrames: frames, audibleFrames: isAudible ? frames : 0)
            }
        }

        func stop() {
            lock.withLock { stopCount += 1 }
        }
    }

    func testProcessTapSignalProbeDeinitInvokesActiveAndQueuedCallbacksWithUnknown() {
        let lock = NSLock()
        var sessionsByObjectID: [AudioObjectID: FakeTapSession] = [:]
        var verdicts: [SignalProbeVerdict] = []
        let twoActiveStarted = XCTestExpectation(description: "Two active probe sessions created")
        var didFulfillStarted = false

        let env = ProcessTapSignalProbe.Environment(
            outputStreamCount: { _ in 1 },
            resolveProcessObjectIDs: { pids, _ in pids.sorted().map { AudioObjectID(10_000 + $0) } },
            sessionFactory: { objectIDs, _, _ in
                let session = FakeTapSession(isAudible: false)
                lock.withLock {
                    if let first = objectIDs.first {
                        sessionsByObjectID[first] = session
                    }
                    if sessionsByObjectID.count == 2 && !didFulfillStarted {
                        didFulfillStarted = true
                        twoActiveStarted.fulfill()
                    }
                }
                return session
            }
        )

        let group = DispatchGroup()
        var probe: ProcessTapSignalProbe? = ProcessTapSignalProbe(environment: env)
        let netease = PlayerProfile.neteaseMusic.bundleIdentifier
        let qq = PlayerProfile.qqMusic.bundleIdentifier

        for (bundleID, pid) in [(netease, pid_t(501)), (qq, pid_t(502)), (qq, pid_t(503))] {
            group.enter()
            probe?.probeIfNeeded(for: bundleID, deviceID: controlledDeviceID, deviceUID: "DAC", activeProcessIDs: [pid], mode: .sustained) { verdict in
                lock.withLock { verdicts.append(verdict) }
                group.leave()
            }
        }

        wait(for: [twoActiveStarted], timeout: 2.0)
        // Allow the 3rd request on the serial probeQueue to enqueue into pendingQueue.
        Thread.sleep(forTimeInterval: 0.05)

        probe = nil

        XCTAssertEqual(group.wait(timeout: .now() + 2.0), .success)
        lock.withLock {
            XCTAssertEqual(verdicts, [.unknown, .unknown, .unknown])
            XCTAssertEqual(sessionsByObjectID.count, 2)
            XCTAssertEqual(sessionsByObjectID[10_501]?.stopCount, 1)
            XCTAssertEqual(sessionsByObjectID[10_502]?.stopCount, 1)
        }
    }

    func testProcessTapSignalProbeDualConcurrentProbesAndThirdKeyFIFOQueue() {
        let lock = NSLock()
        var startedObjectIDs: [AudioObjectID] = []
        var sessionsByObjectID: [AudioObjectID: FakeTapSession] = [:]
        var completionOrder: [String] = []
        var verdictByLabel: [String: SignalProbeVerdict] = [:]
        var thirdStartedBeforeSecondFinished = false

        let env = ProcessTapSignalProbe.Environment(
            outputStreamCount: { _ in 1 },
            resolveProcessObjectIDs: { pids, _ in pids.sorted().map { AudioObjectID(10_000 + $0) } },
            sessionFactory: { objectIDs, _, _ in
                let objectID = objectIDs[0]
                let isAudible = (objectID == 10_511 || objectID == 10_513)
                let session = FakeTapSession(isAudible: isAudible)
                lock.withLock {
                    startedObjectIDs.append(objectID)
                    sessionsByObjectID[objectID] = session
                    if objectID == 10_513 && verdictByLabel["key2"] == nil {
                        thirdStartedBeforeSecondFinished = true
                    }
                }
                return session
            }
        )

        let probe = ProcessTapSignalProbe(environment: env)
        let netease = PlayerProfile.neteaseMusic.bundleIdentifier
        let qq = PlayerProfile.qqMusic.bundleIdentifier

        let exp1 = expectation(description: "Key 1 completes")
        let exp2 = expectation(description: "Key 2 completes")
        let exp3 = expectation(description: "Key 3 completes")

        probe.probeIfNeeded(for: netease, deviceID: controlledDeviceID, deviceUID: "DAC", activeProcessIDs: [511], mode: .sustained) { verdict in
            lock.withLock {
                completionOrder.append("key1")
                verdictByLabel["key1"] = verdict
            }
            exp1.fulfill()
        }
        probe.probeIfNeeded(for: qq, deviceID: controlledDeviceID, deviceUID: "DAC", activeProcessIDs: [512], mode: .sustained) { verdict in
            lock.withLock {
                completionOrder.append("key2")
                verdictByLabel["key2"] = verdict
            }
            exp2.fulfill()
        }
        probe.probeIfNeeded(for: qq, deviceID: controlledDeviceID, deviceUID: "DAC", activeProcessIDs: [513], mode: .quickConfirmation) { verdict in
            lock.withLock {
                completionOrder.append("key3")
                verdictByLabel["key3"] = verdict
            }
            exp3.fulfill()
        }

        wait(for: [exp1, exp2, exp3], timeout: 6.0)

        lock.withLock {
            XCTAssertEqual(startedObjectIDs, [10_511, 10_512, 10_513])
            XCTAssertEqual(verdictByLabel["key1"], .sustainedAudible)
            XCTAssertEqual(verdictByLabel["key2"], .silent)
            XCTAssertEqual(verdictByLabel["key3"], .sustainedAudible)
            XCTAssertTrue(thirdStartedBeforeSecondFinished)
            XCTAssertEqual(completionOrder, ["key1", "key3", "key2"])
            XCTAssertEqual(sessionsByObjectID[10_511]?.stopCount, 1)
            XCTAssertEqual(sessionsByObjectID[10_512]?.stopCount, 1)
            XCTAssertEqual(sessionsByObjectID[10_513]?.stopCount, 1)
        }
    }

    func testProcessTapSignalProbeQuickConfirmationBypassAndMidFlightInvalidation() {
        let lock = NSLock()
        var sessionCount = 0
        var lastSession: FakeTapSession?
        var midFlightSessionStarted: XCTestExpectation?

        let env = ProcessTapSignalProbe.Environment(
            outputStreamCount: { _ in 1 },
            resolveProcessObjectIDs: { pids, _ in pids.sorted().map { AudioObjectID(10_000 + $0) } },
            sessionFactory: { _, _, _ in
                let session = FakeTapSession(isAudible: true)
                lock.withLock {
                    sessionCount += 1
                    lastSession = session
                }
                midFlightSessionStarted?.fulfill()
                return session
            }
        )

        let probe = ProcessTapSignalProbe(environment: env)
        let netease = PlayerProfile.neteaseMusic.bundleIdentifier
        let qq = PlayerProfile.qqMusic.bundleIdentifier

        // 1. Sustained probe populates normal 4s cache.
        let sustainedExp = expectation(description: "Sustained probe completes")
        var sustainedVerdict: SignalProbeVerdict?
        probe.probeIfNeeded(for: netease, deviceID: controlledDeviceID, deviceUID: "DAC", activeProcessIDs: [601], mode: .sustained) { verdict in
            sustainedVerdict = verdict
            sustainedExp.fulfill()
        }
        wait(for: [sustainedExp], timeout: 4.0)
        XCTAssertEqual(sustainedVerdict, .sustainedAudible)

        let firstReading = probe.cachedReading(
            for: netease,
            deviceID: controlledDeviceID,
            activeProcessIDs: [601],
            nowUptime: ProcessInfo.processInfo.systemUptime
        )
        XCTAssertEqual(firstReading?.verdict, .sustainedAudible)

        // 2. Quick confirmation bypasses the fresh sustained cache and updates observedUptime.
        let quickExp = expectation(description: "Quick confirmation probe completes")
        var quickVerdict: SignalProbeVerdict?
        probe.probeIfNeeded(for: netease, deviceID: controlledDeviceID, deviceUID: "DAC", activeProcessIDs: [601], mode: .quickConfirmation) { verdict in
            quickVerdict = verdict
            quickExp.fulfill()
        }
        wait(for: [quickExp], timeout: 2.0)
        XCTAssertEqual(quickVerdict, .sustainedAudible)

        let secondReading = probe.cachedReading(
            for: netease,
            deviceID: controlledDeviceID,
            activeProcessIDs: [601],
            nowUptime: ProcessInfo.processInfo.systemUptime
        )
        XCTAssertEqual(secondReading?.verdict, .sustainedAudible)
        XCTAssertGreaterThan(secondReading?.observedUptime ?? 0, firstReading?.observedUptime ?? 0)
        XCTAssertEqual(lock.withLock { sessionCount }, 2)

        // 3. Mid-flight invalidation returns .unknown, stops session, and leaves cache nil.
        let midFlightCreated = expectation(description: "Mid-flight session created")
        midFlightSessionStarted = midFlightCreated
        let invalidatedExp = expectation(description: "Invalidated probe completes with .unknown")
        var invalidatedVerdict: SignalProbeVerdict?

        probe.probeIfNeeded(for: qq, deviceID: controlledDeviceID, deviceUID: "DAC", activeProcessIDs: [602], mode: .sustained) { verdict in
            invalidatedVerdict = verdict
            invalidatedExp.fulfill()
        }
        wait(for: [midFlightCreated], timeout: 2.0)
        midFlightSessionStarted = nil
        probe.invalidate(bundleIdentifier: qq, deviceID: controlledDeviceID)

        wait(for: [invalidatedExp], timeout: 2.0)
        XCTAssertEqual(invalidatedVerdict, .unknown)
        XCTAssertNil(probe.cachedReading(
            for: qq,
            deviceID: controlledDeviceID,
            activeProcessIDs: [602],
            nowUptime: ProcessInfo.processInfo.systemUptime
        ))

        // Confirm no stale verdict is recorded after invalidation.
        Thread.sleep(forTimeInterval: 0.35)
        XCTAssertNil(probe.cachedReading(
            for: qq,
            deviceID: controlledDeviceID,
            activeProcessIDs: [602],
            nowUptime: ProcessInfo.processInfo.systemUptime
        ))
        XCTAssertGreaterThanOrEqual(lock.withLock { lastSession?.stopCount ?? 0 }, 1)
    }

    // MARK: - Playback Output Snapshots

    func testPlaybackOutputIgnoresIdleProcessLifecycleAndRepeatedNotifications() {
        let cog = AudioProcessSnapshot(
            pid: 701, bundleIdentifier: PlayerProfile.cog.bundleIdentifier,
            isRunningOutput: true, outputDeviceIDs: [controlledDeviceID]
        )
        let initial = PlaybackOutputSnapshot(
            deviceID: controlledDeviceID,
            processes: [cog, idleAudioProcess(pid: 800)]
        )

        XCTAssertEqual(
            initial.processes,
            Set([PlaybackOutputSnapshot.OutputProcess(pid: 701, bundleIdentifier: PlayerProfile.cog.bundleIdentifier)])
        )
        XCTAssertEqual(
            PlaybackOutputSnapshot(deviceID: controlledDeviceID, processes: [idleAudioProcess(pid: 801), cog, idleAudioProcess(pid: 802)]),
            initial
        )
        XCTAssertEqual(
            PlaybackOutputSnapshot(deviceID: controlledDeviceID, processes: [cog, idleAudioProcess(pid: 803), idleAudioProcess(pid: 804)]),
            initial
        )
        XCTAssertTrue(PlaybackOutputSnapshot(deviceID: controlledDeviceID, processes: [idleAudioProcess(pid: 801)]).processes.isEmpty)
    }

    func testPlaybackOutputStabilizesOrderWithoutDroppingActivePlayers() {
        let cog = AudioProcessSnapshot(pid: 711, bundleIdentifier: PlayerProfile.cog.bundleIdentifier, isRunningOutput: true, outputDeviceIDs: [controlledDeviceID])
        let music = AudioProcessSnapshot(pid: 710, bundleIdentifier: PlayerProfile.appleMusic.bundleIdentifier, isRunningOutput: true, outputDeviceIDs: [controlledDeviceID])
        let qqMusic = AudioProcessSnapshot(pid: 709, bundleIdentifier: PlayerProfile.qqMusic.bundleIdentifier, isRunningOutput: true, outputDeviceIDs: [controlledDeviceID])
        let first = PlaybackOutputSnapshot(deviceID: controlledDeviceID, processes: [cog, music, qqMusic])
        let second = PlaybackOutputSnapshot(deviceID: controlledDeviceID, processes: [qqMusic, cog, music, qqMusic, cog])

        XCTAssertEqual(first, second)
        XCTAssertEqual(
            first.processes,
            Set([
                PlaybackOutputSnapshot.OutputProcess(pid: 709, bundleIdentifier: PlayerProfile.qqMusic.bundleIdentifier),
                PlaybackOutputSnapshot.OutputProcess(pid: 710, bundleIdentifier: PlayerProfile.appleMusic.bundleIdentifier),
                PlaybackOutputSnapshot.OutputProcess(pid: 711, bundleIdentifier: PlayerProfile.cog.bundleIdentifier)
            ])
        )
    }

    func testPlaybackOutputSeparatesDevicesAndUsesTheirActualOutputs() {
        let process = AudioProcessSnapshot(
            pid: 721, bundleIdentifier: PlayerProfile.cog.bundleIdentifier,
            isRunningOutput: true, outputDeviceIDs: [controlledDeviceID, otherDeviceID]
        )
        let onControlledDevice = PlaybackOutputSnapshot(deviceID: controlledDeviceID, processes: [process])
        let onOtherDevice = PlaybackOutputSnapshot(deviceID: otherDeviceID, processes: [process])
        let expected = Set([PlaybackOutputSnapshot.OutputProcess(pid: 721, bundleIdentifier: PlayerProfile.cog.bundleIdentifier)])

        XCTAssertNotEqual(onControlledDevice, onOtherDevice)
        XCTAssertEqual(onControlledDevice.processes, expected)
        XCTAssertEqual(onOtherDevice.processes, expected)
        XCTAssertTrue(PlaybackOutputSnapshot(deviceID: 777, processes: [process]).processes.isEmpty)
    }

    func testPlaybackOutputDistinguishesSamePIDWithDifferentBundlesAndMissingBundle() {
        let cog = AudioProcessSnapshot(pid: 731, bundleIdentifier: PlayerProfile.cog.bundleIdentifier, isRunningOutput: true, outputDeviceIDs: [controlledDeviceID])
        let unregistered = AudioProcessSnapshot(pid: 731, bundleIdentifier: "com.example.unregistered", isRunningOutput: true, outputDeviceIDs: [controlledDeviceID])
        let missingBundle = AudioProcessSnapshot(pid: 731, bundleIdentifier: nil, isRunningOutput: true, outputDeviceIDs: [controlledDeviceID])
        let snapshot = PlaybackOutputSnapshot(deviceID: controlledDeviceID, processes: [cog, unregistered, missingBundle, cog])

        XCTAssertEqual(
            snapshot.processes,
            Set([
                PlaybackOutputSnapshot.OutputProcess(pid: 731, bundleIdentifier: PlayerProfile.cog.bundleIdentifier),
                PlaybackOutputSnapshot.OutputProcess(pid: 731, bundleIdentifier: "com.example.unregistered"),
                PlaybackOutputSnapshot.OutputProcess(pid: 731, bundleIdentifier: nil)
            ])
        )
        XCTAssertNotEqual(
            PlaybackOutputSnapshot(deviceID: controlledDeviceID, processes: [cog]),
            PlaybackOutputSnapshot(deviceID: controlledDeviceID, processes: [unregistered])
        )
        XCTAssertNotEqual(
            PlaybackOutputSnapshot(deviceID: controlledDeviceID, processes: [cog]),
            PlaybackOutputSnapshot(deviceID: controlledDeviceID, processes: [missingBundle])
        )
        XCTAssertEqual(
            PlaybackOutputSnapshot(deviceID: controlledDeviceID, processes: [missingBundle, cog, unregistered]),
            snapshot
        )
    }

    func testPlaybackOutputTracksRealPauseResumeAndDeviceChanges() {
        let paused = AudioProcessSnapshot(
            pid: 741, bundleIdentifier: PlayerProfile.cog.bundleIdentifier,
            isRunningOutput: false, outputDeviceIDs: []
        )
        let playing = AudioProcessSnapshot(
            pid: 741, bundleIdentifier: PlayerProfile.cog.bundleIdentifier,
            isRunningOutput: true, outputDeviceIDs: [controlledDeviceID]
        )
        let resumed = AudioProcessSnapshot(
            pid: 741, bundleIdentifier: PlayerProfile.cog.bundleIdentifier,
            isRunningOutput: true, outputDeviceIDs: [controlledDeviceID]
        )
        let movedDevice = AudioProcessSnapshot(
            pid: 741, bundleIdentifier: PlayerProfile.cog.bundleIdentifier,
            isRunningOutput: true, outputDeviceIDs: [otherDeviceID]
        )
        let expected = Set([PlaybackOutputSnapshot.OutputProcess(pid: 741, bundleIdentifier: PlayerProfile.cog.bundleIdentifier)])

        let pausedSnapshot = PlaybackOutputSnapshot(deviceID: controlledDeviceID, processes: [paused, idleAudioProcess(pid: 801)])
        let playingSnapshot = PlaybackOutputSnapshot(deviceID: controlledDeviceID, processes: [playing])

        XCTAssertTrue(pausedSnapshot.processes.isEmpty)
        XCTAssertNotEqual(pausedSnapshot, playingSnapshot)
        XCTAssertEqual(playingSnapshot.processes, expected)
        XCTAssertEqual(PlaybackOutputSnapshot(deviceID: controlledDeviceID, processes: [resumed]), playingSnapshot)
        XCTAssertTrue(PlaybackOutputSnapshot(deviceID: controlledDeviceID, processes: [movedDevice]).processes.isEmpty)
        XCTAssertEqual(PlaybackOutputSnapshot(deviceID: otherDeviceID, processes: [movedDevice]).processes, expected)
    }

    private func idleAudioProcess(pid: pid_t) -> AudioProcessSnapshot {
        AudioProcessSnapshot(
            pid: pid,
            bundleIdentifier: PlayerProfile.cog.bundleIdentifier,
            isRunningOutput: false,
            outputDeviceIDs: []
        )
    }
}
