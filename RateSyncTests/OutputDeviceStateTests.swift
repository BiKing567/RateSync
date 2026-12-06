import Foundation
import XCTest

final class OutputDeviceStateTests: XCTestCase {

    // MARK: - TrackFormatCache

    func testTrackFormatCacheDefaultsAndClampsCapacity() {
        let defaultCache = TrackFormatCache<String>()
        XCTAssertEqual(TrackFormatCache<String>.defaultMaxEntries, 200)
        XCTAssertEqual(defaultCache.maxEntries, 200)

        let clampedCache = TrackFormatCache<String>(maxEntries: 0)
        XCTAssertEqual(clampedCache.maxEntries, 1)
    }

    func testRecordLockedResultPopulatesLockedAndConfirmedMatchWithFallbackSourceRate() {
        var cache = TrackFormatCache<String>()
        cache.recordLockedResult(
            "track-1",
            deviceUID: "dac-1",
            sampleRate: 96_000,
            bitDepth: 24,
            sourceSampleRate: nil,
            protecting: "track-1"
        )

        XCTAssertEqual(
            cache.lockedFormat(for: "track-1"),
            TrackFormatCache<String>.LockedFormat(
                sampleRate: 96_000,
                bitDepth: 24,
                deviceUID: "dac-1"
            )
        )
        XCTAssertEqual(
            cache.confirmedMatch(for: "track-1"),
            SteadyStatePollingPolicy.ConfirmedDeviceMatch(
                deviceUID: "dac-1",
                sampleRate: 96_000,
                bitDepth: 24,
                sourceSampleRate: 96_000
            )
        )
        XCTAssertTrue(cache.hasConfirmedFormat(for: "track-1"))
        XCTAssertFalse(cache.hasConfirmedFormat(for: "missing"))
    }

    func testFIFOEvictionRemovesOldestNonProtectedTrack() {
        var cache = TrackFormatCache<String>(maxEntries: 2)
        cache.recordLockedResult("t1", deviceUID: "dac", sampleRate: 44_100, bitDepth: 16, sourceSampleRate: 44_100, protecting: "t1")
        cache.recordLockedResult("t2", deviceUID: "dac", sampleRate: 48_000, bitDepth: 24, sourceSampleRate: 48_000, protecting: "t2")
        // t3 added while protecting t3 -> oldest (t1) should be evicted.
        cache.recordLockedResult("t3", deviceUID: "dac", sampleRate: 96_000, bitDepth: 24, sourceSampleRate: 96_000, protecting: "t3")

        XCTAssertNil(cache.lockedFormat(for: "t1"))
        XCTAssertNil(cache.confirmedMatch(for: "t1"))
        XCTAssertNotNil(cache.lockedFormat(for: "t2"))
        XCTAssertNotNil(cache.lockedFormat(for: "t3"))
        XCTAssertEqual(cache.entries.count, 2)
    }

    func testFIFOEvictionProtectsCurrentTrackEvenWhenOldest() {
        var cache = TrackFormatCache<String>(maxEntries: 2)
        cache.recordLockedResult("current", deviceUID: "dac", sampleRate: 44_100, bitDepth: 16, sourceSampleRate: 44_100, protecting: "current")
        cache.recordConfirmedMatch("older-other", deviceUID: "dac", sampleRate: 48_000, bitDepth: 24, sourceSampleRate: 48_000, protecting: "current")
        cache.recordConfirmedMatch("newest-other", deviceUID: "dac", sampleRate: 96_000, bitDepth: 24, sourceSampleRate: 96_000, protecting: "current")

        XCTAssertNotNil(cache.lockedFormat(for: "current"))
        XCTAssertNil(cache.confirmedMatch(for: "older-other"))
        XCTAssertNotNil(cache.confirmedMatch(for: "newest-other"))
        XCTAssertEqual(cache.entries.count, 2)
    }

    func testUpdatingExistingEntryDoesNotDuplicateOrderOrEvictPrematurely() {
        var cache = TrackFormatCache<String>(maxEntries: 2)
        cache.recordConfirmedMatch("t1", deviceUID: "dac", sampleRate: 44_100, bitDepth: 16, sourceSampleRate: 44_100, protecting: "t1")
        cache.recordConfirmedMatch("t2", deviceUID: "dac", sampleRate: 48_000, bitDepth: 24, sourceSampleRate: 48_000, protecting: "t2")
        // Updating t1 in place must not evict t2 or double-count t1.
        cache.recordLockedResult("t1", deviceUID: "dac", sampleRate: 88_200, bitDepth: 24, sourceSampleRate: 88_200, protecting: "t1")

        XCTAssertEqual(cache.entries.count, 2)
        XCTAssertEqual(cache.lockedFormat(for: "t1")?.sampleRate, 88_200)
        XCTAssertNotNil(cache.confirmedMatch(for: "t2"))

        // Adding t3 while protecting nil evicts t1 (still oldest in FIFO insertion order).
        cache.recordConfirmedMatch("t3", deviceUID: "dac", sampleRate: 96_000, bitDepth: 24, sourceSampleRate: 96_000, protecting: nil)
        XCTAssertNil(cache.lockedFormat(for: "t1"))
        XCTAssertNotNil(cache.confirmedMatch(for: "t2"))
        XCTAssertNotNil(cache.confirmedMatch(for: "t3"))
    }

    func testClearLockPreservesConfirmedMatchAndRemovesEmptyEntry() {
        var cache = TrackFormatCache<String>()
        cache.recordLockedResult("t1", deviceUID: "dac", sampleRate: 96_000, bitDepth: 24, sourceSampleRate: 96_000, protecting: "t1")
        cache.clearLock(for: "t1")

        XCTAssertNil(cache.lockedFormat(for: "t1"))
        XCTAssertFalse(cache.isTrackLocked("t1", deviceRate: 96_000, deviceUID: "dac"))
        XCTAssertTrue(cache.hasConfirmedFormat(for: "t1"))
        XCTAssertEqual(cache.confirmedMatch(for: "t1")?.sampleRate, 96_000)

        // Removing confirmed match now leaves an empty entry, which is pruned.
        cache.removeConfirmedMatch(for: "t1")
        XCTAssertFalse(cache.hasConfirmedFormat(for: "t1"))
        XCTAssertNil(cache.entries["t1"])
    }

    func testRemoveConfirmedMatchPreservesLockedFormat() {
        var cache = TrackFormatCache<String>()
        cache.recordLockedResult("t1", deviceUID: "dac", sampleRate: 192_000, bitDepth: 24, sourceSampleRate: 192_000, protecting: "t1")
        cache.removeConfirmedMatch(for: "t1")

        XCTAssertNil(cache.confirmedMatch(for: "t1"))
        XCTAssertNotNil(cache.lockedFormat(for: "t1"))
        XCTAssertTrue(cache.hasConfirmedFormat(for: "t1"))
        XCTAssertTrue(cache.isTrackLocked("t1", deviceRate: 192_000, deviceUID: "dac"))
    }

    func testRemoveAndRemoveAllClearEntries() {
        var cache = TrackFormatCache<String>()
        cache.recordLockedResult("t1", deviceUID: "dac", sampleRate: 44_100, bitDepth: 16, sourceSampleRate: 44_100, protecting: nil)
        cache.recordConfirmedMatch("t2", deviceUID: "dac", sampleRate: 48_000, bitDepth: 24, sourceSampleRate: 48_000, protecting: nil)

        cache.remove("t1")
        XCTAssertFalse(cache.hasConfirmedFormat(for: "t1"))
        XCTAssertTrue(cache.hasConfirmedFormat(for: "t2"))

        cache.removeAll()
        XCTAssertTrue(cache.entries.isEmpty)
        XCTAssertFalse(cache.hasConfirmedFormat(for: "t2"))
    }

    func testLockVsDeviceMatchDistinctionWithAndWithoutBitDepth() {
        var cache = TrackFormatCache<String>()

        // Equal-rate confirmed match without a lock: isTrackLocked is false, isDeviceMatched is true.
        cache.recordConfirmedMatch("equal-rate", deviceUID: "dac-a", sampleRate: 48_000, bitDepth: 24, sourceSampleRate: 48_000, protecting: "equal-rate")
        XCTAssertFalse(cache.isTrackLocked("equal-rate", deviceRate: 48_000, deviceUID: "dac-a"))
        XCTAssertTrue(cache.isDeviceMatched("equal-rate", deviceUID: "dac-a", sampleRate: 48_000, bitDepth: 24, enableBitDepthDetection: true))
        XCTAssertFalse(cache.isDeviceMatched("equal-rate", deviceUID: "dac-a", sampleRate: 48_000, bitDepth: 16, enableBitDepthDetection: true))
        XCTAssertTrue(cache.isDeviceMatched("equal-rate", deviceUID: "dac-a", sampleRate: 48_000, bitDepth: 16, enableBitDepthDetection: false))
        XCTAssertFalse(cache.isDeviceMatched("equal-rate", deviceUID: "dac-b", sampleRate: 48_000, bitDepth: 24, enableBitDepthDetection: false))
        XCTAssertFalse(cache.isDeviceMatched("equal-rate", deviceUID: nil, sampleRate: 48_000, bitDepth: 24, enableBitDepthDetection: false))

        // Locked track parity with OutputDevices+CoreAudio.isTrackLockedOnDevice:
        cache.recordLockedResult("locked", deviceUID: "dac-a", sampleRate: 96_000, bitDepth: 24, sourceSampleRate: 96_000, protecting: "locked")
        XCTAssertTrue(cache.isTrackLocked("locked", deviceRate: 96_000, deviceUID: "dac-a"))
        XCTAssertFalse(cache.isTrackLocked("locked", deviceRate: 48_000, deviceUID: "dac-a"))
        XCTAssertFalse(cache.isTrackLocked("locked", deviceRate: nil, deviceUID: "dac-a"))
        XCTAssertFalse(cache.isTrackLocked("locked", deviceRate: 96_000, deviceUID: "dac-b"))
        // Parity with `if let lockedUID, let currentUID, lockedUID != currentUID { return false }`:
        XCTAssertTrue(cache.isTrackLocked("locked", deviceRate: 96_000, deviceUID: nil))
    }

    // MARK: - AppleMusicSessionState

    func testCancelTimersAndInvalidateQueryCancelsWorkItemsAndOptionallyResetsAtmos() {
        var state = AppleMusicSessionState()
        let resumeItem = DispatchWorkItem {}
        let recoveryItem = DispatchWorkItem {}
        let completedAt = Date(timeIntervalSince1970: 1_000)

        state.queryID = 5
        state.resumeRetryWorkItem = resumeItem
        state.resumeCheckAttempts = 3
        state.recoveryWorkItem = recoveryItem
        state.recoveryAttempts = 2
        state.atmosProbeScheduledGeneration = 10
        state.atmosProbeCompletedGeneration = 10
        state.atmosProbeLastCompletedAt = completedAt

        XCTAssertTrue(state.isCurrentQuery(5))

        // Default: preserve Atmos latches.
        state.cancelTimersAndInvalidateQuery()
        XCTAssertTrue(resumeItem.isCancelled)
        XCTAssertTrue(recoveryItem.isCancelled)
        XCTAssertNil(state.resumeRetryWorkItem)
        XCTAssertNil(state.recoveryWorkItem)
        XCTAssertEqual(state.resumeCheckAttempts, 0)
        XCTAssertEqual(state.recoveryAttempts, 0)
        XCTAssertEqual(state.queryID, 6)
        XCTAssertFalse(state.isCurrentQuery(5))
        XCTAssertTrue(state.isCurrentQuery(6))
        XCTAssertEqual(state.atmosProbeScheduledGeneration, 10)
        XCTAssertEqual(state.atmosProbeCompletedGeneration, 10)
        XCTAssertEqual(state.atmosProbeLastCompletedAt, completedAt)

        // With resetAtmosLatches: true
        state.cancelTimersAndInvalidateQuery(resetAtmosLatches: true)
        XCTAssertEqual(state.queryID, 7)
        XCTAssertNil(state.atmosProbeScheduledGeneration)
        XCTAssertNil(state.atmosProbeCompletedGeneration)
        XCTAssertNil(state.atmosProbeLastCompletedAt)
    }

    func testMarkAtmosProbeCompletedAndResetLatches() {
        var state = AppleMusicSessionState()
        state.atmosProbeScheduledGeneration = 42
        let completedAt = Date(timeIntervalSince1970: 2_000)

        state.markAtmosProbeCompleted(generation: 42, at: completedAt)
        XCTAssertEqual(state.atmosProbeCompletedGeneration, 42)
        XCTAssertNil(state.atmosProbeScheduledGeneration)
        XCTAssertEqual(state.atmosProbeLastCompletedAt, completedAt)

        state.resetAtmosProbeLatches()
        XCTAssertNil(state.atmosProbeCompletedGeneration)
        XCTAssertNil(state.atmosProbeScheduledGeneration)
        XCTAssertNil(state.atmosProbeLastCompletedAt)
    }

    func testClearEvidenceVariants() {
        let t0 = Date(timeIntervalSince1970: 3_000)
        let t1 = Date(timeIntervalSince1970: 3_100)
        var state = AppleMusicSessionState()
        state.rateBoundTrack = AppleMusicSessionState.RateBoundTrack(generation: 1, trackIdentifier: "id-1", sampleRate: 96_000)
        state.lastKnownSampleRate = 96_000
        state.formatEvidence = CMPlayerStats(sampleRate: 48_000, bitDepth: 24, date: t0, isAppleMusicFormat: true, isDolbyAtmos: true)
        state.decoderFormatEvidence = CMPlayerStats(sampleRate: 96_000, bitDepth: 24, date: t0)
        state.minimumLogDate = t0
        state.atmosProbeCompletedGeneration = 1
        state.atmosProbeScheduledGeneration = 2
        state.atmosProbeLastCompletedAt = t0

        // Preserve rateBoundTrack, minimumLogDate, Atmos latches; clear decoder evidence.
        state.clearEvidence()
        XCTAssertNotNil(state.rateBoundTrack)
        XCTAssertNil(state.lastKnownSampleRate)
        XCTAssertNil(state.formatEvidence)
        XCTAssertNil(state.decoderFormatEvidence)
        XCTAssertEqual(state.minimumLogDate, t0)
        XCTAssertEqual(state.atmosProbeCompletedGeneration, 1)

        // Preserve decoder evidence while setting new minimumLogDate and clearing rateBoundTrack + Atmos latches.
        let decoder = CMPlayerStats(sampleRate: 192_000, bitDepth: 24, date: t1)
        state.decoderFormatEvidence = decoder
        state.lastKnownSampleRate = 192_000
        state.formatEvidence = CMPlayerStats(sampleRate: 48_000, bitDepth: 24, date: t1)
        state.clearEvidence(
            clearRateBoundTrack: true,
            clearDecoderEvidence: false,
            resetAtmosLatches: true,
            minimumLogDate: .some(t1)
        )
        XCTAssertNil(state.rateBoundTrack)
        XCTAssertNil(state.lastKnownSampleRate)
        XCTAssertNil(state.formatEvidence)
        XCTAssertEqual(state.decoderFormatEvidence?.sampleRate, 192_000)
        XCTAssertEqual(state.minimumLogDate, t1)
        XCTAssertNil(state.atmosProbeCompletedGeneration)
        XCTAssertNil(state.atmosProbeScheduledGeneration)
        XCTAssertNil(state.atmosProbeLastCompletedAt)

        // Explicit `.some(nil)` clears minimumLogDate.
        state.clearEvidence(minimumLogDate: .some(nil))
        XCTAssertNil(state.minimumLogDate)
    }

    func testBeginWaitingQueryIDAndAtmosCompletionFlags() {
        var state = AppleMusicSessionState()
        let oldQueryTime = Date(timeIntervalSince1970: 4_000)
        let waitTime = Date(timeIntervalSince1970: 4_010)
        state.queryID = 3
        state.lastQueriedAt = oldQueryTime
        state.atmosProbeScheduledGeneration = 9
        state.atmosProbeCompletedGeneration = 8
        state.atmosProbeLastCompletedAt = oldQueryTime

        state.beginWaiting(at: waitTime, resetQueryID: false, resetAtmosCompletion: false)
        XCTAssertEqual(state.sampleRateState, .waiting)
        XCTAssertEqual(state.waitStartedAt, waitTime)
        XCTAssertNil(state.lastQueriedAt)
        XCTAssertEqual(state.queryID, 3)
        XCTAssertEqual(state.atmosProbeScheduledGeneration, 9)
        XCTAssertEqual(state.atmosProbeCompletedGeneration, 8)
        XCTAssertEqual(state.atmosProbeLastCompletedAt, oldQueryTime)

        let waitTime2 = Date(timeIntervalSince1970: 4_020)
        state.lastQueriedAt = waitTime
        state.beginWaiting(at: waitTime2)
        XCTAssertEqual(state.waitStartedAt, waitTime2)
        XCTAssertNil(state.lastQueriedAt)
        XCTAssertEqual(state.queryID, 4)
        XCTAssertEqual(state.atmosProbeScheduledGeneration, 9)
        XCTAssertNil(state.atmosProbeCompletedGeneration)
        XCTAssertNil(state.atmosProbeLastCompletedAt)
    }

    func testEffectiveLogThresholdWithRecursionAndMinimumLogDate() {
        var state = AppleMusicSessionState()
        let trackDate = Date(timeIntervalSince1970: 5_000)

        // Neither date set
        XCTAssertNil(state.effectiveLogThreshold(lastTrackChangeDate: nil, recursion: false))
        XCTAssertNil(state.effectiveLogThreshold(lastTrackChangeDate: nil, recursion: true))

        // Only track change date
        XCTAssertEqual(
            state.effectiveLogThreshold(lastTrackChangeDate: trackDate, recursion: false),
            trackDate
        )
        XCTAssertEqual(
            state.effectiveLogThreshold(lastTrackChangeDate: trackDate, recursion: true),
            trackDate.addingTimeInterval(-1.5)
        )

        // Only minimumLogDate
        let minDate = Date(timeIntervalSince1970: 4_999.5)
        state.minimumLogDate = minDate
        XCTAssertEqual(state.effectiveLogThreshold(lastTrackChangeDate: nil, recursion: true), minDate)

        // Both set: minimumLogDate clamps recursion -1.5s rollback
        XCTAssertEqual(state.effectiveLogThreshold(lastTrackChangeDate: trackDate, recursion: true), minDate)
        // Non-recursive trackDate > minDate wins
        XCTAssertEqual(state.effectiveLogThreshold(lastTrackChangeDate: trackDate, recursion: false), trackDate)

        // Newer minimumLogDate overrides older non-recursive trackDate
        let newerMin = Date(timeIntervalSince1970: 5_010)
        state.minimumLogDate = newerMin
        XCTAssertEqual(state.effectiveLogThreshold(lastTrackChangeDate: trackDate, recursion: false), newerMin)
    }
}
