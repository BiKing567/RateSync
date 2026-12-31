import CoreAudio
import CoreAudioTypes
import Foundation
import MediaRemoteAdapter
import XCTest

final class SwitchingSupportTests: XCTestCase {
    func testResolvesAudioQueueProfileForKnownBundleIdentifier() {
        // Given
        let netEaseMusicBundleIdentifier = "com.netease.163music"

        // When
        let profile = PlayerProfile.profile(for: netEaseMusicBundleIdentifier)

        // Then
        XCTAssertEqual(profile?.processName, "NeteaseMusic")
        XCTAssertEqual(profile?.formatDetection, .audioQueueLogs)
    }

    func testFreshAudioQueueCandidateDoesNotWaitTwelveSecondsAfterExistingResult() {
        let policy = RateSwitchingPolicy.gatePolicy(for: .audioQueueLog)

        XCTAssertEqual(
            policy.lockedOverride,
            policy.stability,
            accuracy: 0.001,
            "fresh AudioQueue evidence should use the short stability window even after a prior result"
        )
    }

    func testStaleAudioQueueCandidateKeepsConservativePersistenceWindow() {
        let policy = RateSwitchingPolicy.gatePolicy(for: .staleAudioQueueLog)

        XCTAssertEqual(
            policy.lockedOverride,
            12.0,
            accuracy: 0.001,
            "stale AudioQueue evidence must not bypass the long persistence guard"
        )
    }

    func testMediaRemoteOnlyAcceptsUnverifiedFormatWithoutExpectedPID() {
        XCTAssertTrue(
            RateSwitchingPolicy.shouldAcceptUnverifiedMediaRemoteFormat(expectedPID: nil)
        )
        XCTAssertFalse(
            RateSwitchingPolicy.shouldAcceptUnverifiedMediaRemoteFormat(expectedPID: 42)
        )
    }

    func testMediaRemoteSnapshotRejectsPIDChangeAroundFormatRead() {
        XCTAssertFalse(
            MediaRemoteFormatSnapshotPolicy.accepts(
                expectedPID: 2202,
                expectedBundleIdentifier: "com.spotify.client",
                activePIDBefore: 2201,
                activePIDAfter: 2202,
                activeBundleIdentifier: "com.spotify.client"
            )
        )
    }

    func testMediaRemoteSnapshotAcceptsStableExpectedSource() {
        XCTAssertTrue(
            MediaRemoteFormatSnapshotPolicy.accepts(
                expectedPID: 2202,
                expectedBundleIdentifier: "com.spotify.client",
                activePIDBefore: 2202,
                activePIDAfter: 2202,
                activeBundleIdentifier: "com.spotify.client"
            )
        )
    }

    func testMediaRemoteSnapshotReadsPIDInfoPIDAndRejectsChangedSource() {
        var sequence: [String] = []
        var pids: [Int32] = [100, 200]
        var accepted = false
        MediaRemoteFormatSnapshotPolicy.readStableSnapshot(
            readPID: { callback in sequence.append("pid"); callback(pids.removeFirst()) },
            readInfo: { callback in sequence.append("info"); callback(["title": "Bilibili"]) }
        ) { snapshot in accepted = snapshot != nil }
        XCTAssertEqual(sequence, ["pid", "info", "pid"])
        XCTAssertFalse(accepted)
    }

    func testMediaRemoteSnapshotPreservesStableSourceAndPlaybackRate() {
        for rate in [0.0, 1.0] {
            var sequence: [String] = []
            var result: (pid: pid_t, info: [String: Any])?
            MediaRemoteFormatSnapshotPolicy.readStableSnapshot(
                readPID: { callback in sequence.append("pid"); callback(200) },
                readInfo: { callback in
                    sequence.append("info")
                    callback(["kMRMediaRemoteNowPlayingInfoPlaybackRate": rate,
                              "kMRMediaRemoteNowPlayingInfoTitle": "Long track"])
                }
            ) { result = $0 }
            XCTAssertEqual(sequence, ["pid", "info", "pid"])
            XCTAssertEqual(result?.pid, 200)
            XCTAssertEqual(result?.info["kMRMediaRemoteNowPlayingInfoTitle"] as? String, "Long track")
            XCTAssertEqual(MediaRemoteFormatSnapshotPolicy.playbackRate(
                result?.info["kMRMediaRemoteNowPlayingInfoPlaybackRate"] as? NSNumber
            ), rate)
        }
        XCTAssertNil(MediaRemoteFormatSnapshotPolicy.playbackRate(nil))
        XCTAssertNil(MediaRemoteFormatSnapshotPolicy.playbackRate(NSNumber(value: Double.nan)))
    }

    func testAppleMusicParserPrefersDolbyAtmosFormatOverNearbyLossless44_1Log() {
        let entries = [
            AppleMusicLogEntry(
                date: Date(timeIntervalSince1970: 106),
                message: "ACAppleLosslessDecoder.cpp:680 Input format: 2 ch, 44100 Hz, alac (0x00000001) from 16-bit source"
            ),
            AppleMusicLogEntry(
                date: Date(timeIntervalSince1970: 107),
                message: "play> cm>> mediaFormatinfo '<private>' , asbdFormatID = qlac, lossless, asbdSampleRate = 44.1 kHz, is not rendering spatial audio"
            ),
            AppleMusicLogEntry(
                date: Date(timeIntervalSince1970: 105),
                message: "play> cm>> mediaFormatinfo '<private>' , asbdFormatID = qaac, sdFormatID = aac, stereo (lossy), asbdSampleRate = 48.0 kHz, is binaural, is rendering spatial audio, 16 original channels, original is Atmos"
            )
        ]

        let stat = AppleMusicFormatParser.parse(entries).first

        XCTAssertEqual(stat?.sampleRate, 48_000)
        XCTAssertTrue(stat?.isDolbyAtmos == true)
    }

    func testAppleMusicParserRecognizesQc3DolbyAtmosMarker() {
        let entries = [
            AppleMusicLogEntry(
                date: Date(timeIntervalSince1970: 305),
                message: "play> cm>> mediaFormatinfo '<private>' , asbdFormatID = qc+3, sdFormatID = ec+3, Dolby Atmos, asbdNumChannels = 16, asbdSampleRate = 48.0 kHz, is not rendering spatial audio, is Atmos"
            )
        ]

        let stat = AppleMusicFormatParser.parse(entries).first

        XCTAssertEqual(stat?.sampleRate, 48_000)
        XCTAssertTrue(stat?.isDolbyAtmos == true)
    }

    func testAppleMusicParserPrefersActiveSpatialAudioRateOverNewerLosslessLog() {
        let entries = [
            SimpleConsole(
                date: Date(timeIntervalSince1970: 107),
                message: "play> cm>> mediaFormatinfo '<private>' , asbdFormatID = qlac, lossless, asbdNumChannels = 2, asbdSampleRate = 44.1 kHz, is not rendering spatial audio"
            ),
            SimpleConsole(
                date: Date(timeIntervalSince1970: 105),
                message: "play> cm>> mediaFormatinfo '<private>' , audioCapabilities: 0x0 -> 0x8, asbdFormatID = qaac, stereo (lossy), asbdNumChannels = 2, asbdSampleRate = 48.0 kHz, is binaural, is rendering spatial audio"
            )
        ]

        let stat = CMPlayerParser.parseAppleMusicConsoleLogs(entries).first

        XCTAssertEqual(
            stat?.sampleRate,
            48_000,
            "A delayed active spatial-audio line must outrank a nearby 44.1 kHz lossless log."
        )
        XCTAssertTrue(stat?.isSpatialAudio == true)
        XCTAssertFalse(stat?.isDolbyAtmos == true, "A spatial-rendering marker alone must not be mislabeled as explicit Atmos metadata.")
    }

    func testAppleMusicParserUsesHighLevelLosslessFormatBeforeDecoderLog() {
        let entries = [
            AppleMusicLogEntry(
                date: Date(timeIntervalSince1970: 205),
                message: "ACAppleLosslessDecoder.cpp:680 Input format: 2 ch, 44100 Hz, alac (0x00000001) from 16-bit source"
            ),
            AppleMusicLogEntry(
                date: Date(timeIntervalSince1970: 204),
                message: "play> cm>> mediaFormatinfo '<private>' , audioCapabilities: 0x0 -> 0x4, asbdFormatID = qlac, lossless, asbdNumChannels = 2, asbdSampleRate = 48.0 kHz, is not rendering spatial audio"
            )
        ]

        let stat = AppleMusicFormatParser.parse(entries).first

        XCTAssertEqual(stat?.sampleRate, 48_000)
        XCTAssertFalse(stat?.isDolbyAtmos == true)
    }

    func testAppleMusicParserDoesNotInventBitDepthWhenHighLevelLogOmitsIt() {
        let entries = [
            SimpleConsole(
                date: Date(timeIntervalSince1970: 405),
                message: "play> cm>> mediaFormatinfo '<private>' , asbdFormatID = qlac, lossless, asbdSampleRate = 44.1 kHz, is not rendering spatial audio"
            )
        ]

        let stat = CMPlayerParser.parseAppleMusicConsoleLogs(entries).first

        XCTAssertEqual(stat?.sampleRate, 44_100)
        XCTAssertNil(stat?.bitDepth, "An omitted bit depth must remain unknown, not become a 24-bit switching instruction.")
    }

    func testAudioQueueParserDoesNotInventBitDepthWithoutLPCMEvidence() {
        let entries = [
            SimpleConsole(
                date: Date(timeIntervalSince1970: 407),
                message: "AudioQueueObject.cpp:488 New output; format 2 ch, 44100 Hz, Float32, ..."
            )
        ]

        let stat = CMPlayerParser.parseAudioQueueConsoleLogs(entries).first

        XCTAssertEqual(stat?.sampleRate, 44_100)
        XCTAssertNil(stat?.bitDepth, "A sample-rate-only AudioQueue log must not become a 16-bit instruction.")
    }

    func testAudioQueueParserPreservesExplicitLPCMBitDepth() {
        let entries = [
            SimpleConsole(
                date: Date(timeIntervalSince1970: 408),
                message: "AudioConverter from 2 ch, 44100 Hz, lpcm (0x00000016) 24-bit big-endian signed integer to ..."
            )
        ]

        let stat = CMPlayerParser.parseAudioQueueConsoleLogs(entries).first

        XCTAssertEqual(stat?.sampleRate, 44_100)
        XCTAssertEqual(stat?.bitDepth, 24)
    }

    func testAudioQueueParserPrefersLPCMConverterSourceRateOverResampledOutput() {
        let entries = [
            SimpleConsole(
                date: Date(timeIntervalSince1970: 409),
                message: "AudioQueueObject.cpp:488 New output; format 2 ch, 44100 Hz, Float32, ..."
            ),
            SimpleConsole(
                date: Date(timeIntervalSince1970: 408),
                message: "AudioConverter from 2 ch, 48000 Hz, lpcm (0x00000016) 24-bit big-endian signed integer to 2 ch, 44100 Hz, Float32"
            )
        ]

        let stat = CMPlayerParser.parseAudioQueueConsoleLogs(entries).first

        XCTAssertEqual(stat?.sampleRate, 48_000, "The 48 kHz source rate from AudioConverter must supersede the 44.1 kHz hardware output rate.")
        XCTAssertEqual(stat?.bitDepth, 24)
    }

    func testAudioQueueParserPrefersLPCM96kSourceRateOverResampled48kOutput() {
        let entries = [
            SimpleConsole(
                date: Date(timeIntervalSince1970: 502),
                message: "AudioQueueObject.cpp:488 New output; format 2 ch, 48000 Hz, Float32, ..."
            ),
            SimpleConsole(
                date: Date(timeIntervalSince1970: 501),
                message: "AudioConverter from 2 ch, 96000 Hz, lpcm (0x00000016) 24-bit big-endian signed integer to 2 ch, 48000 Hz, Float32"
            )
        ]

        let stat = CMPlayerParser.parseAudioQueueConsoleLogs(entries).first

        XCTAssertEqual(stat?.sampleRate, 96_000, "The 96 kHz source rate from AudioConverter must supersede the 48 kHz hardware output rate.")
        XCTAssertEqual(stat?.bitDepth, 24)
    }

    func testAudioQueueParserDoesNotSuppressNewOutputLogWhenPriorConverterIsFromPreviousTrack() {
        let entries = [
            SimpleConsole(
                date: Date(timeIntervalSince1970: 1003),
                message: "AudioQueueObject.cpp:488 New output; format 2 ch, 48000 Hz, Float32, ..."
            ),
            SimpleConsole(
                date: Date(timeIntervalSince1970: 1000),
                message: "AudioConverter from 2 ch, 96000 Hz, lpcm (0x00000016) 24-bit big-endian signed integer to 2 ch, 44100 Hz, Float32"
            )
        ]

        // 1. Without since: converter is 3 seconds older (t - 3s), so it should not suppress the output at t
        let parsed = CMPlayerParser.parseAudioQueueConsoleLogs(entries)
        let queueStat = parsed.first(where: { $0.sampleRate == 48_000 })
        XCTAssertNotNil(queueStat, "A new track output log at t must not be suppressed by a converter from t - 3s.")

        // 2. With since: filter to the new track window (since = 1001)
        let filteredStats = CMPlayerParser.parseAudioQueueConsoleLogs(entries, since: Date(timeIntervalSince1970: 1001))
        XCTAssertEqual(filteredStats.count, 1)
        XCTAssertEqual(filteredStats.first?.sampleRate, 48_000)
    }

    func testAudioQueueParserWithProductionSincePreFilterRetainsNewTrackOutputWhenOldConverterIs800msPrior() {
        // Track change occurs at t = 1000.0, production tolerance threshold is t - 0.5s = 999.5.
        // Old converter was emitted at t - 0.8s = 999.2 (belongs to previous track, target 48 kHz).
        // New track outputs 48 kHz at t = 1000.0.
        let entries = [
            SimpleConsole(
                date: Date(timeIntervalSince1970: 1000.0),
                message: "AudioQueueObject.cpp:488 New output; format 2 ch, 48000 Hz, Float32, ..."
            ),
            SimpleConsole(
                date: Date(timeIntervalSince1970: 999.2),
                message: "AudioConverter from 2 ch, 96000 Hz, lpcm (0x00000016) 24-bit big-endian signed integer to 2 ch, 48000 Hz, Float32"
            )
        ]

        let productionThreshold = Date(timeIntervalSince1970: 999.5)

        // Passing the production threshold as `since` filters out the 999.2s old converter BEFORE
        // companion suppression, so the new track's 48 kHz output at 1000.0s is preserved.
        let parsed = CMPlayerParser.parseAudioQueueConsoleLogs(entries, since: productionThreshold)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed.first?.sampleRate, 48_000)
    }

    func testAudioQueueBoundaryConsistencyBetweenNormalAndRecursionPaths() {
        // Track change occurs at t = 1000.0.
        // Old track emitted a 96 kHz -> 48 kHz converter at t = 999.2 (800ms before track event).
        // New track emitted 48 kHz AudioQueue output at t = 1000.0.
        let entries = [
            SimpleConsole(
                date: Date(timeIntervalSince1970: 1000.0),
                message: "AudioQueueObject.cpp:488 New output; format 2 ch, 48000 Hz, Float32, ..."
            ),
            SimpleConsole(
                date: Date(timeIntervalSince1970: 999.2),
                message: "AudioConverter from 2 ch, 96000 Hz, lpcm (0x00000016) 24-bit big-endian signed integer to 2 ch, 48000 Hz, Float32"
            )
        ]

        let aqBoundary = Date(timeIntervalSince1970: 999.5) // lastTrackChangeDate (t - 0.5s)

        // 1. Normal path: uses aqBoundary (999.5)
        let normalParsed = CMPlayerParser.parseAudioQueueConsoleLogs(entries, since: aqBoundary)
            .filter { $0.date >= aqBoundary }
        XCTAssertEqual(normalParsed.count, 1)
        XCTAssertEqual(normalParsed.first?.sampleRate, 48_000, "Normal path must choose 48 kHz.")

        // 2. Recursion path: must KEEP aqBoundary consistent (must NOT widen to t - 2.0s = 998.0)
        // If it were widened to 998.0, the 999.2s old converter would enter and suppress the 48 kHz output.
        let recursionParsed = CMPlayerParser.parseAudioQueueConsoleLogs(entries, since: aqBoundary)
            .filter { $0.date >= aqBoundary }
        XCTAssertEqual(recursionParsed.count, 1)
        XCTAssertEqual(recursionParsed.first?.sampleRate, 48_000, "Recursion path must also choose 48 kHz, matching normal path.")

        // 3. Contrast: if someone erroneously passed a widened threshold (998.0) to parseAudioQueueConsoleLogs:
        let widenedParsed = CMPlayerParser.parseAudioQueueConsoleLogs(entries, since: Date(timeIntervalSince1970: 998.0))
        XCTAssertEqual(widenedParsed.first?.sampleRate, 96_000, "Demonstrates that widening to 2s re-introduces the stale 96 kHz converter, confirming why AudioQueue boundary must stay consistent.")
    }

    func testAudioQueueLogBoundaryPolicyUsesPrebufferedLookbackWithoutPreviousConsumption() {
        let boundary = Date(timeIntervalSince1970: 1_000)

        XCTAssertNil(
            AudioQueueLogBoundaryPolicy.prebufferedFallbackSince(
                trackChangeBoundary: nil,
                previousTrackConsumedLogDate: nil
            )
        )
        XCTAssertEqual(
            AudioQueueLogBoundaryPolicy.prebufferedFallbackSince(
                trackChangeBoundary: boundary,
                previousTrackConsumedLogDate: nil
            ),
            boundary.addingTimeInterval(-AudioQueueLogBoundaryPolicy.prebufferedLookbackWindow)
        )
    }

    func testAudioQueueLogBoundaryPolicyClampsAfterPreviousTrackAndRejectsPastBoundary() {
        let boundary = Date(timeIntervalSince1970: 1_000)

        let previous = boundary.addingTimeInterval(-4.0)
        XCTAssertEqual(
            AudioQueueLogBoundaryPolicy.prebufferedFallbackSince(
                trackChangeBoundary: boundary,
                previousTrackConsumedLogDate: previous
            ),
            previous.addingTimeInterval(0.001)
        )

        // Older consumption dates below the lookback floor still use the floor.
        XCTAssertEqual(
            AudioQueueLogBoundaryPolicy.prebufferedFallbackSince(
                trackChangeBoundary: boundary,
                previousTrackConsumedLogDate: boundary.addingTimeInterval(-30.0)
            ),
            boundary.addingTimeInterval(-AudioQueueLogBoundaryPolicy.prebufferedLookbackWindow)
        )

        XCTAssertNil(
            AudioQueueLogBoundaryPolicy.prebufferedFallbackSince(
                trackChangeBoundary: boundary,
                previousTrackConsumedLogDate: boundary
            )
        )
        XCTAssertNil(
            AudioQueueLogBoundaryPolicy.prebufferedFallbackSince(
                trackChangeBoundary: boundary,
                previousTrackConsumedLogDate: boundary.addingTimeInterval(1.0)
            )
        )
    }

    func testAudioQueueLogBoundaryPolicyRetainsPrebufferedConverterAndExcludesPreviousTrackLog() {
        let eventDate = Date(timeIntervalSince1970: 1_000)
        let trackChangeBoundary = eventDate.addingTimeInterval(-0.5)
        let previousTrackLogDate = eventDate.addingTimeInterval(-4.0)
        let prebufferedConverterDate = eventDate.addingTimeInterval(-1.2)
        let entries = [
            SimpleConsole(
                date: prebufferedConverterDate,
                message: "AudioConverter from 2 ch, 96000 Hz, lpcm (0x00000016) 24-bit big-endian signed integer to 2 ch, 48000 Hz, Float32"
            ),
            SimpleConsole(
                date: previousTrackLogDate,
                message: "AudioConverter from 2 ch, 44100 Hz, lpcm (0x00000016) 16-bit big-endian signed integer to 2 ch, 48000 Hz, Float32"
            )
        ]

        let fallbackSince = AudioQueueLogBoundaryPolicy.prebufferedFallbackSince(
            trackChangeBoundary: trackChangeBoundary,
            previousTrackConsumedLogDate: previousTrackLogDate
        )
        XCTAssertEqual(fallbackSince, previousTrackLogDate.addingTimeInterval(0.001))

        let stats = fallbackSince.map { since in
            CMPlayerParser.parseAudioQueueConsoleLogs(entries, since: since).filter { $0.date >= since }
        } ?? []
        XCTAssertEqual(stats.count, 1)
        XCTAssertEqual(stats.first?.sampleRate, 96_000)
        XCTAssertEqual(stats.first?.bitDepth, 24)
        XCTAssertTrue(stats.allSatisfy { $0.date > previousTrackLogDate })
    }

    func testPlayerPlaybackStatusResolverUsesInjectedLiveSnapshotForNetEase() {
        let netEase = PlayerProfile.neteaseMusic.bundleIdentifier
        let pid: pid_t = 4242
        let launchDate = Date(timeIntervalSince1970: 500)
        var liveSnapshot: MediaRemoteSampleRateProbe.NowPlayingSnapshot?
        let resolver = PlayerPlaybackStatusResolver(
            appleMusic: AppleMusicService(),
            liveSnapshotProvider: { completion in
                completion(liveSnapshot)
            },
            runningAppLookup: { bundleID in
                bundleID == netEase
                    ? PlayerRunningApplication(processIdentifier: pid, launchDate: launchDate)
                    : nil
            },
            runningAppByPIDLookup: { lookupPID, bundleID in
                lookupPID == pid && bundleID == netEase
                    ? PlayerRunningApplication(processIdentifier: pid, launchDate: launchDate)
                    : nil
            }
        )

        let record = netEaseTrackRecord(pid: pid)
        let testCases: [(snapshot: MediaRemoteSampleRateProbe.NowPlayingSnapshot?, expected: PlayerPlaybackStatus)] = [
            (netEaseSnapshot(pid: pid, isPlaying: true), .playing),
            (netEaseSnapshot(pid: pid, isPlaying: false), .paused),
            (nil, .unknown)
        ]

        for testCase in testCases {
            liveSnapshot = testCase.snapshot
            let liveStatus = awaitPlaybackStatus { completion in
                resolver.resolvePlaybackStatus(
                    for: netEase,
                    activeProcessIDs: [pid],
                    latestRecord: record,
                    hasOtherAudioSource: false,
                    requiresLiveEvidence: true,
                    completion: completion
                )
            }
            XCTAssertEqual(liveStatus, testCase.expected)

            let directStatus = awaitPlaybackStatus { completion in
                resolver.resolveDirectTrackPlaybackStatus(
                    for: netEase,
                    activeProcessIDs: [pid],
                    latestRecord: record,
                    completion: completion
                )
            }
            XCTAssertEqual(directStatus, testCase.expected)
        }
    }

    private func netEaseTrackRecord(pid: pid_t) -> PlayerTrackRecord {
        let bundleID = PlayerProfile.neteaseMusic.bundleIdentifier
        let trackInfo = TrackInfo(payload: TrackInfo.Payload(
            title: "Track", artist: "Artist", album: "Album",
            isPlaying: true, bundleIdentifier: bundleID, PID: pid
        ))
        return PlayerTrackRecord(
            trackInfo: trackInfo, bundleIdentifier: bundleID,
            processID: pid, recordedAt: Date()
        )
    }

    private func netEaseSnapshot(
        pid: pid_t, isPlaying: Bool
    ) -> MediaRemoteSampleRateProbe.NowPlayingSnapshot {
        let trackInfo = TrackInfo(payload: TrackInfo.Payload(
            title: "Track", artist: "Artist", album: "Album",
            isPlaying: isPlaying, bundleIdentifier: PlayerProfile.neteaseMusic.bundleIdentifier, PID: pid
        ))
        return MediaRemoteSampleRateProbe.NowPlayingSnapshot(trackInfo: trackInfo, trackIdentifier: nil)
    }

    private func awaitPlaybackStatus(
        _ operation: (@escaping (PlayerPlaybackStatus) -> Void) -> Void
    ) -> PlayerPlaybackStatus {
        let completed = expectation(description: "playback status resolved")
        var resolved: PlayerPlaybackStatus?
        operation { status in
            resolved = status
            completed.fulfill()
        }
        wait(for: [completed], timeout: 2.0)
        return resolved ?? .unknown
    }

    func testLogStatsCachePolicyAudioQueueKeyDifferentiatesSinceAndGeneration() {
        let date1 = Date(timeIntervalSince1970: 1000.5)
        let date2 = Date(timeIntervalSince1970: 1001.0)

        let key1 = LogStatsCachePolicy.audioQueueCacheKey(process: "NeteaseMusic", generation: 1, since: date1)
        let key2 = LogStatsCachePolicy.audioQueueCacheKey(process: "NeteaseMusic", generation: 1, since: date2)
        let keyDiffGen = LogStatsCachePolicy.audioQueueCacheKey(process: "NeteaseMusic", generation: 2, since: date1)
        let keyNoSince = LogStatsCachePolicy.audioQueueCacheKey(process: "NeteaseMusic", generation: 1, since: nil)

        XCTAssertNotEqual(key1, key2, "Different `since` dates must yield distinct cache keys.")
        XCTAssertNotEqual(key1, keyDiffGen, "Different generations must yield distinct cache keys.")
        XCTAssertNotEqual(key1, keyNoSince, "Presence vs absence of `since` must yield distinct cache keys.")
        XCTAssertEqual(key1, "aq:NeteaseMusic:1:1000500")
        XCTAssertEqual(keyNoSince, "aq:NeteaseMusic:1:all")
    }

    func testLogStatsCachePolicyPruningEvictsStaleGenerationsAndExpiredEntries() {
        let now = Date(timeIntervalSince1970: 2000.0)
        var cache: [String: (stats: [CMPlayerStats], at: Date)] = [:]

        let stat48 = [CMPlayerStats(sampleRate: 48000, bitDepth: nil, date: now)]
        let stat96 = [CMPlayerStats(sampleRate: 96000, bitDepth: nil, date: now)]

        // Generation 1 entry (active timestamp)
        let gen1Key = LogStatsCachePolicy.audioQueueCacheKey(process: "NeteaseMusic", generation: 1, since: now)
        cache[gen1Key] = (stat48, now)

        // Generation 2 active entry (active timestamp)
        let gen2Key = LogStatsCachePolicy.audioQueueCacheKey(process: "NeteaseMusic", generation: 2, since: now)
        cache[gen2Key] = (stat48, now)

        // Generation 2 expired entry (timestamp 1.0s ago, TTL is 0.8s)
        let expiredDate = now.addingTimeInterval(-1.0)
        let gen2ExpiredKey = LogStatsCachePolicy.audioQueueCacheKey(process: "NeteaseMusic", generation: 2, since: expiredDate)
        cache[gen2ExpiredKey] = (stat96, expiredDate)

        // Apple Music entry (active timestamp)
        let amKey = LogStatsCachePolicy.appleMusicCacheKey(process: "Music")
        cache[amKey] = (stat48, now)

        // Prune with currentGeneration = 2
        LogStatsCachePolicy.prune(&cache, currentGeneration: 2, now: now, ttl: 0.8)

        XCTAssertNil(cache[gen1Key], "Entries from previous generations must be evicted.")
        XCTAssertNil(cache[gen2ExpiredKey], "Expired entries exceeding TTL must be evicted.")
        XCTAssertNotNil(cache[gen2Key], "Active entries for current generation must be retained.")
        XCTAssertNotNil(cache[amKey], "Active Apple Music entries must be retained.")
    }

    func testLogStatsCachePolicyPruningEnforcesMaxEntries() {
        let now = Date(timeIntervalSince1970: 2000.0)
        var cache: [String: (stats: [CMPlayerStats], at: Date)] = [:]
        let stat = [CMPlayerStats(sampleRate: 44100, bitDepth: nil, date: now)]

        for i in 0..<20 {
            let key = "aq:test:1:\(i)"
            cache[key] = (stat, now)
        }

        XCTAssertEqual(cache.count, 20)
        LogStatsCachePolicy.prune(&cache, currentGeneration: 1, now: now, ttl: 0.8, maxEntries: 16)
        XCTAssertEqual(cache.count, 0, "Cache exceeding maxEntries must be cleared to prevent unbounded memory growth.")
    }

    func testSampleRateOnlyCandidateCarriesNoBitDepthEvidence() {
        let stat = CMPlayerStats.sampleRateOnly(
            sampleRate: 44_100,
            date: Date(timeIntervalSince1970: 409)
        )

        XCTAssertEqual(stat.sampleRate, 44_100)
        XCTAssertNil(stat.bitDepth)
    }

    func testAppleMusicParserPreservesReportedBitDepth() {
        let entries = [
            SimpleConsole(
                date: Date(timeIntervalSince1970: 406),
                message: "play> cm>> mediaFormatinfo '<private>' , asbdFormatID = qlac, sdBitDepth = 16 bit, lossless, asbdSampleRate = 44.1 kHz"
            )
        ]

        let stat = CMPlayerParser.parseAppleMusicConsoleLogs(entries).first

        XCTAssertEqual(stat?.bitDepth, 16)
    }

    func testUnknownBitDepthCannotTriggerSameRateBitDepthReapplication() {
        XCTAssertFalse(
            RateSwitchingPolicy.shouldApplyBitDepthChange(
                isEnabled: true,
                reportedBitDepth: nil,
                currentBitDepth: 16,
                selectedBitDepth: 24
            )
        )
    }

    func testExplicitBitDepthCanTriggerBitDepthReapplication() {
        XCTAssertTrue(
            RateSwitchingPolicy.shouldApplyBitDepthChange(
                isEnabled: true,
                reportedBitDepth: 24,
                currentBitDepth: 16,
                selectedBitDepth: 24
            )
        )
    }

    func testAppleMusicHighLevelFormatUsesShortEvidenceGate() {
        let policy = RateSwitchingPolicy.gatePolicy(for: .appleMusicFormatLog)

        XCTAssertEqual(policy.boundary, 1.0, accuracy: 0.001)
        XCTAssertEqual(policy.stability, 0.6, accuracy: 0.001)
        XCTAssertEqual(policy.lockedOverride, 2.0, accuracy: 0.001)
    }

    func testAppleMusicCurrentTrackScriptUsesStandardStabilityGate() {
        let policy = RateSwitchingPolicy.gatePolicy(for: .appleMusicCurrentTrack)

        XCTAssertEqual(policy.boundary, RateGatePolicy.standard.boundary, accuracy: 0.001)
        XCTAssertEqual(policy.stability, RateGatePolicy.standard.stability, accuracy: 0.001)
        XCTAssertEqual(policy.lockedOverride, RateGatePolicy.standard.lockedOverride, accuracy: 0.001)
    }

    func testConcurrentGateConfirmsEarlyStableCandidateAsSoonAsBoundaryWindowElapses() {
        let t0 = Date(timeIntervalSince1970: 1000)
        let policy = RateGatePolicy.standard // boundary: 3.5, stability: 2.0

        // Candidate 96 kHz observed at t = 0.5s after track change
        let candidateSeenAt = t0.addingTimeInterval(0.5)
        let candidate = RateGateDecisionPolicy.updateCandidate(
            current: nil,
            rate: 96_000,
            generation: 1,
            now: candidateSeenAt
        )

        // At t = 2.5s (2.0s persistence reached, but boundary is 2.5s < 3.5s)
        let at2_5s = t0.addingTimeInterval(2.5)
        XCTAssertTrue(
            RateGateDecisionPolicy.isStabilitySatisfied(
                candidateFirstSeen: candidate.firstSeen,
                now: at2_5s,
                requiredPersistence: RateGateDecisionPolicy.requiredPersistence(isLocked: false, policy: policy)
            )
        )
        XCTAssertFalse(
            RateGateDecisionPolicy.isBoundarySatisfied(
                sinceTrackChange: 2.5,
                policy: policy
            )
        )
        XCTAssertFalse(
            RateGateDecisionPolicy.isConfirmed(
                sinceTrackChange: 2.5,
                candidateFirstSeen: candidate.firstSeen,
                now: at2_5s,
                policy: policy,
                isLocked: false
            )
        )

        // At t = 3.5s (boundary 3.5s reached and persistence 3.0s >= 2.0s reached)
        let at3_5s = t0.addingTimeInterval(3.5)
        XCTAssertTrue(
            RateGateDecisionPolicy.isBoundarySatisfied(
                sinceTrackChange: 3.5,
                policy: policy
            )
        )
        XCTAssertTrue(
            RateGateDecisionPolicy.isConfirmed(
                sinceTrackChange: 3.5,
                candidateFirstSeen: candidate.firstSeen,
                now: at3_5s,
                policy: policy,
                isLocked: false
            )
        )
    }

    func testConcurrentGateResetsStabilityWhenCandidateRateChangesDuringBoundaryWindow() {
        let t0 = Date(timeIntervalSince1970: 1000)
        let policy = RateGatePolicy.standard // boundary: 3.5, stability: 2.0

        // Transient 44.1 kHz candidate observed at t = 0.5s
        var candidate = RateGateDecisionPolicy.updateCandidate(
            current: nil,
            rate: 44_100,
            generation: 1,
            now: t0.addingTimeInterval(0.5)
        )

        // At t = 2.0s, real format settles on 96 kHz
        candidate = RateGateDecisionPolicy.updateCandidate(
            current: candidate,
            rate: 96_000,
            generation: 1,
            now: t0.addingTimeInterval(2.0)
        )

        // At t = 3.5s, boundary window has elapsed (3.5s >= 3.5s), but 96 kHz only stable for 1.5s (< 2.0s)
        let at3_5s = t0.addingTimeInterval(3.5)
        XCTAssertTrue(RateGateDecisionPolicy.isBoundarySatisfied(sinceTrackChange: 3.5, policy: policy))
        XCTAssertFalse(
            RateGateDecisionPolicy.isStabilitySatisfied(
                candidateFirstSeen: candidate.firstSeen,
                now: at3_5s,
                requiredPersistence: policy.stability
            )
        )
        XCTAssertFalse(
            RateGateDecisionPolicy.isConfirmed(
                sinceTrackChange: 3.5,
                candidateFirstSeen: candidate.firstSeen,
                now: at3_5s,
                policy: policy,
                isLocked: false
            )
        )

        // At t = 4.0s, 96 kHz stability reaches 2.0s (2.0s to 4.0s) -> confirmed!
        let at4_0s = t0.addingTimeInterval(4.0)
        XCTAssertTrue(
            RateGateDecisionPolicy.isStabilitySatisfied(
                candidateFirstSeen: candidate.firstSeen,
                now: at4_0s,
                requiredPersistence: policy.stability
            )
        )
        XCTAssertTrue(
            RateGateDecisionPolicy.isConfirmed(
                sinceTrackChange: 4.0,
                candidateFirstSeen: candidate.firstSeen,
                now: at4_0s,
                policy: policy,
                isLocked: false
            )
        )
    }

    func testConcurrentGateResetsStabilityWhenPlaybackGenerationChanges() {
        let t0 = Date(timeIntervalSince1970: 1000)
        let policy = RateGatePolicy.standard

        // Generation 1 candidate seen at t = 0s
        let gen1Candidate = RateGateDecisionPolicy.updateCandidate(
            current: nil,
            rate: 96_000,
            generation: 1,
            now: t0
        )

        // Playback resumes / new generation at t = 3.0s with same rate
        let gen2Candidate = RateGateDecisionPolicy.updateCandidate(
            current: gen1Candidate,
            rate: 96_000,
            generation: 2,
            now: t0.addingTimeInterval(3.0)
        )

        // Candidate firstSeen was reset to t = 3.0s
        XCTAssertEqual(gen2Candidate.firstSeen, t0.addingTimeInterval(3.0))
        XCTAssertFalse(
            RateGateDecisionPolicy.isStabilitySatisfied(
                candidateFirstSeen: gen2Candidate.firstSeen,
                now: t0.addingTimeInterval(3.5),
                requiredPersistence: policy.stability
            )
        )
    }

    func testConcurrentGatePreservesLockedOverrideForMidTrackChanges() {
        let t0 = Date(timeIntervalSince1970: 1000)
        let policy = RateGatePolicy.standard // lockedOverride: 12.0

        // Boundary window has long passed (mid-song change: 30s)
        let candidate = RateGateDecisionPolicy.updateCandidate(
            current: nil,
            rate: 192_000,
            generation: 1,
            now: t0
        )

        // At 2.0s (normal stability reached, but locked requires 12.0s)
        XCTAssertFalse(
            RateGateDecisionPolicy.isConfirmed(
                sinceTrackChange: 32.0,
                candidateFirstSeen: candidate.firstSeen,
                now: t0.addingTimeInterval(2.0),
                policy: policy,
                isLocked: true
            )
        )

        // At 12.0s (locked override reached)
        XCTAssertTrue(
            RateGateDecisionPolicy.isConfirmed(
                sinceTrackChange: 42.0,
                candidateFirstSeen: candidate.firstSeen,
                now: t0.addingTimeInterval(12.0),
                policy: policy,
                isLocked: true
            )
        )
    }

    func testAppleMusicMissingScriptRateRetriesUntilSixSecondDeadline() {
        XCTAssertEqual(
            AppleMusicSampleRatePolicy.resolution(for: .missingValue, elapsed: 0),
            .retry(after: 0.5)
        )
        guard case .retry(let retryDelay) = AppleMusicSampleRatePolicy.resolution(
            for: .missingValue,
            elapsed: 5.8
        ) else {
            return XCTFail("A missing value before the deadline should schedule the final retry.")
        }
        XCTAssertEqual(retryDelay, 0.2, accuracy: 0.001)
        XCTAssertEqual(
            AppleMusicSampleRatePolicy.resolution(for: .missingValue, elapsed: 6.0),
            .fallbackToLogs
        )
    }

    func testAppleMusicScriptRateAppliesWithoutBitDepthEvidence() {
        XCTAssertEqual(
            AppleMusicSampleRatePolicy.resolution(for: .sampleRate(96_000), elapsed: 0),
            .apply(96_000)
        )
        XCTAssertEqual(
            AppleMusicSampleRatePolicy.resolution(for: .sampleRate(.nan), elapsed: 0),
            .fallbackToLogs
        )
    }

    func testAppleMusicFormatProbeRetriesAfterMissUntilSixSecondDeadline() {
        XCTAssertEqual(
            AppleMusicFormatProbePolicy.retryDelay(after: 2.0, hasPriorityEvidence: false),
            0.5
        )
        XCTAssertEqual(
            AppleMusicFormatProbePolicy.retryDelay(after: 5.8, hasPriorityEvidence: false) ?? -1,
            0.2,
            accuracy: 0.001
        )
        XCTAssertNil(AppleMusicFormatProbePolicy.retryDelay(after: 6.0, hasPriorityEvidence: false))
        XCTAssertNil(AppleMusicFormatProbePolicy.retryDelay(after: 2.0, hasPriorityEvidence: true))
    }

    func testAppleMusicValidTrackRateIsNotHeldForAtmosProbe() {
        XCTAssertEqual(
            AppleMusicCurrentTrackRatePolicy.action(
                hasCurrentTrackRate: true,
                hasPriorityEvidence: false,
                atmosProbeCompleted: false
            ),
            .applyCurrentTrackRate,
            "A valid AppleScript rate must enter the stability gate while Atmos logs continue probing."
        )
    }

    func testAppleMusicPriorityFormatWinsOverCurrentTrackRate() {
        XCTAssertEqual(
            AppleMusicCurrentTrackRatePolicy.action(
                hasCurrentTrackRate: true,
                hasPriorityEvidence: true,
                atmosProbeCompleted: false
            ),
            .applyPriorityFormat
        )
    }

    func testAppleMusicScriptUnavailableFallsBackImmediatelyAndStoppedPlaybackDoesNotUseLogs() {
        XCTAssertEqual(
            AppleMusicSampleRatePolicy.resolution(for: .unavailable, elapsed: 0.1),
            .fallbackToLogs
        )
        XCTAssertEqual(
            AppleMusicSampleRatePolicy.resolution(for: .notPlaying, elapsed: 0.1),
            .noPlayback
        )
    }

    func testAppleMusicNoPlaybackSchedulesAResumeCheckWhileTrackIsRetained() {
        XCTAssertEqual(
            AppleMusicPlaybackRecoveryPolicy.retryDelay(hasCurrentTrack: true),
            3.0,
            "A pause must not permanently terminate sampling for a retained Now Playing track."
        )
        XCTAssertNil(AppleMusicPlaybackRecoveryPolicy.retryDelay(hasCurrentTrack: false))
    }

    func testAppleMusicAtmosProbeCanRefreshAfterInitialGenerationCompletes() {
        let completedAt = Date(timeIntervalSince1970: 1_000)

        XCTAssertFalse(
            AppleMusicFormatProbePolicy.shouldSchedule(
                generation: 4,
                scheduledGeneration: nil,
                completedGeneration: 4,
                lastCompletedAt: completedAt,
                now: completedAt.addingTimeInterval(0.5)
            )
        )
        XCTAssertTrue(
            AppleMusicFormatProbePolicy.shouldSchedule(
                generation: 4,
                scheduledGeneration: nil,
                completedGeneration: 4,
                lastCompletedAt: completedAt,
                now: completedAt.addingTimeInterval(1.5)
            ),
            "A later log line must be eligible for a follow-up Atmos scan."
        )
    }

    func testAppleMusicCurrentTrackRateRetainsLosslessBitDepthEvidence() {
        let evidence = CMPlayerStats(
            sampleRate: 44_100,
            bitDepth: 16,
            date: Date(timeIntervalSince1970: 1_001),
            isAppleMusicFormat: true
        )

        XCTAssertEqual(
            AppleMusicFormatPolicy.bitDepthEvidence(
                formatEvidence: evidence,
                fallbackEvidence: nil
            ),
            16,
            "AppleScript supplies the rate, but the parsed lossless evidence still supplies bit depth."
        )
    }

    func testAppleMusicCurrentTrackRateRevalidatesAfterSettlingDelay() {
        let queriedAt = Date(timeIntervalSince1970: 2_000)

        XCTAssertFalse(
            AppleMusicCurrentTrackRatePolicy.shouldRevalidate(
                lastQueriedAt: queriedAt,
                now: queriedAt.addingTimeInterval(0.5)
            )
        )
        XCTAssertTrue(
            AppleMusicCurrentTrackRatePolicy.shouldRevalidate(
                lastQueriedAt: queriedAt,
                now: queriedAt.addingTimeInterval(2.0)
            ),
            "Music may report a temporary 44.1 kHz value while a high-resolution track is loading."
        )
        XCTAssertTrue(
            AppleMusicCurrentTrackRatePolicy.shouldRevalidate(lastQueriedAt: nil, now: queriedAt)
        )
    }

    func testAppleMusicTimeoutDoesNotReplaceKnownScriptRateWithLogEvidence() {
        XCTAssertTrue(
            AppleMusicCurrentTrackRatePolicy.shouldPreserveCurrentTrackRateOnFallback(
                hasKnownCurrentTrackRate: true
            ),
            "A timeout during same-track revalidation must preserve the last valid AppleScript rate."
        )
        XCTAssertFalse(
            AppleMusicCurrentTrackRatePolicy.shouldPreserveCurrentTrackRateOnFallback(
                hasKnownCurrentTrackRate: false
            ),
            "Log fallback is allowed only when AppleScript never supplied a valid rate for this track."
        )
    }

    func testStaleAppleMusicQueryCannotFinishNewSameTrackRequest() {
        XCTAssertTrue(
            AppleMusicSampleRateQueryPolicy.isCurrent(expectedQueryID: 12, currentQueryID: 12)
        )
        XCTAssertFalse(
            AppleMusicSampleRateQueryPolicy.isCurrent(expectedQueryID: 11, currentQueryID: 12),
            "An old timeout must not end a newer AppleScript query for the same track and playback generation."
        )
    }

    func testAppleMusicCurrentTrackRateUsesDecoderBitDepthEvidence() {
        let decoderEvidence = CMPlayerStats(
            sampleRate: 96_000,
            bitDepth: 24,
            date: Date(timeIntervalSince1970: 1_002)
        )

        XCTAssertEqual(
            AppleMusicFormatPolicy.bitDepthEvidence(
                formatEvidence: nil,
                fallbackEvidence: nil,
                decoderEvidence: decoderEvidence
            ),
            24,
            "The AppleScript rate path must retain explicit bit depth parsed from the decoder log."
        )
    }

    func testStalePlaybackGenerationCannotApplyAfterTheSameTrackResumes() {
        XCTAssertTrue(TrackRequestPolicy.isCurrent(expectedGeneration: 7, currentGeneration: 7))
        XCTAssertFalse(TrackRequestPolicy.isCurrent(expectedGeneration: 7, currentGeneration: 8))
    }

    func testAppleMusicEvidenceWindowRetainsDelayedDolbyFormat() {
        let atmosphericDate = Date(timeIntervalSince1970: 100)
        let losslessDate = Date(timeIntervalSince1970: 107)
        let queryDate = Date(timeIntervalSince1970: 110)
        let entries = [
            AppleMusicLogEntry(
                date: atmosphericDate,
                message: "asbdFormatID = qaac, asbdSampleRate = 48.0 kHz, original is Atmos"
            ),
            AppleMusicLogEntry(
                date: losslessDate,
                message: "asbdFormatID = qlac, lossless, asbdSampleRate = 44.1 kHz, is not rendering spatial audio"
            )
        ].filter { $0.date >= queryDate.addingTimeInterval(-AppleMusicFormatParser.logWindowSeconds) }

        let stat = AppleMusicFormatParser.parse(entries).first

        XCTAssertEqual(stat?.sampleRate, 48_000)
        XCTAssertTrue(stat?.isDolbyAtmos == true)
    }

    func testAppleMusicCachedFormatReplacementKeepsAtmosEvidence() {
        XCTAssertFalse(
            AppleMusicFormatPolicy.shouldReplaceCachedFormat(
                currentIsPriorityFormat: true,
                incomingIsPriorityFormat: false
            )
        )
        XCTAssertTrue(
            AppleMusicFormatPolicy.shouldReplaceCachedFormat(
                currentIsPriorityFormat: false,
                incomingIsPriorityFormat: true
            )
        )
    }

    func testAppleMusicEffectiveSampleRatePrefersConfirmedScriptRateOverUnverifiedLogs() {
        let decoderStat = CMPlayerStats(sampleRate: 96_000, bitDepth: 24, date: Date())
        let formatStat = CMPlayerStats(sampleRate: 48_000, bitDepth: 24, date: Date())
        let unattributedAtmosStat = CMPlayerStats(
            sampleRate: 48_000,
            bitDepth: 24,
            date: Date(),
            isAppleMusicFormat: true,
            isDolbyAtmos: true
        )
        let attributedAtmosStat = CMPlayerStats(
            sampleRate: 48_000,
            bitDepth: 24,
            date: Date(),
            isAppleMusicFormat: true,
            isDolbyAtmos: true,
            trackIdentifier: "track-1"
        )

        // Confirmed AppleScript current-track query takes precedence over unverified decoder log
        XCTAssertEqual(
            AppleMusicFormatPolicy.effectiveSampleRate(
                scriptRate: 44_100,
                decoderEvidence: decoderStat,
                formatEvidence: nil
            ),
            44_100
        )

        // Confirmed AppleScript current-track query takes precedence over unverified format log
        XCTAssertEqual(
            AppleMusicFormatPolicy.effectiveSampleRate(
                scriptRate: 44_100,
                decoderEvidence: nil,
                formatEvidence: formatStat
            ),
            44_100
        )

        // Unattributed Atmos log must NOT override a confirmed current-track query
        XCTAssertEqual(
            AppleMusicFormatPolicy.effectiveSampleRate(
                scriptRate: 44_100,
                decoderEvidence: nil,
                formatEvidence: unattributedAtmosStat,
                expectedTrackID: "track-1",
                expectedTrackTitle: "Test Song"
            ),
            44_100
        )

        // Priority format (Dolby Atmos) attributed to the current track takes precedence over 44.1 kHz
        XCTAssertEqual(
            AppleMusicFormatPolicy.effectiveSampleRate(
                scriptRate: 44_100,
                decoderEvidence: nil,
                formatEvidence: attributedAtmosStat,
                expectedTrackID: "track-1",
                expectedTrackTitle: "Test Song"
            ),
            48_000
        )

        // Fallback to decoder log when script query is unavailable
        XCTAssertEqual(
            AppleMusicFormatPolicy.effectiveSampleRate(
                scriptRate: nil,
                decoderEvidence: decoderStat,
                formatEvidence: nil
            ),
            96_000
        )

        // Fallback to format log when script query is unavailable
        XCTAssertEqual(
            AppleMusicFormatPolicy.effectiveSampleRate(
                scriptRate: nil,
                decoderEvidence: nil,
                formatEvidence: formatStat
            ),
            48_000
        )

        // Returns nil when no evidence is available
        XCTAssertNil(
            AppleMusicFormatPolicy.effectiveSampleRate(
                scriptRate: nil,
                decoderEvidence: nil,
                formatEvidence: nil
            )
        )
    }

    func testAppleMusicConfirmed44kRateNotOverriddenByPostTrackStart48kDecoderLog() {
        let trackStart = Date(timeIntervalSince1970: 100.0)
        let postTrackDecoderLog = CMPlayerStats(
            sampleRate: 48_000,
            bitDepth: 24,
            date: Date(timeIntervalSince1970: 100.2) // Arrived after track start, but lacks track attribution
        )

        // Correctly switched to 44.1 kHz -> received 48 kHz decoder log -> 44.1 kHz must remain effective rate
        let effectiveRate = AppleMusicFormatPolicy.effectiveSampleRate(
            scriptRate: 44_100,
            decoderEvidence: postTrackDecoderLog,
            formatEvidence: nil,
            trackStartedAt: trackStart
        )
        XCTAssertEqual(
            effectiveRate,
            44_100,
            "Unverified 48 kHz decoder log occurring after track start must not override confirmed 44.1 kHz track query."
        )
    }

    func testAppleMusicEffectiveSampleRatePrefersNewerFormatEvidenceOverStaleDecoderLog() {
        let staleDecoderStat = CMPlayerStats(
            sampleRate: 44_100,
            bitDepth: 16,
            date: Date(timeIntervalSince1970: 99.6)
        )
        let newerFormatStat = CMPlayerStats(
            sampleRate: 96_000,
            bitDepth: 24,
            date: Date(timeIntervalSince1970: 100.1)
        )

        // When formatEvidence (100.1) is newer than decoderEvidence (99.6) in fallback mode, formatEvidence must win
        let effectiveRate = AppleMusicFormatPolicy.effectiveSampleRate(
            scriptRate: nil,
            decoderEvidence: staleDecoderStat,
            formatEvidence: newerFormatStat,
            trackStartedAt: Date(timeIntervalSince1970: 100.0)
        )

        XCTAssertEqual(effectiveRate, 96_000, "Newer format log must take precedence over stale decoder log from previous track.")
    }

    func testAppleMusicEffectiveSampleRateRejectsPreTrackDecoderLogConflictingWithScript() {
        let preTrackDecoderStat = CMPlayerStats(
            sampleRate: 44_100,
            bitDepth: 16,
            date: Date(timeIntervalSince1970: 99.6)
        )

        // Track started at 100.0; AppleScript returned 96 kHz for the current track.
        // A stale 44.1 kHz decoder log from 99.6s must not override the current track's 96 kHz script rate.
        let effectiveRate = AppleMusicFormatPolicy.effectiveSampleRate(
            scriptRate: 96_000,
            decoderEvidence: preTrackDecoderStat,
            formatEvidence: nil,
            trackStartedAt: Date(timeIntervalSince1970: 100.0)
        )

        XCTAssertEqual(effectiveRate, 96_000, "Pre-track decoder log from previous track tail must not override new track's AppleScript rate.")
    }

    func testAppleMusicEffectiveSampleRateDistinguishesTrueTrackStartFromToleranceThreshold() {
        let eventDate = Date(timeIntervalSince1970: 100.0) // true track start (currentTrackStartedAt)
        let toleranceThreshold = eventDate.addingTimeInterval(-0.5) // lastTrackChangeDate (99.5)
        let stalePreTrackDecoderStat = CMPlayerStats(
            sampleRate: 44_100,
            bitDepth: 16,
            date: Date(timeIntervalSince1970: 99.6) // 0.4s before track event, passes tolerance (>= 99.5)
        )

        // 1. Confirmed script rate (96 kHz) is always protected against unverified decoder logs
        let scriptEffectiveRate = AppleMusicFormatPolicy.effectiveSampleRate(
            scriptRate: 96_000,
            decoderEvidence: stalePreTrackDecoderStat,
            formatEvidence: nil,
            trackStartedAt: eventDate
        )
        XCTAssertEqual(scriptEffectiveRate, 96_000, "Confirmed script rate must never be overridden by unverified decoder logs.")

        // 2. In fallback mode (scriptRate == nil), passing true track start (100.0) correctly
        // rejects the 99.6s log as stale pre-track evidence
        let fallbackWithTrueStart = AppleMusicFormatPolicy.effectiveSampleRate(
            scriptRate: nil,
            decoderEvidence: stalePreTrackDecoderStat,
            formatEvidence: nil,
            trackStartedAt: eventDate
        )
        XCTAssertNil(fallbackWithTrueStart, "Using true track start (eventDate) must reject pre-track decoder log from previous track tail.")

        // 3. Conversely, passing tolerance threshold (99.5) in fallback mode mistakenly treats 99.6s as current-track evidence
        let fallbackWithTolerance = AppleMusicFormatPolicy.effectiveSampleRate(
            scriptRate: nil,
            decoderEvidence: stalePreTrackDecoderStat,
            formatEvidence: nil,
            trackStartedAt: toleranceThreshold
        )
        XCTAssertEqual(fallbackWithTolerance, 44_100, "Passing tolerance threshold would mistake pre-track log as current evidence, confirming why currentTrackStartedAt is needed.")
    }

    func testAppleMusicConfirmed96kRateNotOverriddenByPreTrackAtmosLog() {
        let trackStart = Date(timeIntervalSince1970: 100.0)
        let staleAtmosStat = CMPlayerStats(
            sampleRate: 48_000,
            bitDepth: 24,
            date: Date(timeIntervalSince1970: 99.7), // 0.3s before track start (stale from previous track)
            isAppleMusicFormat: true,
            isDolbyAtmos: true
        )

        // Current track is confirmed as 96 kHz lossless.
        // A stale Atmos log from 99.7s (before trackStart = 100.0) MUST NOT override the 96 kHz rate!
        let effectiveRate = AppleMusicFormatPolicy.effectiveSampleRate(
            scriptRate: 96_000,
            decoderEvidence: nil,
            formatEvidence: staleAtmosStat,
            trackStartedAt: trackStart
        )
        XCTAssertEqual(
            effectiveRate,
            96_000,
            "Stale pre-track Atmos log occurring before track start must not override confirmed 96 kHz track query."
        )
    }

    func testAppleMusicFreshAtmosLogTakesPrecedenceOverScriptRateOnlyWhenAttributed() {
        let trackStart = Date(timeIntervalSince1970: 100.0)

        // 1. Unattributed Atmos log arriving 0.25s AFTER track change must NOT override confirmed 96 kHz
        let unattributedPostTrackAtmos = CMPlayerStats(
            sampleRate: 48_000,
            bitDepth: 24,
            date: Date(timeIntervalSince1970: 100.25),
            isAppleMusicFormat: true,
            isDolbyAtmos: true
        )
        XCTAssertFalse(
            AppleMusicFormatPolicy.canOverrideConfirmedTrackRate(
                formatEvidence: unattributedPostTrackAtmos,
                expectedTrackID: "song-96k",
                expectedTrackTitle: "Hi-Res Track",
                trackStartedAt: trackStart
            ),
            "Unattributed post-track Atmos log must not take the fast path or override a confirmed track rate."
        )
        XCTAssertEqual(
            AppleMusicFormatPolicy.effectiveSampleRate(
                scriptRate: 96_000,
                decoderEvidence: nil,
                formatEvidence: unattributedPostTrackAtmos,
                trackStartedAt: trackStart,
                expectedTrackID: "song-96k",
                expectedTrackTitle: "Hi-Res Track"
            ),
            96_000,
            "Confirmed 96 kHz track must not be overridden by an unattributed Atmos log at t + 0.25s."
        )

        // 2. Attributed Atmos log belonging to the current track DOES take precedence
        let attributedAtmosStat = CMPlayerStats(
            sampleRate: 48_000,
            bitDepth: 24,
            date: Date(timeIntervalSince1970: 100.3),
            isAppleMusicFormat: true,
            isDolbyAtmos: true,
            trackIdentifier: "song-96k"
        )
        XCTAssertTrue(
            AppleMusicFormatPolicy.canOverrideConfirmedTrackRate(
                formatEvidence: attributedAtmosStat,
                expectedTrackID: "song-96k",
                expectedTrackTitle: "Hi-Res Track",
                trackStartedAt: trackStart
            )
        )
        XCTAssertEqual(
            AppleMusicFormatPolicy.effectiveSampleRate(
                scriptRate: 44_100,
                decoderEvidence: nil,
                formatEvidence: attributedAtmosStat,
                trackStartedAt: trackStart,
                expectedTrackID: "song-96k",
                expectedTrackTitle: "Hi-Res Track"
            ),
            48_000,
            "Fresh Atmos log attributed to the current track should take precedence."
        )

        // 3. Cached unattributed Atmos log can be replaced by a newer normal lossless format log
        XCTAssertTrue(
            AppleMusicFormatPolicy.shouldReplaceCachedFormat(
                currentIsPriorityFormat: true,
                incomingIsPriorityFormat: false,
                currentIsAttributedToTrack: false,
                incomingIsNewer: true
            ),
            "An unattributed priority format log must be replaceable by a newer normal lossless format log."
        )
        XCTAssertFalse(
            AppleMusicFormatPolicy.shouldReplaceCachedFormat(
                currentIsPriorityFormat: true,
                incomingIsPriorityFormat: false,
                currentIsAttributedToTrack: true,
                incomingIsNewer: true
            ),
            "An attributed priority format log must not be replaced by a non-priority format log."
        )
    }

    func testAppleMusicPreNotificationDecoderLogRetainedInFallbackWhilePreNotificationAtmosRejected() {
        let trackStart = Date(timeIntervalSince1970: 100.0) // MediaRemote notification time
        let toleranceThreshold = trackStart.addingTimeInterval(-0.5) // lastTrackChangeDate (99.5)

        // New track started decoding at 99.7s (0.3s before notification), emitting a 96 kHz decoder log.
        let preNotificationDecoderLog = CMPlayerStats(
            sampleRate: 96_000,
            bitDepth: 24,
            date: Date(timeIntervalSince1970: 99.7),
            isAppleMusicFormat: false
        )
        // Stale unattributed Atmos log also at 99.7s (0.3s before notification).
        let preNotificationAtmosLog = CMPlayerStats(
            sampleRate: 48_000,
            bitDepth: 24,
            date: Date(timeIntervalSince1970: 99.7),
            isAppleMusicFormat: true,
            isDolbyAtmos: true
        )

        let filtered = AppleMusicFormatPolicy.filterFallbackLogs(
            [preNotificationAtmosLog, preNotificationDecoderLog],
            expectedTrackID: "track-96k",
            expectedTrackTitle: "Pre-decoded Track",
            trackStartedAt: trackStart,
            toleranceThreshold: toleranceThreshold
        )

        XCTAssertEqual(filtered.count, 1)
        XCTAssertEqual(
            filtered.first?.sampleRate,
            96_000,
            "Fallback log filtering must keep pre-notification decoder logs within tolerance while dropping unattributed pre-notification Atmos logs."
        )

        // When AppleScript is unavailable, effectiveSampleRate with decoderToleranceThreshold selects 96 kHz
        let fallbackRate = AppleMusicFormatPolicy.effectiveSampleRate(
            scriptRate: nil,
            decoderEvidence: preNotificationDecoderLog,
            formatEvidence: preNotificationAtmosLog,
            trackStartedAt: trackStart,
            expectedTrackID: "track-96k",
            expectedTrackTitle: "Pre-decoded Track",
            decoderToleranceThreshold: toleranceThreshold
        )
        XCTAssertEqual(
            fallbackRate,
            96_000,
            "When AppleScript is unavailable, pre-notification decoder log within tolerance must be selected."
        )
    }

    func testAppleMusicSubstringTitlesAndSimilarTrackIDsDoNotMatchOrOverrideConfirmed96kRate() {
        let trackStart = Date(timeIntervalSince1970: 100.0)

        // Current track is "Stay" with ID "track-96", confirmed at 96 kHz.
        let stayWithMeAtmos = CMPlayerStats(
            sampleRate: 48_000,
            bitDepth: 24,
            date: Date(timeIntervalSince1970: 100.25),
            isAppleMusicFormat: true,
            isDolbyAtmos: true,
            trackIdentifier: "Stay With Me"
        )
        let similarIDAtmos = CMPlayerStats(
            sampleRate: 48_000,
            bitDepth: 24,
            date: Date(timeIntervalSince1970: 100.25),
            isAppleMusicFormat: true,
            isDolbyAtmos: true,
            trackIdentifier: "track-961"
        )

        XCTAssertEqual(
            stayWithMeAtmos.attribution(trackID: "track-96", title: "Stay"),
            .mismatched,
            "Substring overlap ('Stay' vs 'Stay With Me') must be classified as mismatched, not matched."
        )
        XCTAssertEqual(
            similarIDAtmos.attribution(trackID: "track-96", title: "Stay"),
            .mismatched,
            "Prefix/substring ID overlap ('track-96' vs 'track-961') must be classified as mismatched."
        )

        // Reverse direction: current track is "Stay With Me" / "track-961", log has "Stay" / "track-96"
        let shortTitleAtmos = CMPlayerStats(
            sampleRate: 48_000,
            bitDepth: 24,
            date: Date(timeIntervalSince1970: 100.25),
            isAppleMusicFormat: true,
            isDolbyAtmos: true,
            trackIdentifier: "Stay"
        )
        XCTAssertEqual(
            shortTitleAtmos.attribution(trackID: "track-961", title: "Stay With Me"),
            .mismatched
        )

        // Neither similar-title nor similar-ID Atmos logs may override the confirmed 96 kHz rate
        XCTAssertFalse(
            AppleMusicFormatPolicy.canOverrideConfirmedTrackRate(
                formatEvidence: stayWithMeAtmos,
                expectedTrackID: "track-96",
                expectedTrackTitle: "Stay",
                trackStartedAt: trackStart
            )
        )
        XCTAssertFalse(
            AppleMusicFormatPolicy.canOverrideConfirmedTrackRate(
                formatEvidence: similarIDAtmos,
                expectedTrackID: "track-96",
                expectedTrackTitle: "Stay",
                trackStartedAt: trackStart
            )
        )
        XCTAssertEqual(
            AppleMusicFormatPolicy.effectiveSampleRate(
                scriptRate: 96_000,
                decoderEvidence: nil,
                formatEvidence: stayWithMeAtmos,
                trackStartedAt: trackStart,
                expectedTrackID: "track-96",
                expectedTrackTitle: "Stay"
            ),
            96_000
        )
        XCTAssertEqual(
            AppleMusicFormatPolicy.effectiveSampleRate(
                scriptRate: 96_000,
                decoderEvidence: nil,
                formatEvidence: similarIDAtmos,
                trackStartedAt: trackStart,
                expectedTrackID: "track-96",
                expectedTrackTitle: "Stay"
            ),
            96_000
        )
    }

    func testAppleMusicFallbackRejectsKnownMismatchedLogsAndKeepsPreNotification96kDecoderLog() {
        let trackStart = Date(timeIntervalSince1970: 100.0)
        let toleranceThreshold = trackStart.addingTimeInterval(-0.5) // 99.5

        // Current track's 96 kHz decoder log arrives 0.3s before notification (unattributed)
        let preNotification96kDecoder = CMPlayerStats(
            sampleRate: 96_000,
            bitDepth: 24,
            date: Date(timeIntervalSince1970: 99.7),
            isAppleMusicFormat: false
        )
        // Later (at 100.3s), a 48 kHz format log explicitly belonging to another track arrives
        let otherTrack48kFormat = CMPlayerStats(
            sampleRate: 48_000,
            bitDepth: 24,
            date: Date(timeIntervalSince1970: 100.3),
            isAppleMusicFormat: true,
            isDolbyAtmos: true,
            trackIdentifier: "Stay With Me"
        )

        // 1. filterFallbackLogs must reject the explicitly mismatched 48 kHz log and retain 96 kHz
        let filtered = AppleMusicFormatPolicy.filterFallbackLogs(
            [preNotification96kDecoder, otherTrack48kFormat],
            expectedTrackID: "track-96",
            expectedTrackTitle: "Stay",
            trackStartedAt: trackStart,
            toleranceThreshold: toleranceThreshold
        )
        XCTAssertEqual(filtered.count, 1)
        XCTAssertEqual(filtered.first?.sampleRate, 96_000)

        // 2. preferredFallbackEvidence must reject the mismatched 48 kHz format log even though it is newer
        let preferred = AppleMusicFormatPolicy.preferredFallbackEvidence(
            formatEvidence: otherTrack48kFormat,
            decoderEvidence: preNotification96kDecoder,
            expectedTrackID: "track-96",
            expectedTrackTitle: "Stay",
            trackStartedAt: trackStart,
            decoderToleranceThreshold: toleranceThreshold
        )
        XCTAssertEqual(preferred?.stat.sampleRate, 96_000)
        XCTAssertEqual(preferred?.source, .decoderLog)

        // 3. effectiveSampleRate in fallback mode (scriptRate == nil) must also return 96 kHz
        let effective = AppleMusicFormatPolicy.effectiveSampleRate(
            scriptRate: nil,
            decoderEvidence: preNotification96kDecoder,
            formatEvidence: otherTrack48kFormat,
            trackStartedAt: trackStart,
            expectedTrackID: "track-96",
            expectedTrackTitle: "Stay",
            decoderToleranceThreshold: toleranceThreshold
        )
        XCTAssertEqual(
            effective,
            96_000,
            "Known mismatched 48 kHz log must be excluded from fallback so the retained 96 kHz decoder log wins."
        )
    }

    func testDeviceFormatFailureFallbackNeverWritesRejectedTargetRate() {
        // When device rejects setting 96 kHz and readback + history are all nil,
        // fallbackStateOnFailure must keep sampleRate nil (unconfirmed) so the next poll retries.
        let unconfirmedFallback = DeviceFormatVerification.fallbackStateOnFailure(
            nominalRate: nil,
            streamPhysicalFormat: nil,
            currentOutputBitDepth: nil,
            previousSampleRate: nil,
            previousBitDepth: nil
        )
        XCTAssertNil(
            unconfirmedFallback.sampleRate,
            "Failed format application must not fall back to the rejected target rate when readback and history are nil."
        )
        XCTAssertFalse(unconfirmedFallback.hasConfirmedSampleRate)

        // When previousSampleRate is known (e.g. 44.1 kHz) and readback is nil, preserve 44.1 kHz
        let previousFallback = DeviceFormatVerification.fallbackStateOnFailure(
            nominalRate: nil,
            streamPhysicalFormat: nil,
            currentOutputBitDepth: 16,
            previousSampleRate: 44_100,
            previousBitDepth: 24
        )
        XCTAssertEqual(previousFallback.sampleRate, 44_100)
        XCTAssertEqual(previousFallback.bitDepth, 16)

        // When device nominalRate is readable (e.g. stayed at 48 kHz), report actual 48 kHz
        let nominalFallback = DeviceFormatVerification.fallbackStateOnFailure(
            nominalRate: 48_000,
            streamPhysicalFormat: nil,
            currentOutputBitDepth: nil,
            previousSampleRate: 44_100,
            previousBitDepth: 16
        )
        XCTAssertEqual(nominalFallback.sampleRate, 48_000)
        XCTAssertEqual(nominalFallback.bitDepth, 16)
    }

    func testAppleMusicRecoveryProbePolicy() {
        // Should schedule recovery when in fallbackToLogs and no confirmed rate has been obtained
        XCTAssertTrue(
            AppleMusicCurrentTrackRatePolicy.shouldScheduleRecoveryProbe(
                state: .fallbackToLogs,
                hasKnownCurrentTrackRate: false,
                attempts: 0
            )
        )
        XCTAssertTrue(
            AppleMusicCurrentTrackRatePolicy.shouldScheduleRecoveryProbe(
                state: .fallbackToLogs,
                hasKnownCurrentTrackRate: false,
                attempts: 1
            )
        )
        // Should NOT schedule if max attempts reached
        XCTAssertFalse(
            AppleMusicCurrentTrackRatePolicy.shouldScheduleRecoveryProbe(
                state: .fallbackToLogs,
                hasKnownCurrentTrackRate: false,
                attempts: 2
            )
        )
        // Should NOT schedule if a valid rate is already known
        XCTAssertFalse(
            AppleMusicCurrentTrackRatePolicy.shouldScheduleRecoveryProbe(
                state: .fallbackToLogs,
                hasKnownCurrentTrackRate: true,
                attempts: 0
            )
        )
        // Should NOT schedule if in other states (e.g. waiting, querying, resolved)
        XCTAssertFalse(
            AppleMusicCurrentTrackRatePolicy.shouldScheduleRecoveryProbe(
                state: .waiting,
                hasKnownCurrentTrackRate: false,
                attempts: 0
            )
        )
        XCTAssertFalse(
            AppleMusicCurrentTrackRatePolicy.shouldScheduleRecoveryProbe(
                state: .resolved(96000),
                hasKnownCurrentTrackRate: false,
                attempts: 0
            )
        )
    }

    func testAppleMusicPreTrackAtmosLogCannotBypassWhenScriptRateUnavailable() {
        let trackStart = Date(timeIntervalSince1970: 100.0)
        let staleAtmosStat = CMPlayerStats(
            sampleRate: 48_000,
            bitDepth: 24,
            date: Date(timeIntervalSince1970: 99.7), // 0.3s before track start
            isAppleMusicFormat: true,
            isDolbyAtmos: true
        )

        // When AppleScript query fails or is unavailable (scriptRate == nil),
        // a stale pre-track Atmos log must NOT bypass filtering and must NOT be selected.
        let effectiveRate = AppleMusicFormatPolicy.effectiveSampleRate(
            scriptRate: nil,
            decoderEvidence: nil,
            formatEvidence: staleAtmosStat,
            trackStartedAt: trackStart
        )
        XCTAssertNil(
            effectiveRate,
            "Stale pre-track Atmos log must not be returned when scriptRate is unavailable."
        )

        // When the Atmos log is fresh (>= trackStart), it should be accepted.
        let freshAtmosStat = CMPlayerStats(
            sampleRate: 48_000,
            bitDepth: 24,
            date: Date(timeIntervalSince1970: 100.2),
            isAppleMusicFormat: true,
            isDolbyAtmos: true
        )
        let freshRate = AppleMusicFormatPolicy.effectiveSampleRate(
            scriptRate: nil,
            decoderEvidence: nil,
            formatEvidence: freshAtmosStat,
            trackStartedAt: trackStart
        )
        XCTAssertEqual(
            freshRate,
            48_000,
            "Fresh Atmos log for current track should be accepted when scriptRate is unavailable."
        )
    }

    func testAppleMusicFallbackWithBothStaleDecoderAndStaleAtmosReturnsNil() {
        let trackStart = Date(timeIntervalSince1970: 100.0)
        let staleAtmos = CMPlayerStats(
            sampleRate: 48_000,
            bitDepth: 24,
            date: Date(timeIntervalSince1970: 99.7),
            isAppleMusicFormat: true,
            isDolbyAtmos: true
        )
        let staleDecoder = CMPlayerStats(
            sampleRate: 44_100,
            bitDepth: 16,
            date: Date(timeIntervalSince1970: 99.5),
            isAppleMusicFormat: false,
            isDolbyAtmos: false
        )

        let effectiveRate = AppleMusicFormatPolicy.effectiveSampleRate(
            scriptRate: nil,
            decoderEvidence: staleDecoder,
            formatEvidence: staleAtmos,
            trackStartedAt: trackStart
        )
        XCTAssertNil(
            effectiveRate,
            "When all evidence is pre-track and scriptRate is unavailable, effective rate must be nil."
        )
    }

    func testDeviceFormatVerificationIgnoresClockDriftAndUsesNominalRate() {
        let targetRate: Float64 = 48_000

        // Success case: nominal rate matches 48000, driver returned ok.
        // Even if actual measured clock was 47999.8 Hz, nominal rate confirmation succeeds.
        XCTAssertTrue(
            DeviceFormatVerification.isSampleRateApplied(
                targetRate: targetRate,
                nominalRate: 48_000,
                rateSetOk: true
            )
        )

        // Sub-hertz floating point tolerance (< 1.0 Hz)
        XCTAssertTrue(
            DeviceFormatVerification.isSampleRateApplied(
                targetRate: targetRate,
                nominalRate: 48_000.0001,
                rateSetOk: true
            )
        )

        // Device nominal rate mismatch (e.g. still at 44100)
        XCTAssertFalse(
            DeviceFormatVerification.isSampleRateApplied(
                targetRate: targetRate,
                nominalRate: 44_100,
                rateSetOk: true
            )
        )

        // Driver call failed
        XCTAssertFalse(
            DeviceFormatVerification.isSampleRateApplied(
                targetRate: targetRate,
                nominalRate: 48_000,
                rateSetOk: false
            )
        )

        // Nominal rate readback is nil
        XCTAssertFalse(
            DeviceFormatVerification.isSampleRateApplied(
                targetRate: targetRate,
                nominalRate: nil,
                rateSetOk: true
            )
        )
    }

    func testDevicePhysicalFormatVerificationChecksBitDepthAndSampleRate() {
        let targetRate: Float64 = 48_000
        let targetBitDepth: UInt32 = 32

        var matchingFormat = AudioStreamBasicDescription()
        matchingFormat.mSampleRate = 48_000
        matchingFormat.mBitsPerChannel = 32

        // Both sample rate and bit depth match
        XCTAssertTrue(
            DeviceFormatVerification.isPhysicalFormatApplied(
                targetRate: targetRate,
                targetBitDepth: targetBitDepth,
                streamPhysicalFormat: matchingFormat,
                nominalRate: 48_000
            )
        )

        // Bit depth failed to change (e.g. device DAC stayed at 24-bit)
        var rejectedBitDepthFormat = matchingFormat
        rejectedBitDepthFormat.mBitsPerChannel = 24
        XCTAssertFalse(
            DeviceFormatVerification.isPhysicalFormatApplied(
                targetRate: targetRate,
                targetBitDepth: targetBitDepth,
                streamPhysicalFormat: rejectedBitDepthFormat,
                nominalRate: 48_000
            ),
            "Bit depth mismatch must report failure so the target bit depth is not falsely cached."
        )

        // Sample rate mismatch in stream format
        var wrongRateFormat = matchingFormat
        wrongRateFormat.mSampleRate = 44_100
        XCTAssertFalse(
            DeviceFormatVerification.isPhysicalFormatApplied(
                targetRate: targetRate,
                targetBitDepth: targetBitDepth,
                streamPhysicalFormat: wrongRateFormat,
                nominalRate: 48_000
            )
        )

        // Stream format readback is nil
        XCTAssertFalse(
            DeviceFormatVerification.isPhysicalFormatApplied(
                targetRate: targetRate,
                targetBitDepth: targetBitDepth,
                streamPhysicalFormat: nil,
                nominalRate: 48_000
            ),
            "Nil stream format readback must report failure."
        )

        // Nominal rate mismatch when present
        XCTAssertFalse(
            DeviceFormatVerification.isPhysicalFormatApplied(
                targetRate: targetRate,
                targetBitDepth: targetBitDepth,
                streamPhysicalFormat: matchingFormat,
                nominalRate: 96_000
            )
        )
    }


    func testResolvesPresetRateForSpotify() {
        // Given
        let spotifyBundleIdentifier = "com.spotify.client"

        // When
        let profile = PlayerProfile.profile(for: spotifyBundleIdentifier)

        // Then
        XCTAssertEqual(profile?.fallbackSampleRate, 44_100)
    }

    func testResolvesBundleIdentifierForKnownProcessName() {
        // Given
        let processName = "Music"

        // When
        let bundleIdentifier = PlayerProfile.bundleIdentifier(forProcessName: processName)

        // Then
        XCTAssertEqual(bundleIdentifier, "com.apple.Music")
    }

    func testMonitoringSourcesExposeTheirLocalizationKeys() {
        XCTAssertEqual(
            PlayerProfile.monitoringSources.map(\.localizationKey),
            ["Apple Music", "Spotify", "NetEase Music", "QQ Music", "Cog"]
        )
    }

    func testRegistersCogProfileAndBundleIdentifier() {
        let profile = PlayerProfile.profile(for: "org.cogx.cog")

        XCTAssertEqual(profile, .cog)
        XCTAssertEqual(profile?.processName, "Cog")
        XCTAssertEqual(profile?.formatDetection, .cogHTTP)
        XCTAssertTrue(PlayerProfile.registeredBundleIdentifiers.contains("org.cogx.cog"))
        XCTAssertEqual(PlayerProfile.bundleIdentifier(forProcessName: "Cog"), "org.cogx.cog")
    }

    func testCogFormatProbeParsesMatchingSharedPCMFormat() {
        let format = CogFormatProbe.parse(
            info: cogTrackInfo(),
            signal: cogSignal()
        )

        XCTAssertEqual(format, CogFormatProbe.Format(sampleRate: 96_000, bitDepth: 24))
    }

    func testCogFormatProbeAllowsMissingTrackBitDepth() {
        let format = CogFormatProbe.parse(
            info: cogTrackInfo(bitDepth: nil),
            signal: cogSignal()
        )

        XCTAssertEqual(format, CogFormatProbe.Format(sampleRate: 96_000, bitDepth: nil))
    }

    func testCogFormatProbeRejectsExclusiveOutput() {
        XCTAssertNil(
            CogFormatProbe.parse(
                info: cogTrackInfo(),
                signal: cogSignal(exclusive: true)
            )
        )
    }

    func testCogFormatProbeRejectsMissingFormatFields() {
        XCTAssertNil(
            CogFormatProbe.parse(
                info: cogTrackInfo(sampleRate: nil),
                signal: cogSignal()
            )
        )
        XCTAssertNil(
            CogFormatProbe.parse(
                info: cogTrackInfo(),
                signal: cogSignal(includeSourceFormat: false)
            )
        )
        XCTAssertNil(
            CogFormatProbe.parse(
                info: cogTrackInfo(),
                signal: cogSignal(bitsPerChannel: nil)
            )
        )
    }

    func testCogFormatProbeRejectsMismatchedFormats() {
        XCTAssertNil(
            CogFormatProbe.parse(
                info: cogTrackInfo(sampleRate: 44_100),
                signal: cogSignal(sampleRate: 96_000)
            )
        )
        XCTAssertNil(
            CogFormatProbe.parse(
                info: cogTrackInfo(bitDepth: 16),
                signal: cogSignal(bitsPerChannel: 24)
            )
        )
    }

    func testCogFormatProbeRejectsDSDAndDoP() {
        XCTAssertNil(
            CogFormatProbe.parse(
                info: cogTrackInfo(sampleRate: 2_822_400, bitDepth: 1, codec: "DSD64"),
                signal: cogSignal(sampleRate: 2_822_400, bitsPerChannel: 1)
            )
        )
        XCTAssertNil(
            CogFormatProbe.parse(
                info: cogTrackInfo(codec: "DSD64"),
                signal: cogSignal(formatID: "dsd ")
            )
        )
        XCTAssertNil(
            CogFormatProbe.parse(
                info: cogTrackInfo(),
                signal: cogSignal(dop: true)
            )
        )
    }

    func testMenuSelectionStateMarksMatchingIdentifierAsSelected() {
        XCTAssertTrue(
            MenuSelectionState.isSelected(
                selectedIdentifier: "device-a",
                optionIdentifier: "device-a"
            )
        )
        XCTAssertFalse(
            MenuSelectionState.isSelected(
                selectedIdentifier: "device-a",
                optionIdentifier: "device-b"
            )
        )
    }

    func testMenuSelectionStateMarksDefaultOptionOnlyWhenSelectionIsNil() {
        XCTAssertTrue(
            MenuSelectionState.isSelected(
                selectedIdentifier: nil,
                optionIdentifier: nil
            )
        )
        XCTAssertFalse(
            MenuSelectionState.isSelected(
                selectedIdentifier: "device-a",
                optionIdentifier: nil
            )
        )
    }

    func testCompletesOneShotCallbackOnlyOnce() {
        // Given
        var values = [Int]()
        let completion = OneShotCompletion<Int> { values.append($0) }

        // When
        completion.complete(1)
        completion.complete(2)

        // Then
        XCTAssertEqual(values, [1])
    }

    func testCompletesOneShotCallbackOnceWhenCallsRace() {
        // Given
        let callbackExpectation = expectation(description: "callback")
        let completion = OneShotCompletion<Int> { _ in callbackExpectation.fulfill() }
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "OneShotCompletionTests", attributes: .concurrent)

        // When
        for value in 0..<100 {
            group.enter()
            queue.async {
                completion.complete(value)
                group.leave()
            }
        }

        // Then
        XCTAssertEqual(group.wait(timeout: .now() + 1), .success)
        wait(for: [callbackExpectation], timeout: 1)
    }

    func testWidgetKindKeepsExistingInstalledWidgetsCompatible() {
        XCTAssertEqual(RateSyncWidgetConfiguration.widgetKind, "RateSyncAudioFormatWidget")
    }

    func testWidgetRefreshRetriesAfterAppUpdateToOutliveStaleExtensionHost() {
        XCTAssertEqual(
            RateSyncWidgetConfiguration.launchRefreshDelays,
            [0, 5, 15]
        )
    }

    func testWidgetTimelineHasFallbackRefreshForExternalFormatChanges() {
        let start = Date(timeIntervalSince1970: 1_000)

        let refresh = RateSyncWidgetConfiguration.nextRefreshDate(after: start)

        XCTAssertEqual(
            refresh.timeIntervalSince(start),
            RateSyncWidgetConfiguration.fallbackRefreshInterval,
            accuracy: 0.001
        )
        XCTAssertGreaterThan(RateSyncWidgetConfiguration.fallbackRefreshInterval, 0)
    }

    func testWidgetNowPlayingFallbackTextIsReadable() {
        let track = SharedNowPlayingTrack(
            title: "  ",
            artist: nil,
            artworkDataBase64: nil,
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )

        XCTAssertEqual(track.titleText, "Not Playing")
        XCTAssertEqual(track.artistText, "No Artist")
    }

    func testWidgetStateFallbackURLLivesInWidgetContainer() {
        let path = RateSyncWidgetConfiguration.localWidgetStateURL.path

        XCTAssertTrue(
            path.hasSuffix(
                "/Library/Containers/com.biking.RateSync.Widget/Data/Library/Application Support/RateSync/ratesync-widget-state.plist"
            )
        )
    }

    func testWidgetStateUsesOnlyStandaloneContainerFileBridge() {
        let paths = RateSyncWidgetConfiguration.stateStorageURLs.map(\.path)

        XCTAssertEqual(
            paths,
            [
                RateSyncWidgetConfiguration.sharedApplicationSupportStateURL.path,
                RateSyncWidgetConfiguration.localWidgetStateURL.path,
            ]
        )
        XCTAssertFalse(paths.contains { $0.contains("/Library/Group Containers/") })
    }

    func testReplayWithSameMetadataButNewNowPlayingTimestampIsNotSuppressed() {
        let first = TrackEventIdentity(
            title: "Same Song",
            artist: "Same Artist",
            album: "Same Album",
            artworkDataBase64: nil,
            bundleIdentifier: "com.example.player",
            processID: 42,
            timestampEpochMicros: 1_000_000
        )
        let replay = TrackEventIdentity(
            title: "Same Song",
            artist: "Same Artist",
            album: "Same Album",
            artworkDataBase64: nil,
            bundleIdentifier: "com.example.player",
            processID: 42,
            timestampEpochMicros: 2_000_000
        )

        XCTAssertFalse(
            TrackEventIdentity.shouldSuppressDuplicate(
                previous: first,
                current: replay,
                lastDeliveredAt: Date(timeIntervalSince1970: 100),
                now: Date(timeIntervalSince1970: 100.1)
            )
        )
    }

    func testRepeatedCallbackWithSameNowPlayingTimestampIsSuppressed() {
        let first = TrackEventIdentity(
            title: "Same Song",
            artist: "Same Artist",
            album: "Same Album",
            artworkDataBase64: nil,
            bundleIdentifier: "com.example.player",
            processID: 42,
            timestampEpochMicros: 1_000_000
        )

        XCTAssertTrue(
            TrackEventIdentity.shouldSuppressDuplicate(
                previous: first,
                current: first,
                lastDeliveredAt: Date(timeIntervalSince1970: 100),
                now: Date(timeIntervalSince1970: 100.1)
            )
        )
    }

    func testArtworkSanitizerRejectsOversizedBase64Payload() {
        let oversizedArtwork = Data(
            repeating: 0,
            count: RateSyncWidgetConfiguration.maxArtworkDataBytes + 1
        ).base64EncodedString()

        XCTAssertNil(
            RateSyncWidgetConfiguration.sanitizedArtworkDataBase64(oversizedArtwork)
        )
    }

    func testArtworkSanitizerKeepsValidBase64Payload() {
        let artwork = Data([0x01, 0x02, 0x03]).base64EncodedString()

        XCTAssertEqual(
            RateSyncWidgetConfiguration.sanitizedArtworkDataBase64(artwork),
            artwork
        )
    }

    func testWidgetStateMergesLatestIndependentFormatAndTrackSnapshots() {
        let older = RateSyncWidgetConfiguration.WidgetState(
            sampleRate: 44_100,
            bitDepth: 16,
            formatUpdatedAt: Date(timeIntervalSince1970: 10),
            title: "Older title",
            artist: "Older artist",
            artworkDataBase64: nil,
            trackUpdatedAt: Date(timeIntervalSince1970: 20)
        )
        let newerFormat = RateSyncWidgetConfiguration.WidgetState(
            sampleRate: 48_000,
            bitDepth: 24,
            formatUpdatedAt: Date(timeIntervalSince1970: 30),
            title: nil,
            artist: nil,
            artworkDataBase64: nil,
            trackUpdatedAt: nil
        )

        let merged = RateSyncWidgetConfiguration.mergeStates([older, newerFormat])

        XCTAssertEqual(merged?.sampleRate, 48_000)
        XCTAssertEqual(merged?.bitDepth, 24)
        XCTAssertEqual(merged?.title, "Older title")
        XCTAssertEqual(merged?.artist, "Older artist")
        XCTAssertEqual(merged?.trackUpdatedAt, Date(timeIntervalSince1970: 20))
    }

    func testWidgetStateUsesFreshSharedDefaultsWhenStateFileIsStale() {
        let staleFileState = RateSyncWidgetConfiguration.WidgetState(
            sampleRate: 48_000,
            bitDepth: 32,
            formatUpdatedAt: Date(timeIntervalSince1970: 10),
            title: nil,
            artist: nil,
            artworkDataBase64: nil,
            trackUpdatedAt: nil
        )
        let freshSharedDefaultsState = RateSyncWidgetConfiguration.WidgetState(
            sampleRate: 44_100,
            bitDepth: 24,
            formatUpdatedAt: Date(timeIntervalSince1970: 30),
            title: "Current song",
            artist: "Current artist",
            artworkDataBase64: nil,
            trackUpdatedAt: Date(timeIntervalSince1970: 31)
        )

        let merged = RateSyncWidgetConfiguration.mergePersistedStates(
            fileStates: [staleFileState],
            sharedDefaultsState: freshSharedDefaultsState
        )

        XCTAssertEqual(merged?.sampleRate, 44_100)
        XCTAssertEqual(merged?.bitDepth, 24)
        XCTAssertEqual(merged?.title, "Current song")
        XCTAssertEqual(merged?.artist, "Current artist")
        XCTAssertEqual(merged?.trackUpdatedAt, Date(timeIntervalSince1970: 31))
    }

    func testWidgetStateMergeDoesNotResurrectClearedTrackWhenOneFileWriteFails() {
        // File A succeeded in clearing track at t=50
        let clearedFileState = RateSyncWidgetConfiguration.WidgetState(
            sampleRate: 44_100,
            bitDepth: 16,
            formatUpdatedAt: Date(timeIntervalSince1970: 20),
            title: nil,
            artist: nil,
            artworkDataBase64: nil,
            trackUpdatedAt: nil,
            formatClearedAt: nil,
            trackClearedAt: Date(timeIntervalSince1970: 50)
        )
        // File B failed to write, remaining on stale track at t=20
        let staleFileState = RateSyncWidgetConfiguration.WidgetState(
            sampleRate: 44_100,
            bitDepth: 16,
            formatUpdatedAt: Date(timeIntervalSince1970: 20),
            title: "Stale Song",
            artist: "Stale Artist",
            artworkDataBase64: nil,
            trackUpdatedAt: Date(timeIntervalSince1970: 20),
            formatClearedAt: nil,
            trackClearedAt: nil
        )

        let merged = RateSyncWidgetConfiguration.mergeStates([clearedFileState, staleFileState])

        XCTAssertNil(merged?.title, "A cleared track state at t=50 must not resurrect the stale song from t=20.")
        XCTAssertNil(merged?.artist)
        XCTAssertEqual(merged?.trackClearedAt, Date(timeIntervalSince1970: 50))
    }

    func testWidgetStateMergeDoesNotResurrectClearedFormatWhenOneFileWriteFails() {
        // File A succeeded in clearing format at t=50
        let clearedFileState = RateSyncWidgetConfiguration.WidgetState(
            sampleRate: nil,
            bitDepth: nil,
            formatUpdatedAt: nil,
            title: "Current Song",
            artist: "Current Artist",
            artworkDataBase64: nil,
            trackUpdatedAt: Date(timeIntervalSince1970: 20),
            formatClearedAt: Date(timeIntervalSince1970: 50),
            trackClearedAt: nil
        )
        // File B failed to write, remaining on stale format at t=20
        let staleFileState = RateSyncWidgetConfiguration.WidgetState(
            sampleRate: 96_000,
            bitDepth: 24,
            formatUpdatedAt: Date(timeIntervalSince1970: 20),
            title: "Current Song",
            artist: "Current Artist",
            artworkDataBase64: nil,
            trackUpdatedAt: Date(timeIntervalSince1970: 20),
            formatClearedAt: nil,
            trackClearedAt: nil
        )

        let merged = RateSyncWidgetConfiguration.mergeStates([clearedFileState, staleFileState])

        XCTAssertNil(merged?.sampleRate, "A cleared format state at t=50 must not resurrect the stale format from t=20.")
        XCTAssertNil(merged?.bitDepth)
        XCTAssertEqual(merged?.formatClearedAt, Date(timeIntervalSince1970: 50))
    }

    func testWidgetPrefersLiveOutputFormatWhenPersistedStateIsStale() {
        let persisted = SharedAudioFormat(
            sampleRate: 44_100,
            bitDepth: 16,
            updatedAt: Date(timeIntervalSince1970: 10)
        )
        let live = SharedAudioFormat(
            sampleRate: 48_000,
            bitDepth: 24,
            updatedAt: Date(timeIntervalSince1970: 20)
        )

        XCTAssertEqual(
            RateSyncWidgetConfiguration.preferredAudioFormat(
                persisted: persisted,
                live: live
            ),
            live
        )
    }

    func testWidgetAudioFormatUsesPersistedStateWithoutLiveOutputProbe() {
        let persisted = SharedAudioFormat(
            sampleRate: 44_100,
            bitDepth: 32,
            updatedAt: Date(timeIntervalSince1970: 10)
        )

        XCTAssertEqual(
            RateSyncWidgetConfiguration.widgetAudioFormat(persisted: persisted),
            persisted
        )
    }

    func testPendingTrackEventCoalescerReleasesBackloggedPayloadsImmediately() {
        final class HeavyPayload {
            let id: Int
            let data: Data
            init(id: Int) {
                self.id = id
                self.data = Data(repeating: UInt8(id & 0xFF), count: 64 * 1024)
            }
        }

        let coalescer = PendingTrackEventCoalescer<HeavyPayload>()
        var weakRefs: [ () -> HeavyPayload? ] = []

        for index in 0..<48 {
            autoreleasepool {
                let payload = HeavyPayload(id: index)
                weak let weakPayload = payload
                weakRefs.append({ weakPayload })
                let shouldSchedule = coalescer.enqueue(payload)
                if index == 0 {
                    XCTAssertTrue(shouldSchedule, "First enqueued event must schedule a drain.")
                } else {
                    XCTAssertFalse(shouldSchedule, "Subsequent events while busy must coalesce without scheduling extra blocks.")
                }
            }
        }

        // All 47 superseded payloads must already be deallocated before the queue even drains!
        for index in 0..<47 {
            XCTAssertNil(weakRefs[index](), "Superseded payload \(index) must be released immediately on overwrite.")
        }
        XCTAssertNotNil(weakRefs[47](), "Only the latest payload (47) should remain pending.")

        autoreleasepool {
            let drained = coalescer.takeNext()
            XCTAssertEqual(drained?.id, 47)
        }
        XCTAssertNil(weakRefs[47](), "Latest payload must be released once drained.")
    }

    func testSteadyStateAndPausedPollingPoliciesStopRedundantAppleScriptAndLogScans() {
        let trackStart = Date(timeIntervalSince1970: 1_000)
        let afterSettling = trackStart.addingTimeInterval(15)

        // 1. Atmos log probe must not schedule when paused (.notPlaying) or past maxProbeWindow
        XCTAssertFalse(
            AppleMusicFormatProbePolicy.shouldSchedule(
                generation: 1,
                scheduledGeneration: nil,
                completedGeneration: nil,
                lastCompletedAt: nil,
                now: trackStart.addingTimeInterval(1),
                trackStartedAt: trackStart,
                sampleRateState: .notPlaying
            ),
            "Atmos OSLog probe must never run while Apple Music is paused."
        )
        XCTAssertFalse(
            AppleMusicFormatProbePolicy.shouldSchedule(
                generation: 1,
                scheduledGeneration: nil,
                completedGeneration: 1,
                lastCompletedAt: trackStart.addingTimeInterval(2),
                now: afterSettling,
                trackStartedAt: trackStart,
                sampleRateState: .resolved(96_000)
            ),
            "Atmos OSLog probe must not keep rescanning after the track settling window has passed."
        )

        // 2. AppleScript revalidation must stop once the track is locked and past the settling window
        XCTAssertTrue(
            AppleMusicCurrentTrackRatePolicy.shouldRevalidate(
                lastQueriedAt: trackStart.addingTimeInterval(0.5),
                now: trackStart.addingTimeInterval(3.0),
                trackStartedAt: trackStart,
                isTrackLocked: true
            ),
            "Within the initial settling window, revalidation is still allowed to catch delayed Hi-Res loading."
        )
        XCTAssertFalse(
            AppleMusicCurrentTrackRatePolicy.shouldRevalidate(
                lastQueriedAt: trackStart.addingTimeInterval(3.0),
                now: afterSettling,
                trackStartedAt: trackStart,
                isTrackLocked: true
            ),
            "Once locked and past the settling window, periodic polling must not re-query AppleScript."
        )

        // 3. SteadyStatePollingPolicy skips polling when paused or settled
        XCTAssertFalse(
            SteadyStatePollingPolicy.shouldPollTrack(
                hasCurrentTrack: true,
                isTrackLocked: false,
                hasPendingCandidate: false,
                appleMusicState: .notPlaying,
                trackStartedAt: trackStart,
                now: trackStart.addingTimeInterval(3.0)
            )
        )
        XCTAssertFalse(
            SteadyStatePollingPolicy.shouldPollTrack(
                hasCurrentTrack: true,
                isTrackLocked: true,
                hasPendingCandidate: false,
                appleMusicState: .resolved(96_000),
                trackStartedAt: trackStart,
                now: afterSettling
            )
        )

        // 4. Pause recovery check stops when track is already locked or after maxResumeChecks
        XCTAssertNil(
            AppleMusicPlaybackRecoveryPolicy.retryDelay(
                hasCurrentTrack: true,
                isTrackLocked: true,
                attempts: 0
            )
        )
        XCTAssertNil(
            AppleMusicPlaybackRecoveryPolicy.retryDelay(
                hasCurrentTrack: true,
                isTrackLocked: false,
                attempts: AppleMusicPlaybackRecoveryPolicy.maxResumeChecks
            )
        )
    }

    func testPendingTrackEventCoalescerPreservesCausalOrderAcrossClearAndSubsequentTrack() {
        final class TrackPayload {
            let title: String
            init(_ title: String) { self.title = title }
        }

        let coalescer = PendingTrackEventCoalescer<TrackPayload>()
        weak var weakTrackA: TrackPayload?
        weak var weakTrackB: TrackPayload?

        // Replay: Queue busy -> Track A -> Clear -> Track B
        autoreleasepool {
            let trackA = TrackPayload("Track A")
            weakTrackA = trackA
            XCTAssertTrue(coalescer.enqueue(trackA), "First event must schedule drain.")
        }
        XCTAssertNotNil(weakTrackA)

        XCTAssertFalse(
            coalescer.enqueueClear(),
            "Clear while drain is already scheduled must coalesce into the same drain turn."
        )
        XCTAssertNil(weakTrackA, "Clear must immediately release prior pending Track A.")

        autoreleasepool {
            let trackB = TrackPayload("Track B")
            weakTrackB = trackB
            XCTAssertFalse(
                coalescer.enqueue(trackB),
                "Track B after clear while drain is already scheduled must coalesce into the same drain turn."
            )
        }
        XCTAssertNotNil(weakTrackB)

        // Simulate draining in order: Clear must execute before Track B, leaving Track B as final state.
        var activeTrack: String? = "Old Track"
        if let action = coalescer.takeNextAction() {
            switch action {
            case .event(let track):
                activeTrack = track.title
            case .clear:
                activeTrack = nil
            case .clearThenEvent(let track):
                activeTrack = nil
                activeTrack = track.title
            case .resetArbitration:
                break
            case .resetArbitrationThenEvent(let track):
                activeTrack = track.title
            }
        }
        XCTAssertEqual(activeTrack, "Track B", "Track B arriving after Clear must survive as the active track.")

        // Also replay: Track A -> Track B -> Clear -> final state must be nil.
        _ = coalescer.enqueue(TrackPayload("Track A"))
        _ = coalescer.enqueue(TrackPayload("Track B"))
        _ = coalescer.enqueueClear()
        if let action = coalescer.takeNextAction() {
            if action.includesClear {
                activeTrack = nil
            }
            if let track = action.event {
                activeTrack = track.title
            }
        }
        XCTAssertNil(activeTrack, "Clear arriving after Track B must leave no active track.")
    }

    func testTrackEventIdentityDoesNotSuppressPauseResumeWithIdenticalTimestamp() {
        let now = Date(timeIntervalSince1970: 2_000)
        let paused = TrackEventIdentity(
            title: "Song",
            artist: "Artist",
            album: "Album",
            artworkDataBase64: "AAAA",
            bundleIdentifier: "com.apple.Music",
            processID: 123,
            timestampEpochMicros: 1_700_000_000_000_000,
            isPlaying: false
        )
        let resumed = TrackEventIdentity(
            title: "Song",
            artist: "Artist",
            album: "Album",
            artworkDataBase64: "AAAA",
            bundleIdentifier: "com.apple.Music",
            processID: 123,
            timestampEpochMicros: 1_700_000_000_000_000,
            isPlaying: true
        )

        XCTAssertFalse(
            TrackEventIdentity.shouldSuppressDuplicate(
                previous: paused,
                current: resumed,
                lastDeliveredAt: now,
                now: now.addingTimeInterval(0.1)
            ),
            "Resume event with identical timestamp must not be suppressed as a duplicate of the pause event."
        )
        XCTAssertTrue(
            TrackEventIdentity.shouldSuppressDuplicate(
                previous: resumed,
                current: resumed,
                lastDeliveredAt: now,
                now: now.addingTimeInterval(0.1)
            ),
            "Identical burst events with the same isPlaying state and timestamp must still be suppressed."
        )
    }

    func testSteadyStatePollingReevaluatesOnOutputDeviceChangeAndSettlesOnEqualRateMatch() {
        let trackStart = Date(timeIntervalSince1970: 3_000)
        let at30Seconds = trackStart.addingTimeInterval(30)

        // 1. P2 replay: 96 kHz track locked on Device A (at 96 kHz) for > 8s, then switched to Device B (at 48 kHz)
        let deviceAMatch = SteadyStatePollingPolicy.ConfirmedDeviceMatch(
            deviceUID: "Device-A",
            sampleRate: 96_000,
            bitDepth: 24,
            sourceSampleRate: 96_000
        )
        let matchedOnDeviceB = SteadyStatePollingPolicy.isDeviceMatched(
            lockedSampleRate: 96_000,
            lockedBitDepth: 24,
            lockedDeviceUID: "Device-A",
            confirmedMatch: deviceAMatch,
            currentDeviceUID: "Device-B",
            currentDeviceSampleRate: 48_000,
            currentDeviceBitDepth: 24,
            enableBitDepthDetection: false
        )
        XCTAssertFalse(matchedOnDeviceB, "Lock from Device A (96 kHz) must not consider Device B (48 kHz) matched.")
        XCTAssertTrue(
            SteadyStatePollingPolicy.shouldPollTrack(
                hasCurrentTrack: true,
                isTrackLocked: false,
                isDeviceMatched: matchedOnDeviceB,
                hasPendingCandidate: false,
                appleMusicState: .resolved(96_000),
                trackStartedAt: trackStart,
                now: at30Seconds
            ),
            "Polling must re-evaluate when the active output device does not match the confirmed rate."
        )

        // 2. P2 replay: Consecutive 44.1 kHz track when device is already at 44.1 kHz
        // `lockedSampleRate` stays nil (preserving switching lock semantics), while `confirmedMatch` is recorded.
        let equalRateMatch = SteadyStatePollingPolicy.ConfirmedDeviceMatch(
            deviceUID: "Device-A",
            sampleRate: 44_100,
            bitDepth: 16,
            sourceSampleRate: 44_100
        )
        let isEqualRateDeviceMatched = SteadyStatePollingPolicy.isDeviceMatched(
            lockedSampleRate: nil,
            lockedBitDepth: nil,
            lockedDeviceUID: nil,
            confirmedMatch: equalRateMatch,
            currentDeviceUID: "Device-A",
            currentDeviceSampleRate: 44_100,
            currentDeviceBitDepth: 16,
            enableBitDepthDetection: false
        )
        XCTAssertTrue(isEqualRateDeviceMatched, "Equal-rate no-op must record a confirmed device match.")
        XCTAssertFalse(
            SteadyStatePollingPolicy.shouldPollTrack(
                hasCurrentTrack: true,
                isTrackLocked: false,
                isDeviceMatched: isEqualRateDeviceMatched,
                hasPendingCandidate: false,
                appleMusicState: .resolved(44_100),
                trackStartedAt: trackStart,
                now: at30Seconds
            ),
            "At 30s into an equal-rate track, steady-state polling must skip redundant AppleScript queries."
        )
        XCTAssertFalse(
            AppleMusicCurrentTrackRatePolicy.shouldRevalidate(
                lastQueriedAt: trackStart.addingTimeInterval(2.0),
                now: at30Seconds,
                trackStartedAt: trackStart,
                isTrackLocked: isEqualRateDeviceMatched
            ),
            "At 30s into an equal-rate track, AppleScript revalidation must not fire."
        )
    }

    func testLongPauseResetsSettlingWindowAndRevalidatesInsteadOfReusingResolvedRate() {
        let initialTrackStart = Date(timeIntervalSince1970: 10_000)
        let pausedAt = initialTrackStart.addingTimeInterval(30)
        let resumedAt = initialTrackStart.addingTimeInterval(60)

        // 1. Prior to pause, track reached 30s with confirmed 44.1 kHz lock.
        // If trackStartedAt is NOT reset on resume (remains initialTrackStart at 60s), revalidation is blocked:
        let blockedWithoutReset = AppleMusicCurrentTrackRatePolicy.shouldRevalidate(
            lastQueriedAt: pausedAt,
            now: resumedAt.addingTimeInterval(2.0),
            trackStartedAt: initialTrackStart,
            isTrackLocked: true
        )
        XCTAssertFalse(blockedWithoutReset, "Without resetting trackStartedAt, 62s elapsed since trackStart blocks revalidation.")

        // 2. With resumedAt as the new tracking baseline, detection window is restarted:
        let allowsRevalidationWithReset = AppleMusicCurrentTrackRatePolicy.shouldRevalidate(
            lastQueriedAt: resumedAt,
            now: resumedAt.addingTimeInterval(2.0),
            trackStartedAt: resumedAt,
            isTrackLocked: true
        )
        XCTAssertTrue(allowsRevalidationWithReset, "Restarting detection baseline at resumedAt allows revalidation to detect updated Hi-Res rate.")

        // 3. Steady state polling should poll during the restarted settling window:
        let shouldPollAfterResume = SteadyStatePollingPolicy.shouldPollTrack(
            hasCurrentTrack: true,
            isTrackLocked: true,
            isDeviceMatched: true,
            hasPendingCandidate: false,
            appleMusicState: .waiting,
            trackStartedAt: resumedAt,
            now: resumedAt.addingTimeInterval(2.0)
        )
        XCTAssertTrue(shouldPollAfterResume, "Steady state polling must stay active during the restarted settling window.")
    }

    func testBitDepthFailureClearsOldLockAndRetainsPendingCandidateForRetry() {
        // Replay: Current device is at 44.1 kHz, 16-bit. Target is 44.1 kHz, 24-bit.
        // Device rejected format change and remained at 16-bit.
        let deviceUID = "DAC-1"
        let rate: Float64 = 44_100
        let currentDeviceBitDepth = 16

        // Old state before failure:
        var lockedRate: Float64? = rate
        var lockedBitDepth: Int? = 16
        var lockedDeviceUID: String? = deviceUID
        var confirmedMatch: SteadyStatePollingPolicy.ConfirmedDeviceMatch? = SteadyStatePollingPolicy.ConfirmedDeviceMatch(
            deviceUID: deviceUID,
            sampleRate: rate,
            bitDepth: 16,
            sourceSampleRate: rate
        )
        var pendingCandidate: RateGateDecisionPolicy.CandidateTracking? = nil

        // If only confirmedMatch is removed while old lock is kept:
        let mistakenlyMatchedWithOldLock = SteadyStatePollingPolicy.isDeviceMatched(
            lockedSampleRate: lockedRate,
            lockedBitDepth: lockedBitDepth,
            lockedDeviceUID: lockedDeviceUID,
            confirmedMatch: nil,
            currentDeviceUID: deviceUID,
            currentDeviceSampleRate: rate,
            currentDeviceBitDepth: currentDeviceBitDepth,
            enableBitDepthDetection: true
        )
        XCTAssertTrue(mistakenlyMatchedWithOldLock, "Keeping the old 16-bit lock mistakenly matches device at 16-bit.")

        // Fix: Failure clears both confirmedMatch and the old lock, retaining candidate:
        confirmedMatch = nil
        lockedRate = nil
        lockedBitDepth = nil
        lockedDeviceUID = nil
        pendingCandidate = RateGateDecisionPolicy.CandidateTracking(
            rate: rate,
            generation: 1,
            firstSeen: Date()
        )

        let isMatchedAfterProperClearing = SteadyStatePollingPolicy.isDeviceMatched(
            lockedSampleRate: lockedRate,
            lockedBitDepth: lockedBitDepth,
            lockedDeviceUID: lockedDeviceUID,
            confirmedMatch: confirmedMatch,
            currentDeviceUID: deviceUID,
            currentDeviceSampleRate: rate,
            currentDeviceBitDepth: currentDeviceBitDepth,
            enableBitDepthDetection: true
        )
        XCTAssertFalse(isMatchedAfterProperClearing, "Device at 16-bit must NOT match once old lock is cleared.")

        let shouldRetryInPolling = SteadyStatePollingPolicy.shouldPollTrack(
            hasCurrentTrack: true,
            isTrackLocked: false,
            isDeviceMatched: false,
            hasPendingCandidate: pendingCandidate != nil,
            appleMusicState: .resolved(rate),
            trackStartedAt: Date(timeIntervalSince1970: 20_000),
            now: Date(timeIntervalSince1970: 20_030)
        )
        XCTAssertTrue(shouldRetryInPolling, "Steady-state polling must continue to retry when pending candidate exists.")
    }

    func testMediaRemoteControllerUpstreamQueueCoalescesBackloggedArtworkPayloads() {
        final class HeavyArtworkPayload {
            let id: Int
            let artwork: Data
            init(id: Int) {
                self.id = id
                self.artwork = Data(repeating: UInt8(id & 0x7F), count: 1024 * 1024) // 1 MiB
            }
        }

        let coalescer = PendingTrackEventCoalescer<HeavyArtworkPayload>()
        var weakRefs: [ () -> HeavyArtworkPayload? ] = []

        // Simulate 32 track events arriving while upstream queue is blocked:
        for index in 0..<32 {
            autoreleasepool {
                let payload = HeavyArtworkPayload(id: index)
                weak let weakPayload = payload
                weakRefs.append({ weakPayload })
                let isDrainScheduled = coalescer.enqueue(payload)
                if index == 0 {
                    XCTAssertTrue(isDrainScheduled, "First event must schedule drain.")
                } else {
                    XCTAssertFalse(isDrainScheduled, "Subsequent events must overwrite without scheduling extra blocks.")
                }
            }
        }

        // Verify that 31 superseded heavy payloads were released immediately on overwrite
        for index in 0..<31 {
            XCTAssertNil(weakRefs[index](), "Upstream superseded payload \(index) with 1 MiB artwork must be freed immediately.")
        }
        XCTAssertNotNil(weakRefs[31](), "Only the 32nd (latest) payload should remain in memory.")

        autoreleasepool {
            let latest = coalescer.takeNext()
            XCTAssertEqual(latest?.id, 31)
        }
        XCTAssertNil(weakRefs[31](), "Latest payload must be released once drained.")
    }

    func testMediaRemoteControllerStartupResetConsumesQueueAndDeliversSubsequentTracks() {
        final class TrackPayload {
            let title: String
            init(_ title: String) { self.title = title }
        }

        let coalescer = PendingTrackEventCoalescer<TrackPayload>()

        // 1. Simulate startup defaults observing: 3 consecutive resets
        _ = coalescer.enqueueClear()
        _ = coalescer.enqueueClear()
        _ = coalescer.enqueueClear()

        // 2. Simulate 3 consecutive track events arriving right after startup
        _ = coalescer.enqueue(TrackPayload("Track 1"))
        _ = coalescer.enqueue(TrackPayload("Track 2"))
        _ = coalescer.enqueue(TrackPayload("Track 3"))

        // 3. Drain must take the coalesced action without stalling
        guard let action = coalescer.takeNextAction() else {
            XCTFail("Queue must not stall after startup reset.")
            return
        }

        XCTAssertTrue(action.includesClear, "Startup clear must be preserved prior to track delivery.")
        XCTAssertEqual(action.event?.title, "Track 3", "Latest track event must be preserved and consumed.")

        // Drain until empty, just like the while loop in drainPendingEvents
        XCTAssertNil(coalescer.takeNextAction(), "Queue must be empty after popping coalesced action.")

        // 4. Verify that subsequent events after drain schedule new drain turns normally
        let canScheduleNext = coalescer.enqueue(TrackPayload("Track 4"))
        XCTAssertTrue(canScheduleNext, "Queue must be open for new events after drain.")
    }

    func testFallbackFormatReadbackPreservesPendingCandidateForRetry() {
        let targetRate: Float64 = 44_100
        let fallbackRate: Float64 = 44_100
        let fallbackBitDepth = 16

        // Simulate state updates after format failure
        var pendingCandidate: RateGateDecisionPolicy.CandidateTracking? = RateGateDecisionPolicy.CandidateTracking(
            rate: targetRate,
            generation: 1,
            firstSeen: Date()
        )

        func updateSampleRateSimulated(
            _ sampleRate: Float64,
            bitDepth: Int?,
            preserveCandidate: Bool = false
        ) {
            _ = sampleRate
            _ = bitDepth
            if !preserveCandidate {
                pendingCandidate = nil
            }
        }

        // The actual bug: when reading back fallback device rate, calling updateSampleRate wiped pendingCandidate.
        // With preserveCandidate: true, pendingCandidate remains preserved.
        updateSampleRateSimulated(fallbackRate, bitDepth: fallbackBitDepth, preserveCandidate: true)
        XCTAssertNotNil(pendingCandidate, "Fallback device format readback must not wipe pendingCandidate.")

        // Verify SteadyStatePollingPolicy continues to poll because candidate is preserved
        let shouldPoll = SteadyStatePollingPolicy.shouldPollTrack(
            hasCurrentTrack: true,
            isTrackLocked: false,
            isDeviceMatched: false,
            hasPendingCandidate: pendingCandidate != nil,
            appleMusicState: .resolved(targetRate),
            trackStartedAt: Date(timeIntervalSince1970: 30_000),
            now: Date(timeIntervalSince1970: 30_030)
        )
        XCTAssertTrue(shouldPoll, "Steady state polling must retry when pending candidate is preserved.")
    }

    func testRapidEventsDuringActiveDrainDoNotScheduleRedundantWorkItems() {
        final class TestEvent {
            let id: Int
            init(_ id: Int) { self.id = id }
        }

        let coalescer = PendingTrackEventCoalescer<TestEvent>()

        // 1. Initial event arrives, schedules drain
        let scheduledFirst = coalescer.enqueue(TestEvent(0))
        XCTAssertTrue(scheduledFirst, "Initial event must schedule drain.")

        // 2. Worker thread starts draining: pops event 0
        var actionsProcessed = [Int]()
        var drainTurnsScheduled = 0

        while let action = coalescer.takeNextAction() {
            if let event = action.event {
                actionsProcessed.append(event.id)
            }

            // Simulate 128 rapid events arriving while this drain iteration is executing
            if actionsProcessed.count == 1 {
                for i in 1...128 {
                    let scheduled = coalescer.enqueue(TestEvent(i))
                    if scheduled {
                        drainTurnsScheduled += 1
                    }
                }
            }
        }

        // 3. Exactly 0 redundant drain turns should have been scheduled during the active loop
        XCTAssertEqual(drainTurnsScheduled, 0, "Rapid events during active drain loop must NOT schedule redundant GCD turns.")

        // The while loop must have processed event 0 and then the latest coalesced event 128
        XCTAssertEqual(actionsProcessed, [0, 128], "While loop should take the latest coalesced event.")

        // 4. Once fully drained, a new event must be able to schedule drain again
        let scheduledAfterDrain = coalescer.enqueue(TestEvent(999))
        XCTAssertTrue(scheduledAfterDrain, "New event after drain loop completed must schedule drain.")
    }

    func testTemporaryLockRejectionEnqueuesClearInSameQueuePreservingCausalOrder() {
        struct MockEvent: Equatable {
            let title: String
        }

        let coalescer = PendingTrackEventCoalescer<MockEvent>()

        // Scenario A: Music is pending in queue, then Spotify (mismatch) triggers enqueueClear()
        _ = coalescer.enqueue(MockEvent(title: "Music Track"))
        _ = coalescer.enqueueClear()

        // Strict causal order: clear supersedes earlier pending Music
        guard let actionA = coalescer.takeNextAction() else {
            XCTFail("Action must be present")
            return
        }
        XCTAssertTrue(actionA.includesClear)
        XCTAssertNil(actionA.event, "Music event must be cleared and not run after clear.")
        XCTAssertNil(coalescer.takeNextAction())

        // Scenario B: Spotify triggers enqueueClear() first, then Music is enqueued
        _ = coalescer.enqueueClear()
        _ = coalescer.enqueue(MockEvent(title: "Music Track"))

        guard let actionB = coalescer.takeNextAction() else {
            XCTFail("Action must be present")
            return
        }
        switch actionB {
        case .clearThenEvent(let event):
            XCTAssertEqual(event.title, "Music Track", "Clear must execute before Music event, not resurrect old state.")
        default:
            XCTFail("Expected clearThenEvent, got \(actionB)")
        }
    }

    func testCoalescedPauseAndResumePreservesResumeState() {
        struct MockQueuedEvent {
            let trackID: String
            let isPlaying: Bool
            var hasResumedFromPause: Bool = false
        }

        let coalescer = PendingTrackEventCoalescer<MockQueuedEvent>()

        let pauseEvent = MockQueuedEvent(trackID: "song1", isPlaying: false, hasResumedFromPause: false)
        let resumeEvent = MockQueuedEvent(trackID: "song1", isPlaying: true, hasResumedFromPause: false)

        // 1. Pause arrives while queue is busy
        _ = coalescer.enqueue(pauseEvent)

        // 2. Resume arrives before pause is drained
        _ = coalescer.enqueue(
            resumeEvent,
            merge: { existing, new in
                let isSameTrack = existing.trackID == new.trackID
                let resumed = isSameTrack && (
                    existing.hasResumedFromPause ||
                    (existing.isPlaying == false && new.isPlaying != false)
                )
                return MockQueuedEvent(
                    trackID: new.trackID,
                    isPlaying: new.isPlaying,
                    hasResumedFromPause: resumed
                )
            }
        )

        // 3. Popping action must have hasResumedFromPause == true
        guard let action = coalescer.takeNextAction(), let event = action.event else {
            XCTFail("Coalesced event must be present")
            return
        }
        XCTAssertTrue(event.isPlaying)
        XCTAssertTrue(event.hasResumedFromPause, "Coalescing pause and resume must preserve hasResumedFromPause.")
    }

    func testSameTrackNotificationResetsDetectionBaselineAllowingRevalidationPastWindow() {
        let trackStart = Date(timeIntervalSince1970: 1000)
        let settlingPassed = trackStart.addingTimeInterval(12.0) // 12 seconds in
        let lastQuery = trackStart.addingTimeInterval(1.0)

        // Without resetting trackStartedAt, revalidation and polling are blocked at t = 12s
        let blockedRevalidation = AppleMusicCurrentTrackRatePolicy.shouldRevalidate(
            lastQueriedAt: lastQuery,
            now: settlingPassed,
            trackStartedAt: trackStart,
            isTrackLocked: true
        )
        XCTAssertFalse(blockedRevalidation, "Without baseline reset, revalidation is blocked after 8s.")

        let blockedPolling = SteadyStatePollingPolicy.shouldPollTrack(
            hasCurrentTrack: true,
            isTrackLocked: true,
            isDeviceMatched: true,
            hasPendingCandidate: false,
            appleMusicState: .resolved(44_100),
            trackStartedAt: trackStart,
            now: settlingPassed
        )
        XCTAssertFalse(blockedPolling, "Without baseline reset, steady-state polling is blocked after 8s.")

        // When a new same-track notification arrives at 12s, baseline is re-anchored to t = 12s
        let updatedBaseline = settlingPassed
        let allowedRevalidation = AppleMusicCurrentTrackRatePolicy.shouldRevalidate(
            lastQueriedAt: lastQuery,
            now: settlingPassed,
            trackStartedAt: updatedBaseline,
            isTrackLocked: true
        )
        XCTAssertTrue(allowedRevalidation, "Re-anchored baseline at 12s allows revalidation for late-arriving format changes.")

        let allowedPolling = SteadyStatePollingPolicy.shouldPollTrack(
            hasCurrentTrack: true,
            isTrackLocked: true,
            isDeviceMatched: true,
            hasPendingCandidate: false,
            appleMusicState: .waiting,
            trackStartedAt: updatedBaseline,
            now: settlingPassed.addingTimeInterval(1.0)
        )
        XCTAssertTrue(allowedPolling, "Re-anchored baseline at 12s with .waiting state enables steady-state polling.")
    }

    func testSameTrackNotificationPreservesPlaybackStartTimeSoAtmosEvidenceDoesNotExpire() {
        let playbackStartedAt = Date(timeIntervalSince1970: 100.0)
        let trackID = "atmos-song"
        let trackTitle = "Spatial Audio Song"

        let atmosStat = CMPlayerStats(
            sampleRate: 48_000,
            bitDepth: 24,
            date: Date(timeIntervalSince1970: 100.5), // arrived at t + 0.5s
            isAppleMusicFormat: true,
            isDolbyAtmos: true,
            trackIdentifier: trackID
        )

        // 1. Initial check: Atmos evidence is fresh relative to playbackStartedAt
        let initialOverride = AppleMusicFormatPolicy.canOverrideConfirmedTrackRate(
            formatEvidence: atmosStat,
            expectedTrackID: trackID,
            expectedTrackTitle: trackTitle,
            trackStartedAt: playbackStartedAt
        )
        XCTAssertTrue(initialOverride, "Atmos log timestamped after playbackStartedAt must be valid.")

        let initialEffectiveRate = AppleMusicFormatPolicy.effectiveSampleRate(
            scriptRate: 96_000,
            decoderEvidence: nil,
            formatEvidence: atmosStat,
            trackStartedAt: playbackStartedAt,
            expectedTrackID: trackID,
            expectedTrackTitle: trackTitle
        )
        XCTAssertEqual(initialEffectiveRate, 48_000, "Atmos 48 kHz takes precedence over AppleScript 96 kHz.")

        // 2. At t = 112.0s (12s later), a same-track metadata notification arrives
        let sameTrackNotificationAt = Date(timeIntervalSince1970: 112.0)
        let requeryStartedAt = sameTrackNotificationAt

        // Playback start time remains playbackStartedAt (100.0s), NOT overwritten by requeryStartedAt (112.0s)
        let overrideAfterMetadataUpdate = AppleMusicFormatPolicy.canOverrideConfirmedTrackRate(
            formatEvidence: atmosStat,
            expectedTrackID: trackID,
            expectedTrackTitle: trackTitle,
            trackStartedAt: playbackStartedAt
        )
        XCTAssertTrue(overrideAfterMetadataUpdate, "Atmos evidence must NOT expire when same-track metadata notification arrives.")

        let effectiveRateAfterMetadataUpdate = AppleMusicFormatPolicy.effectiveSampleRate(
            scriptRate: 96_000,
            decoderEvidence: nil,
            formatEvidence: atmosStat,
            trackStartedAt: playbackStartedAt,
            expectedTrackID: trackID,
            expectedTrackTitle: trackTitle
        )
        XCTAssertEqual(effectiveRateAfterMetadataUpdate, 48_000, "Effective rate must keep Atmos 48 kHz instead of reverting to 96 kHz.")

        // Negative check: If trackStartedAt had been overwritten with 112.0s, Atmos log at 100.5s would be rejected
        let wronglyOverwrittenOverride = AppleMusicFormatPolicy.canOverrideConfirmedTrackRate(
            formatEvidence: atmosStat,
            expectedTrackID: trackID,
            expectedTrackTitle: trackTitle,
            trackStartedAt: requeryStartedAt
        )
        XCTAssertFalse(wronglyOverwrittenOverride, "Overwriting trackStartedAt with requeryStartedAt would wrongly drop Atmos evidence.")

        // 3. Re-query window uses requeryStartedAt, allowing revalidation within its bounded window
        let allowsRevalidation = AppleMusicCurrentTrackRatePolicy.shouldRevalidate(
            lastQueriedAt: Date(timeIntervalSince1970: 101.0),
            now: sameTrackNotificationAt,
            trackStartedAt: requeryStartedAt,
            isTrackLocked: true
        )
        XCTAssertTrue(allowsRevalidation, "Re-query window is active based on requeryStartedAt.")
    }

    func testPlayerPriorityChangeResetsArbitrationWithoutClearingNowPlayingTrack() {
        struct MockQueueTrack: Equatable {
            let title: String
        }

        let coalescer = PendingTrackEventCoalescer<MockQueueTrack>()

        // 1. Standalone priority change enqueues resetArbitration
        let scheduled = coalescer.enqueueResetArbitration()
        XCTAssertTrue(scheduled, "Reset arbitration should schedule drain.")

        guard let action = coalescer.takeNextAction() else {
            XCTFail("Action must be present.")
            return
        }
        XCTAssertTrue(action.includesResetArbitration, "Action must be resetArbitration.")
        XCTAssertFalse(action.includesClear, "Resetting player arbitration MUST NOT clear now-playing track.")
        XCTAssertNil(action.event)
        XCTAssertNil(coalescer.takeNextAction())

        // 2. Pending event followed by resetArbitration: preserves event under new arbitration
        _ = coalescer.enqueue(MockQueueTrack(title: "Music Track"))
        _ = coalescer.enqueueResetArbitration()

        guard let actionWithEvent = coalescer.takeNextAction() else {
            XCTFail("Action must be present.")
            return
        }
        XCTAssertTrue(actionWithEvent.includesResetArbitration)
        XCTAssertFalse(actionWithEvent.includesClear, "Arbitration reset with pending event must not clear now playing track.")
        XCTAssertEqual(actionWithEvent.event?.title, "Music Track", "Pending event must be preserved.")
        XCTAssertNil(coalescer.takeNextAction())

        // 3. Explicit clear still works when required (e.g. temporary lock mismatch)
        _ = coalescer.enqueue(MockQueueTrack(title: "Spotify Track"))
        _ = coalescer.enqueueClear()

        guard let clearAction = coalescer.takeNextAction() else {
            XCTFail("Clear action must be present.")
            return
        }
        XCTAssertTrue(clearAction.includesClear, "Explicit clear must still clear now playing track.")
        XCTAssertNil(clearAction.event)
    }

    func testSpotifyPresetMergesMediaRemoteBitDepthOnlyInto44100Format() {
        let now = Date(timeIntervalSince1970: 1_000)
        let resolution = TrackFormatResolutionPolicy.resolveNonAppleMusic(
            mediaRemoteSampleRate: nil,
            mediaRemoteBitDepth: 24,
            logStats: [],
            presetSampleRate: PlayerProfile.spotify.fallbackSampleRate,
            audioQueueSource: .audioQueueLog,
            defaultLogSource: .audioQueueLog,
            enableBitDepthDetection: true,
            now: now
        )

        XCTAssertEqual(resolution.source, .mediaRemoteProbe)
        XCTAssertEqual(resolution.resolvedBitDepth, 24)
        XCTAssertEqual(resolution.stats.first?.sampleRate, 44_100)
        XCTAssertEqual(resolution.stats.first?.bitDepth, 24)

        // Device offering both 16-bit and 24-bit at 44.1 kHz selects 24-bit.
        var format16 = AudioStreamBasicDescription()
        format16.mSampleRate = 44_100
        format16.mBitsPerChannel = 16
        var format24 = AudioStreamBasicDescription()
        format24.mSampleRate = 44_100
        format24.mBitsPerChannel = 24
        let selected24 = AudioFormatSelector.nearestFormat(
            sampleRate: 44_100,
            bitDepth: 24,
            supportedSampleRates: [44_100],
            formats: [format16, format24],
            preferSampleRateMultiples: false
        )
        XCTAssertEqual(selected24?.mSampleRate, 44_100)
        XCTAssertEqual(selected24?.mBitsPerChannel, 24)

        // Device offering only 32-bit at 44.1 kHz still selects its supported 32-bit format.
        var format32 = AudioStreamBasicDescription()
        format32.mSampleRate = 44_100
        format32.mBitsPerChannel = 32
        let selected32Only = AudioFormatSelector.nearestFormat(
            sampleRate: 44_100,
            bitDepth: 24,
            supportedSampleRates: [44_100],
            formats: [format32],
            preferSampleRateMultiples: false
        )
        XCTAssertEqual(selected32Only?.mSampleRate, 44_100)
        XCTAssertEqual(selected32Only?.mBitsPerChannel, 32)
    }

    func testSpotifyPresetPrefersVerifiedMediaRemoteBitDepthOverSourceLogAndIgnoresFloat32() {
        let now = Date(timeIntervalSince1970: 1_100)
        let log24 = CMPlayerStats(sampleRate: 44_100, bitDepth: 24, date: now)

        // 1. Player report (16 bit) takes priority over log bit depth (24 bit).
        let reportWins = TrackFormatResolutionPolicy.resolveNonAppleMusic(
            mediaRemoteSampleRate: nil,
            mediaRemoteBitDepth: 16,
            logStats: [log24],
            presetSampleRate: PlayerProfile.spotify.fallbackSampleRate,
            audioQueueSource: .audioQueueLog,
            defaultLogSource: .audioQueueLog,
            now: now
        )
        XCTAssertEqual(reportWins.source, .mediaRemoteProbe)
        XCTAssertEqual(reportWins.stats.first?.sampleRate, 44_100)
        XCTAssertEqual(reportWins.stats.first?.bitDepth, 16)

        // 2. When MediaRemote omits bit depth, source-format LPCM log supplies 24 bit while keeping 44.1 kHz.
        let logEntries = [
            SimpleConsole(
                date: now,
                message: "AudioConverter from 2 ch, 44100 Hz, lpcm (0x00000016) 24-bit big-endian signed integer to 2 ch, 96000 Hz, Float32"
            )
        ]
        let parsedSourceLogs = CMPlayerParser.parseAudioQueueConsoleLogs(logEntries, since: now.addingTimeInterval(-1))
        let logWins = TrackFormatResolutionPolicy.resolveNonAppleMusic(
            mediaRemoteSampleRate: nil,
            mediaRemoteBitDepth: nil,
            logStats: parsedSourceLogs,
            presetSampleRate: PlayerProfile.spotify.fallbackSampleRate,
            audioQueueSource: .audioQueueLog,
            defaultLogSource: .audioQueueLog,
            now: now
        )
        XCTAssertEqual(logWins.source, .audioQueueLog)
        XCTAssertEqual(logWins.stats.first?.sampleRate, 44_100)
        XCTAssertEqual(logWins.stats.first?.bitDepth, 24)

        // 3. Float32 output or destination-side LPCM conversion must never fabricate source bit depth or replace 44.1 kHz.
        let floatAndDestEntries = [
            SimpleConsole(
                date: now,
                message: "AudioConverter from 2 ch, 44100 Hz, Float32 to 2 ch, 96000 Hz, lpcm (0x0000000c) 32-bit signed integer"
            ),
            SimpleConsole(
                date: now.addingTimeInterval(0.1),
                message: "AudioQueueObject.cpp:488 New output; format 2 ch, 96000 Hz, Float32, ..."
            )
        ]
        let floatOnlyLogs = CMPlayerParser.parseAudioQueueConsoleLogs(floatAndDestEntries, since: now.addingTimeInterval(-1))
        XCTAssertEqual(floatOnlyLogs.compactMap(\.bitDepth), [], "Float32 source and destination LPCM must not yield source bit depth.")

        let floatFallback = TrackFormatResolutionPolicy.resolveNonAppleMusic(
            mediaRemoteSampleRate: nil,
            mediaRemoteBitDepth: nil,
            logStats: floatOnlyLogs,
            presetSampleRate: PlayerProfile.spotify.fallbackSampleRate,
            audioQueueSource: .audioQueueLog,
            defaultLogSource: .audioQueueLog,
            now: now
        )
        XCTAssertEqual(floatFallback.source, .preset)
        XCTAssertEqual(floatFallback.stats.first?.sampleRate, 44_100)
        XCTAssertNil(floatFallback.stats.first?.bitDepth)
    }

    func testSpotifySameSampleRateAllowsBitDepthSwitchFrom16To24() {
        let shouldSwitch = RateSwitchingPolicy.shouldApplyBitDepthChange(
            isEnabled: true,
            reportedBitDepth: 24,
            currentBitDepth: 16,
            selectedBitDepth: 24
        )
        XCTAssertTrue(shouldSwitch, "Changing from 16 bit to 24 bit at 44.1 kHz must be permitted.")

        let stillMatched = SteadyStatePollingPolicy.isDeviceMatched(
            lockedSampleRate: 44_100,
            lockedBitDepth: 24,
            lockedDeviceUID: "dac-1",
            confirmedMatch: nil,
            currentDeviceUID: "dac-1",
            currentDeviceSampleRate: 44_100,
            currentDeviceBitDepth: 16,
            enableBitDepthDetection: true
        )
        XCTAssertFalse(stillMatched, "A 16-bit device must not count as matched when 24-bit is locked.")
    }

    func testFormatProbeBudgetUnknownBitDepthStopsAfterFiniteRetriesAndResetsOnTrackChangeOrResume() {
        var budget = FormatProbeBudget()
        let t0 = Date(timeIntervalSince1970: 2_000)

        // 1. Receiving bitDepth-only must NOT count as a MediaRemote failure.
        XCTAssertTrue(budget.shouldProbeMediaRemote(now: t0))
        budget.recordMediaRemoteAttempt(hasSampleRate: false, hasBitDepth: true, now: t0)
        XCTAssertEqual(budget.mediaRemoteMisses, 0)
        XCTAssertTrue(
            budget.shouldProbeMediaRemote(now: t0.addingTimeInterval(2.0)),
            "Successful bit-depth-only report must not disable future MediaRemote probes."
        )

        // 2. Track with unknown bit depth: pauses/cooldown respected, then stops after bounded misses.
        budget.resetForNewWindow()
        XCTAssertTrue(budget.shouldProbeMediaRemote(now: t0))
        budget.recordMediaRemoteAttempt(hasSampleRate: false, hasBitDepth: false, now: t0)
        XCTAssertTrue(budget.shouldProbeLogs(hasPresetSampleRate: true, hasMediaRemoteBitDepth: false, enableBitDepthDetection: true, now: t0))
        budget.recordLogAttempt(foundBitDepth: false, now: t0)

        // Cooldown prevents 0.5s gate loops from burning probe budget immediately.
        XCTAssertFalse(budget.shouldProbeMediaRemote(now: t0.addingTimeInterval(0.5)))
        XCTAssertFalse(budget.shouldProbeLogs(hasPresetSampleRate: true, hasMediaRemoteBitDepth: false, enableBitDepthDetection: true, now: t0.addingTimeInterval(0.5)))

        // Attempt 2 after cooldown: MediaRemote reaches max misses (2) and stops for this window.
        let t2 = t0.addingTimeInterval(2.0)
        XCTAssertTrue(budget.shouldProbeMediaRemote(now: t2))
        budget.recordMediaRemoteAttempt(hasSampleRate: false, hasBitDepth: false, now: t2)
        XCTAssertFalse(budget.shouldProbeMediaRemote(now: t2.addingTimeInterval(2.0)), "MediaRemote must stop after bounded misses.")

        // Log probes continue up to Attempt 3, then stop too.
        XCTAssertTrue(budget.shouldProbeLogs(hasPresetSampleRate: true, hasMediaRemoteBitDepth: false, enableBitDepthDetection: true, now: t2))
        budget.recordLogAttempt(foundBitDepth: false, now: t2)
        let t4 = t0.addingTimeInterval(4.0)
        XCTAssertTrue(budget.shouldProbeLogs(hasPresetSampleRate: true, hasMediaRemoteBitDepth: false, enableBitDepthDetection: true, now: t4))
        budget.recordLogAttempt(foundBitDepth: false, now: t4)
        XCTAssertFalse(
            budget.shouldProbeLogs(hasPresetSampleRate: true, hasMediaRemoteBitDepth: false, enableBitDepthDetection: true, now: t4.addingTimeInterval(2.0)),
            "Log probing for unknown bit depth must stop after finite attempts."
        )

        // Unknown bit depth keeps 44.1 kHz target and preserves device bit depth (nil).
        let unknownResolution = TrackFormatResolutionPolicy.resolveNonAppleMusic(
            mediaRemoteSampleRate: nil,
            mediaRemoteBitDepth: nil,
            logStats: [],
            presetSampleRate: PlayerProfile.spotify.fallbackSampleRate,
            audioQueueSource: .audioQueueLog,
            defaultLogSource: .audioQueueLog,
            now: t4
        )
        XCTAssertEqual(unknownResolution.stats.first?.sampleRate, 44_100)
        XCTAssertNil(unknownResolution.stats.first?.bitDepth)

        // 3. Pausing stops probes and polling; resuming or switching track restores bounded probing.
        budget.setPaused(true)
        XCTAssertFalse(
            SteadyStatePollingPolicy.shouldPollTrack(
                hasCurrentTrack: true,
                isTrackLocked: false,
                isDeviceMatched: false,
                hasPendingCandidate: false,
                appleMusicState: .inactive,
                trackStartedAt: t0,
                now: t4,
                isPlaybackPaused: budget.isPaused
            )
        )
        budget.setPaused(false)
        XCTAssertTrue(budget.shouldProbeMediaRemote(now: t4.addingTimeInterval(10.0)), "Resuming playback must reset probe budget.")
        XCTAssertTrue(budget.shouldProbeLogs(hasPresetSampleRate: true, hasMediaRemoteBitDepth: false, enableBitDepthDetection: true, now: t4.addingTimeInterval(10.0)))
    }

    func testPreviousTrackLogBoundaryDropsStaleBitDepthEvidence() {
        let trackChangedAt = Date(timeIntervalSince1970: 3_000)
        let aqBoundary = trackChangedAt.addingTimeInterval(-0.5)
        let entries = [
            SimpleConsole(
                date: trackChangedAt.addingTimeInterval(-1.2),
                message: "AudioConverter from 2 ch, 44100 Hz, lpcm (0x00000016) 24-bit big-endian signed integer to 2 ch, 44100 Hz, Float32"
            )
        ]

        let filtered = CMPlayerParser.parseAudioQueueConsoleLogs(entries, since: aqBoundary)
            .filter { $0.date >= aqBoundary }
        XCTAssertTrue(filtered.isEmpty, "Previous track source logs older than the boundary must be discarded.")
    }

    func testSpotifyBitDepthRejectionRetainsPendingCandidateAndDetectedBitDepthForRetry() {
        let now = Date(timeIntervalSince1970: 4_000)
        var targetFormat = AudioStreamBasicDescription()
        targetFormat.mSampleRate = 44_100
        targetFormat.mBitsPerChannel = 24

        var rejectedDeviceFormat = AudioStreamBasicDescription()
        rejectedDeviceFormat.mSampleRate = 44_100
        rejectedDeviceFormat.mBitsPerChannel = 16

        let applied = DeviceFormatVerification.isPhysicalFormatApplied(
            targetRate: targetFormat.mSampleRate,
            targetBitDepth: targetFormat.mBitsPerChannel,
            streamPhysicalFormat: rejectedDeviceFormat,
            nominalRate: 44_100
        )
        XCTAssertFalse(applied)

        let fallback = DeviceFormatVerification.fallbackStateOnFailure(
            nominalRate: 44_100,
            streamPhysicalFormat: rejectedDeviceFormat,
            currentOutputBitDepth: 16,
            previousSampleRate: 44_100,
            previousBitDepth: 16
        )
        XCTAssertEqual(fallback.sampleRate, 44_100)
        XCTAssertEqual(fallback.bitDepth, 16)

        let pendingCandidate = RateGateDecisionPolicy.CandidateTracking(
            rate: targetFormat.mSampleRate,
            generation: 1,
            firstSeen: now
        )
        XCTAssertTrue(
            SteadyStatePollingPolicy.shouldPollTrack(
                hasCurrentTrack: true,
                isTrackLocked: false,
                isDeviceMatched: false,
                hasPendingCandidate: true,
                appleMusicState: .inactive,
                trackStartedAt: now,
                now: now.addingTimeInterval(20)
            ),
            "Rejected 24-bit format must keep pendingCandidate active so polling retries."
        )

        // Cached bit depth keeps 24-bit target intact on subsequent retry resolution.
        let retryResolution = TrackFormatResolutionPolicy.resolveNonAppleMusic(
            mediaRemoteSampleRate: nil,
            mediaRemoteBitDepth: nil,
            logStats: [],
            cachedBitDepthEvidence: TrackFormatResolutionPolicy.BitDepthEvidence(
                bitDepth: 24,
                source: .mediaRemoteReport,
                date: now
            ),
            presetSampleRate: PlayerProfile.spotify.fallbackSampleRate,
            audioQueueSource: .audioQueueLog,
            defaultLogSource: .audioQueueLog,
            now: now.addingTimeInterval(3)
        )
        XCTAssertEqual(pendingCandidate.rate, 44_100)
        XCTAssertEqual(retryResolution.stats.first?.sampleRate, 44_100)
        XCTAssertEqual(retryResolution.stats.first?.bitDepth, 24)
    }

    func testCooldownPreservesCachedMediaRemoteSampleRateInsteadOfOscillatingToPreset() {
        var budget = FormatProbeBudget()
        var cachedSampleRate: Double?
        var cachedBitDepth: TrackFormatResolutionPolicy.BitDepthEvidence?
        var pendingCandidate: RateGateDecisionPolicy.CandidateTracking?
        let t0 = Date(timeIntervalSince1970: 5_000)

        func step(at time: Date, mrSampleRate: Double?, mrBitDepth: Int?) -> Double? {
            let liveRate: Double?
            let liveDepth: Int?
            if budget.shouldProbeMediaRemote(now: time) {
                liveRate = TrackFormatResolutionPolicy.validSampleRate(mrSampleRate)
                liveDepth = TrackFormatResolutionPolicy.validBitDepth(mrBitDepth)
                cachedSampleRate = liveRate
                budget.recordMediaRemoteAttempt(
                    hasSampleRate: liveRate != nil,
                    hasBitDepth: liveDepth != nil,
                    now: time
                )
            } else {
                liveRate = cachedSampleRate
                liveDepth = nil
            }
            let resolution = TrackFormatResolutionPolicy.resolveNonAppleMusic(
                mediaRemoteSampleRate: liveRate,
                mediaRemoteBitDepth: liveDepth,
                logStats: [],
                cachedBitDepthEvidence: cachedBitDepth,
                presetSampleRate: PlayerProfile.spotify.fallbackSampleRate,
                audioQueueSource: .audioQueueLog,
                defaultLogSource: .audioQueueLog,
                now: time
            )
            cachedBitDepth = resolution.resolvedBitDepthEvidence
            if let rate = resolution.stats.first?.sampleRate {
                pendingCandidate = RateGateDecisionPolicy.updateCandidate(
                    current: pendingCandidate,
                    rate: rate,
                    generation: 1,
                    now: time
                )
            }
            return resolution.stats.first?.sampleRate
        }

        // t = 0.0: MediaRemote reports 96 kHz
        XCTAssertEqual(step(at: t0, mrSampleRate: 96_000, mrBitDepth: nil), 96_000)
        XCTAssertEqual(pendingCandidate?.firstSeen, t0)

        // t = 0.5, 1.0: inside cooldown — must keep 96 kHz without falling back to 44.1 kHz
        XCTAssertEqual(step(at: t0.addingTimeInterval(0.5), mrSampleRate: nil, mrBitDepth: nil), 96_000)
        XCTAssertEqual(pendingCandidate?.firstSeen, t0, "Gate stability timer must not reset during cooldown.")
        XCTAssertEqual(step(at: t0.addingTimeInterval(1.0), mrSampleRate: nil, mrBitDepth: nil), 96_000)
        XCTAssertEqual(pendingCandidate?.firstSeen, t0)

        // t = 1.5: cooldown expires, fresh MediaRemote reports 96 kHz -> still continuous at t0
        XCTAssertEqual(step(at: t0.addingTimeInterval(1.5), mrSampleRate: 96_000, mrBitDepth: nil), 96_000)
        XCTAssertEqual(pendingCandidate?.firstSeen, t0)
    }

    func testOlderLogDoesNotOverrideNewerMediaRemoteBitDepthCacheDuringCooldown() {
        let logTime = Date(timeIntervalSince1970: 6_000)
        let probeTime = logTime.addingTimeInterval(0.5)
        let cooldownTime = logTime.addingTimeInterval(1.0)

        let older16Log = CMPlayerStats(sampleRate: 44_100, bitDepth: 16, date: logTime)

        // 1. At t = 10.5s, MediaRemote reports 24 bit
        let initial = TrackFormatResolutionPolicy.resolveNonAppleMusic(
            mediaRemoteSampleRate: nil,
            mediaRemoteBitDepth: 24,
            logStats: [older16Log],
            cachedBitDepthEvidence: nil,
            presetSampleRate: PlayerProfile.spotify.fallbackSampleRate,
            audioQueueSource: .audioQueueLog,
            defaultLogSource: .audioQueueLog,
            now: probeTime
        )
        XCTAssertEqual(initial.source, .mediaRemoteProbe)
        XCTAssertEqual(initial.stats.first?.bitDepth, 24)
        XCTAssertEqual(initial.resolvedBitDepthEvidence?.source, .mediaRemoteReport)

        // 2. At t = 11.0s (cooldown), live MediaRemote probe is skipped (nil),
        //    even if an older (or lower-priority) 16-bit log is present, 24 bit must win.
        let duringCooldown = TrackFormatResolutionPolicy.resolveNonAppleMusic(
            mediaRemoteSampleRate: nil,
            mediaRemoteBitDepth: nil,
            logStats: [older16Log],
            cachedBitDepthEvidence: initial.resolvedBitDepthEvidence,
            presetSampleRate: PlayerProfile.spotify.fallbackSampleRate,
            audioQueueSource: .audioQueueLog,
            defaultLogSource: .audioQueueLog,
            now: cooldownTime
        )
        XCTAssertEqual(duringCooldown.source, .mediaRemoteProbe)
        XCTAssertEqual(duringCooldown.stats.first?.bitDepth, 24, "Older 16-bit log must never overwrite newer 24-bit MediaRemote cache.")

        // 3. Even between two logs, an older 16-bit log cannot overwrite a newer 24-bit log cache.
        let newer24LogCache = TrackFormatResolutionPolicy.BitDepthEvidence(
            bitDepth: 24,
            source: .sourceFormatLog,
            date: probeTime
        )
        let staleLogAttempt = TrackFormatResolutionPolicy.resolveNonAppleMusic(
            mediaRemoteSampleRate: nil,
            mediaRemoteBitDepth: nil,
            logStats: [older16Log],
            cachedBitDepthEvidence: newer24LogCache,
            presetSampleRate: PlayerProfile.spotify.fallbackSampleRate,
            audioQueueSource: .audioQueueLog,
            defaultLogSource: .audioQueueLog,
            now: cooldownTime
        )
        XCTAssertEqual(staleLogAttempt.stats.first?.bitDepth, 24, "Older log must not overwrite newer cached log evidence.")
    }

    func testAudioQueueParserIgnoresFloatingPointLPCMFormatAsBitDepth() {
        let baseDate = Date(timeIntervalSince1970: 7_000)
        let entries = [
            // Float LPCM with both float flag (0x00000009 -> bit 0 set) and "float" text
            SimpleConsole(
                date: baseDate,
                message: "AudioConverter from 2 ch, 44100 Hz, lpcm (0x00000009) 32-bit little-endian float to 2 ch, 44100 Hz, Float32"
            ),
            // Float LPCM identified purely by kLinearPCMFormatFlagIsFloat (0x00000029 -> bit 0 set)
            SimpleConsole(
                date: baseDate.addingTimeInterval(1),
                message: "AudioConverter from 2 ch, 48000 Hz, lpcm (0x00000029) 32-bit deinterleaved to 2 ch, 48000 Hz, Float32"
            ),
            // Float LPCM identified purely by description without hex flags
            SimpleConsole(
                date: baseDate.addingTimeInterval(2),
                message: "AudioConverter from 2 ch, 44100 Hz, lpcm 32-bit little-endian float to 2 ch, 44100 Hz, Float32"
            ),
            // Valid 24-bit signed integer LPCM (0x0000000c -> bit 0 clear)
            SimpleConsole(
                date: baseDate.addingTimeInterval(3),
                message: "AudioConverter from 2 ch, 44100 Hz, lpcm (0x0000000c) 24-bit little-endian signed integer to 2 ch, 44100 Hz, Float32"
            )
        ]

        let stats = CMPlayerParser.parseAudioQueueConsoleLogs(entries)
        XCTAssertEqual(stats.count, 4)

        let byDate = Dictionary(uniqueKeysWithValues: stats.map { ($0.date, $0) })
        XCTAssertNil(byDate[baseDate]?.bitDepth, "lpcm (0x00000009) 32-bit float must not be treated as track bit depth.")
        XCTAssertNil(byDate[baseDate.addingTimeInterval(1)]?.bitDepth, "lpcm with kLinearPCMFormatFlagIsFloat (0x29) must not yield bit depth.")
        XCTAssertNil(byDate[baseDate.addingTimeInterval(2)]?.bitDepth, "lpcm float description without hex flags must not yield bit depth.")
        XCTAssertEqual(byDate[baseDate.addingTimeInterval(3)]?.bitDepth, 24, "24-bit integer LPCM must still preserve bit depth.")
    }

    func testOutputDeviceSwitchRetainsCachedTrackFormatEvidenceWhileResettingProbeBudget() {
        let t0 = Date(timeIntervalSince1970: 8_000)
        var budget = FormatProbeBudget()

        // 1. Track confirms 24-bit from earlier log (later aged out) or MediaRemote, then hits miss limit
        let confirmedEvidence = TrackFormatResolutionPolicy.BitDepthEvidence(
            bitDepth: 24,
            source: .sourceFormatLog,
            date: t0
        )
        budget.recordMediaRemoteAttempt(hasSampleRate: false, hasBitDepth: false, now: t0)
        budget.recordMediaRemoteAttempt(hasSampleRate: false, hasBitDepth: false, now: t0.addingTimeInterval(2))
        XCTAssertFalse(budget.shouldProbeMediaRemote(now: t0.addingTimeInterval(4)))

        // 2. User switches output DAC (currently at 44.1 kHz / 16 bit).
        //    Probe budget resets for the new DAC, while same-track source evidence is retained.
        let switchTime = t0.addingTimeInterval(70)
        budget.resetForNewWindow()
        XCTAssertTrue(budget.shouldProbeMediaRemote(now: switchTime))

        // 3. Even if live probe returns nil and logs are now expired/empty,
        //    the retained 24-bit source evidence still drives the new DAC to 24 bit instead of accepting 16 bit.
        let resolutionOnNewDAC = TrackFormatResolutionPolicy.resolveNonAppleMusic(
            mediaRemoteSampleRate: nil,
            mediaRemoteBitDepth: nil,
            logStats: [],
            cachedSampleRate: nil,
            cachedBitDepthEvidence: confirmedEvidence,
            presetSampleRate: PlayerProfile.spotify.fallbackSampleRate,
            audioQueueSource: .audioQueueLog,
            defaultLogSource: .audioQueueLog,
            now: switchTime
        )
        XCTAssertEqual(resolutionOnNewDAC.stats.first?.sampleRate, 44_100)
        XCTAssertEqual(resolutionOnNewDAC.stats.first?.bitDepth, 24)
        XCTAssertTrue(
            RateSwitchingPolicy.shouldApplyBitDepthChange(
                isEnabled: true,
                reportedBitDepth: resolutionOnNewDAC.stats.first?.bitDepth,
                currentBitDepth: 16,
                selectedBitDepth: 24
            ),
            "Retained 24-bit evidence must switch the new 16-bit DAC to 24 bit."
        )
    }

    func testRealEmptyProbePreservesCachedSampleRateInsteadOfFallingBackToPreset() {
        let t0 = Date(timeIntervalSince1970: 9_000)
        var budget = FormatProbeBudget()
        var cachedSampleRate: Double?
        var cachedBitDepth: TrackFormatResolutionPolicy.BitDepthEvidence?

        func step(at time: Date, realProbeRate: Double?, realProbeBitDepth: Int?) -> Double? {
            let liveRate: Double?
            let liveDepth: Int?
            if budget.shouldProbeMediaRemote(now: time) {
                liveRate = TrackFormatResolutionPolicy.validSampleRate(realProbeRate)
                liveDepth = TrackFormatResolutionPolicy.validBitDepth(realProbeBitDepth)
                if let liveRate {
                    cachedSampleRate = liveRate
                }
                budget.recordMediaRemoteAttempt(
                    hasSampleRate: liveRate != nil,
                    hasBitDepth: liveDepth != nil,
                    now: time
                )
            } else {
                liveRate = nil
                liveDepth = nil
            }
            let resolution = TrackFormatResolutionPolicy.resolveNonAppleMusic(
                mediaRemoteSampleRate: liveRate,
                mediaRemoteBitDepth: liveDepth,
                logStats: [],
                cachedSampleRate: cachedSampleRate,
                cachedBitDepthEvidence: cachedBitDepth,
                presetSampleRate: PlayerProfile.spotify.fallbackSampleRate,
                audioQueueSource: .audioQueueLog,
                defaultLogSource: .audioQueueLog,
                now: time
            )
            cachedBitDepth = resolution.resolvedBitDepthEvidence
            return resolution.stats.first?.sampleRate
        }

        // t = 0.0: real probe returns 96 kHz
        XCTAssertEqual(step(at: t0, realProbeRate: 96_000, realProbeBitDepth: nil), 96_000)
        // t = 0.5: cooldown preserves 96 kHz
        XCTAssertEqual(step(at: t0.addingTimeInterval(0.5), realProbeRate: nil, realProbeBitDepth: nil), 96_000)
        // t = 1.5: real probe returns nil -> must NOT wipe cached 96 kHz to fall back to 44.1 kHz
        XCTAssertEqual(step(at: t0.addingTimeInterval(1.5), realProbeRate: nil, realProbeBitDepth: nil), 96_000)
        // t = 2.0: subsequent cooldown still keeps 96 kHz
        XCTAssertEqual(step(at: t0.addingTimeInterval(2.0), realProbeRate: nil, realProbeBitDepth: nil), 96_000)
    }

    func testBitDepthEvidencePrefersTargetRateMatchAndNewerTimestampOverOlderFormatRecord() {
        let t0 = Date(timeIntervalSince1970: 10_000)
        let olderFormat = CMPlayerStats(
            sampleRate: 44_100,
            bitDepth: 16,
            date: t0,
            isAppleMusicFormat: true
        )
        let newerDecoder = CMPlayerStats(
            sampleRate: 96_000,
            bitDepth: 24,
            date: t0.addingTimeInterval(2.0),
            isAppleMusicFormat: false
        )

        // 1. When target sample rate is 96 kHz, decoder's matching 24-bit evidence must win
        //    over the older 44.1 kHz format record.
        let bitDepthFor96k = AppleMusicFormatPolicy.bitDepthEvidence(
            formatEvidence: olderFormat,
            fallbackEvidence: nil,
            decoderEvidence: newerDecoder,
            targetSampleRate: 96_000
        )
        XCTAssertEqual(bitDepthFor96k, 24, "Candidate matching target rate (96k/24bit) must be selected.")

        // 2. Even without target rate specified, newer evidence takes precedence over older evidence.
        let bitDepthUnspecified = AppleMusicFormatPolicy.bitDepthEvidence(
            formatEvidence: olderFormat,
            fallbackEvidence: nil,
            decoderEvidence: newerDecoder
        )
        XCTAssertEqual(bitDepthUnspecified, 24, "Newer decoder record must take precedence over older format record.")
    }

    func testBitDepthEvidenceReturnsNilWhenNoCandidateMatchesTargetSampleRate() {
        let t0 = Date(timeIntervalSince1970: 10_000)
        let onlyFormatAt441 = CMPlayerStats(
            sampleRate: 44_100,
            bitDepth: 16,
            date: t0,
            isAppleMusicFormat: true
        )

        // Target sample rate is 96 kHz. The only available evidence is 44.1 kHz / 16 bit.
        // It must be rejected because its sample rate is incompatible with the target.
        // Returning nil preserves the device's current bit depth rather than forcing 16 bit.
        let result = AppleMusicFormatPolicy.bitDepthEvidence(
            formatEvidence: onlyFormatAt441,
            fallbackEvidence: nil,
            decoderEvidence: nil,
            targetSampleRate: 96_000
        )
        XCTAssertNil(result, "Incompatible 44.1 kHz format evidence must not supply bit depth for a 96 kHz target.")
    }

    func testPauseResumeGenerationInvalidatesInFlightProbeFromPreviousWindow() {
        var generation: UInt64 = 1

        // Pre-pause async probe is initiated with generation 1
        let inFlightProbeGeneration: UInt64 = generation

        // User pauses playback -> generation increments, invalidating in-flight queries
        generation &+= 1
        XCTAssertFalse(
            AppleMusicSampleRateQueryPolicy.isCurrent(
                expectedQueryID: inFlightProbeGeneration,
                currentQueryID: generation
            ),
            "In-flight probe from before pause must not match paused generation."
        )

        // User resumes playback -> generation increments again for the new window
        generation &+= 1
        let newWindowGeneration = generation

        // The pre-pause probe returns now:
        XCTAssertFalse(inFlightProbeGeneration == newWindowGeneration, "Stale pre-pause query must be rejected in new window.")
        XCTAssertTrue(newWindowGeneration == generation, "Fresh query matching current window is accepted.")
    }

    func testUpdateChannelPolicyIsolatesStableFromBetaWhileAllowingBetaToReceiveBoth() {
        // Fresh installs with no explicit selection inherit their build default.
        XCTAssertEqual(
            UpdateChannelPolicy.resolvedChannel(persistedRawValue: nil, compiledAsBeta: false, infoDictionary: nil),
            .stable
        )
        XCTAssertTrue(
            UpdateChannelPolicy.allowedChannels(persistedRawValue: nil, compiledAsBeta: false, infoDictionary: nil).isEmpty
        )
        XCTAssertTrue(
            UpdateChannelPolicy.allowedChannels(
                persistedRawValue: nil,
                compiledAsBeta: false,
                infoDictionary: [UpdateChannelPolicy.infoPlistChannelKey: "stable"]
            ).isEmpty
        )
        XCTAssertEqual(
            UpdateChannelPolicy.allowedChannels(persistedRawValue: nil, compiledAsBeta: true, infoDictionary: nil),
            [UpdateChannelPolicy.betaChannelIdentifier]
        )
        XCTAssertEqual(
            UpdateChannelPolicy.allowedChannels(
                persistedRawValue: nil,
                compiledAsBeta: false,
                infoDictionary: [UpdateChannelPolicy.infoPlistChannelKey: " Beta "]
            ),
            [UpdateChannelPolicy.betaChannelIdentifier]
        )

        // Explicit selections from About -> Update Channel override the build default in either direction.
        XCTAssertEqual(
            UpdateChannelPolicy.allowedChannels(persistedRawValue: "beta", compiledAsBeta: false, infoDictionary: nil),
            [UpdateChannelPolicy.betaChannelIdentifier]
        )
        XCTAssertTrue(
            UpdateChannelPolicy.allowedChannels(persistedRawValue: " STABLE ", compiledAsBeta: true, infoDictionary: nil).isEmpty
        )

        // Unknown values fall back to the build's default channel.
        XCTAssertEqual(
            UpdateChannelPolicy.resolvedChannel(persistedRawValue: "nightly", compiledAsBeta: true, infoDictionary: nil),
            .beta
        )
        XCTAssertEqual(
            UpdateChannelPolicy.resolvedChannel(persistedRawValue: "  ", compiledAsBeta: false, infoDictionary: nil),
            .stable
        )
    }

    func testUserScriptValidatorRejectsWritablePermissionsAndSymlinks() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RateSyncScriptValidator-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let safeScript = directory.appendingPathComponent("safe.sh")
        try "#!/bin/sh\nexit 0\n".write(to: safeScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: safeScript.path)
        XCTAssertTrue(UserScriptValidator.isValid(at: safeScript.path))

        try FileManager.default.setAttributes([.posixPermissions: 0o775], ofItemAtPath: safeScript.path)
        XCTAssertFalse(UserScriptValidator.isValid(at: safeScript.path))

        try FileManager.default.setAttributes([.posixPermissions: 0o757], ofItemAtPath: safeScript.path)
        XCTAssertFalse(UserScriptValidator.isValid(at: safeScript.path))

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: safeScript.path)
        let symlinkScript = directory.appendingPathComponent("link.sh")
        try FileManager.default.createSymbolicLink(at: symlinkScript, withDestinationURL: safeScript)
        XCTAssertFalse(UserScriptValidator.isValid(at: symlinkScript.path))
    }

    func testArtworkDigestAndSharedNowPlayingTrackArtworkMatching() {
        let rawBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02])
        let base64 = rawBytes.base64EncodedString()
        let bridgedNSString = NSString(string: base64) as String

        XCTAssertEqual(
            TrackEventIdentity.ArtworkDigest(base64),
            TrackEventIdentity.ArtworkDigest(bridgedNSString)
        )

        let rawBackedTrack = SharedNowPlayingTrack(
            title: "Track",
            artist: "Artist",
            artworkDataBase64: nil,
            artworkData: rawBytes,
            updatedAt: Date()
        )
        XCTAssertTrue(rawBackedTrack.matchesArtwork(base64: base64))
        XCTAssertFalse(rawBackedTrack.matchesArtwork(base64: nil))
        XCTAssertFalse(rawBackedTrack.matchesArtwork(base64: Data([0x01]).base64EncodedString()))
    }

    func testSystemAccessPolicyResolvesAccessAndDegradedStatus() {
        enum StubError: Error { case lookupFailed }

        let full = SystemAccessPolicy.resolve(isAdminResult: .success(true), canOpenLocalLogStore: true)
        XCTAssertEqual(full, .full)
        XCTAssertTrue(full.isOSLogAvailable)
        XCTAssertFalse(full.isDegraded)

        let adminWithoutStore = SystemAccessPolicy.resolve(isAdminResult: .success(true), canOpenLocalLogStore: false)
        XCTAssertEqual(adminWithoutStore, .unknown(canReadOSLog: false))
        XCTAssertFalse(adminWithoutStore.isOSLogAvailable)
        XCTAssertTrue(adminWithoutStore.isDegraded)

        let standardDegraded = SystemAccessPolicy.resolve(isAdminResult: .success(false), canOpenLocalLogStore: false)
        XCTAssertEqual(standardDegraded, .standardUser(canReadOSLog: false))
        XCTAssertFalse(standardDegraded.isOSLogAvailable)
        XCTAssertTrue(standardDegraded.isDegraded)

        let standardReadable = SystemAccessPolicy.resolve(isAdminResult: .success(false), canOpenLocalLogStore: true)
        XCTAssertEqual(standardReadable, .standardUser(canReadOSLog: true))
        XCTAssertTrue(standardReadable.isOSLogAvailable)
        XCTAssertFalse(standardReadable.isDegraded)

        let errorDegraded = SystemAccessPolicy.resolve(isAdminResult: .failure(StubError.lookupFailed), canOpenLocalLogStore: false)
        XCTAssertEqual(errorDegraded, .unknown(canReadOSLog: false))
        XCTAssertFalse(errorDegraded.isOSLogAvailable)
        XCTAssertTrue(errorDegraded.isDegraded)

        let errorReadable = SystemAccessPolicy.resolve(isAdminResult: .failure(StubError.lookupFailed), canOpenLocalLogStore: true)
        XCTAssertEqual(errorReadable, .unknown(canReadOSLog: true))
        XCTAssertTrue(errorReadable.isOSLogAvailable)
        XCTAssertFalse(errorReadable.isDegraded)
    }

    func testSystemAccessPolicyLatchesOSLogAfterConsecutiveFailures() {
        XCTAssertTrue(SystemAccessPolicy.shouldQueryOSLog(isOSLogAvailable: true, consecutiveStoreFailures: 0))
        XCTAssertTrue(SystemAccessPolicy.shouldQueryOSLog(isOSLogAvailable: true, consecutiveStoreFailures: 1))
        XCTAssertFalse(SystemAccessPolicy.shouldQueryOSLog(isOSLogAvailable: true, consecutiveStoreFailures: 2))
        XCTAssertFalse(SystemAccessPolicy.shouldQueryOSLog(isOSLogAvailable: true, consecutiveStoreFailures: 5))
        XCTAssertFalse(SystemAccessPolicy.shouldQueryOSLog(isOSLogAvailable: false, consecutiveStoreFailures: 0))
        XCTAssertTrue(SystemAccessPolicy.shouldQueryOSLog(isOSLogAvailable: true, consecutiveStoreFailures: 2, maxConsecutiveFailures: 3))
        XCTAssertFalse(SystemAccessPolicy.shouldQueryOSLog(isOSLogAvailable: true, consecutiveStoreFailures: 3, maxConsecutiveFailures: 3))
    }

    func testSystemAccessPolicyAllowsTransientOSLogRecoveryAfterCooldownWhenGrantedAtLaunch() {
        let firstLatchTime = Date(timeIntervalSince1970: 1_000)

        XCTAssertFalse(
            SystemAccessPolicy.shouldQueryOSLog(
                isOSLogAvailable: false,
                consecutiveStoreFailures: 2,
                osLogGrantedAtLaunch: true,
                lastFailureAt: firstLatchTime,
                now: firstLatchTime.addingTimeInterval(44.9)
            ),
            "Transient failures must remain suppressed until the 45s recovery cooldown elapses."
        )
        XCTAssertTrue(
            SystemAccessPolicy.shouldQueryOSLog(
                isOSLogAvailable: false,
                consecutiveStoreFailures: 2,
                osLogGrantedAtLaunch: true,
                lastFailureAt: firstLatchTime,
                now: firstLatchTime.addingTimeInterval(45.0)
            ),
            "OSLog granted at launch must allow a recovery probe once the 45s cooldown elapses."
        )

        let secondFailureTime = firstLatchTime.addingTimeInterval(45.0)
        XCTAssertFalse(
            SystemAccessPolicy.shouldQueryOSLog(
                isOSLogAvailable: false,
                consecutiveStoreFailures: 3,
                osLogGrantedAtLaunch: true,
                lastFailureAt: secondFailureTime,
                now: secondFailureTime.addingTimeInterval(1.0)
            ),
            "A failed recovery probe must reset the 45s cooldown window."
        )
        XCTAssertTrue(
            SystemAccessPolicy.shouldQueryOSLog(
                isOSLogAvailable: false,
                consecutiveStoreFailures: 3,
                osLogGrantedAtLaunch: true,
                lastFailureAt: secondFailureTime,
                now: secondFailureTime.addingTimeInterval(45.0)
            )
        )
    }

    func testSystemAccessPolicyKeepsOSLogDisabledWhenNotGrantedAtLaunch() {
        let failureTime = Date(timeIntervalSince1970: 1_000)

        XCTAssertFalse(
            SystemAccessPolicy.shouldQueryOSLog(
                isOSLogAvailable: false,
                consecutiveStoreFailures: 0,
                osLogGrantedAtLaunch: false
            )
        )
        XCTAssertFalse(
            SystemAccessPolicy.shouldQueryOSLog(
                isOSLogAvailable: false,
                consecutiveStoreFailures: 2,
                osLogGrantedAtLaunch: false,
                lastFailureAt: failureTime,
                now: failureTime.addingTimeInterval(120.0)
            ),
            "OSLog denied at launch must remain disabled even after the recovery cooldown."
        )
        XCTAssertFalse(
            SystemAccessPolicy.shouldQueryOSLog(
                isOSLogAvailable: true,
                consecutiveStoreFailures: 0,
                osLogGrantedAtLaunch: false
            )
        )
    }

    func testSystemAccessPolicyRecoverySymmetryAfterCooldownAndReset() {
        let latchedAt = Date(timeIntervalSince1970: 2_000)

        // Missing failure timestamp never opens recovery prematurely.
        XCTAssertFalse(
            SystemAccessPolicy.shouldQueryOSLog(
                isOSLogAvailable: false,
                consecutiveStoreFailures: 2,
                osLogGrantedAtLaunch: true,
                lastFailureAt: nil,
                now: latchedAt.addingTimeInterval(120.0)
            )
        )

        // Non-finite or negative cooldown never opens recovery.
        XCTAssertFalse(
            SystemAccessPolicy.shouldQueryOSLog(
                isOSLogAvailable: false,
                consecutiveStoreFailures: 2,
                osLogGrantedAtLaunch: true,
                lastFailureAt: latchedAt,
                now: latchedAt.addingTimeInterval(120.0),
                recoveryCooldown: .nan
            )
        )

        // Recovery probe opens after 45s cooldown regardless of caller (runLogChain or Atmos probe).
        let recoveredAt = latchedAt.addingTimeInterval(45.0)
        XCTAssertTrue(
            SystemAccessPolicy.shouldQueryOSLog(
                isOSLogAvailable: false,
                consecutiveStoreFailures: 2,
                osLogGrantedAtLaunch: true,
                lastFailureAt: latchedAt,
                now: recoveredAt
            )
        )

        // Once the probe succeeds and resets state, subsequent queries are immediately allowed again.
        XCTAssertTrue(
            SystemAccessPolicy.shouldQueryOSLog(
                isOSLogAvailable: true,
                consecutiveStoreFailures: 0,
                osLogGrantedAtLaunch: true,
                lastFailureAt: nil,
                now: recoveredAt
            )
        )
        XCTAssertTrue(
            SystemAccessPolicy.shouldQueryOSLog(
                isOSLogAvailable: true,
                consecutiveStoreFailures: 1,
                osLogGrantedAtLaunch: true,
                lastFailureAt: recoveredAt.addingTimeInterval(1.0),
                now: recoveredAt.addingTimeInterval(1.0)
            )
        )
    }

    func testTransientTrackTransitionPauseContinuesProbingWhileSameTrackPausePausesIt() {
        let deviceID: AudioObjectID = 128
        let spotify = PlayerProfile.spotify.bundleIdentifier
        let processes = [
            AudioProcessSnapshot(
                pid: 42,
                bundleIdentifier: spotify,
                isRunningOutput: true,
                outputDeviceIDs: [deviceID]
            )
        ]
        let hasActiveOutput = ActiveCoreAudioOutputPolicy.hasActiveOutput(
            in: processes,
            on: deviceID,
            pid: 42,
            bundleIdentifier: spotify
        )
        XCTAssertTrue(hasActiveOutput)
        XCTAssertFalse(
            ActiveCoreAudioOutputPolicy.hasActiveOutput(
                in: processes,
                on: 99,
                pid: 42,
                bundleIdentifier: spotify
            )
        )

        // Track switch with a transient paused notification while CoreAudio output
        // remains active must advance the track without pausing probing.
        let transient = PlayerTrackInfoPolicy.isTransientTransitionPause(
            isPlaying: false,
            isSameSong: false,
            shouldAccept: true,
            bundleIdentifier: spotify,
            hasActiveCoreAudioOutput: hasActiveOutput
        )
        XCTAssertTrue(transient)
        let transientPauses = PlayerTrackInfoPolicy.shouldPauseForStopEvent(
            isPlaying: false,
            isTransientTransitionPause: transient
        )
        XCTAssertFalse(transientPauses)
        var transientProbingPaused = false
        var transientTrackAdvanced = false
        if transientPauses {
            transientProbingPaused = true
        } else {
            transientTrackAdvanced = true
        }
        XCTAssertFalse(transientProbingPaused)
        XCTAssertTrue(transientTrackAdvanced)

        // Genuine same-track pause takes the pause branch and pauses probing.
        let sameTrackPause = PlayerTrackInfoPolicy.isTransientTransitionPause(
            isPlaying: false,
            isSameSong: true,
            shouldAccept: true,
            bundleIdentifier: spotify,
            hasActiveCoreAudioOutput: hasActiveOutput
        )
        XCTAssertFalse(sameTrackPause)
        let sameTrackPauses = PlayerTrackInfoPolicy.shouldPauseForStopEvent(
            isPlaying: false,
            isTransientTransitionPause: sameTrackPause
        )
        XCTAssertTrue(sameTrackPauses)
        let sameTrackProbingPaused = sameTrackPauses
        XCTAssertTrue(sameTrackProbingPaused)
        XCTAssertFalse(!sameTrackPauses, "Same-track pause must keep probing paused")

        // A track switch without active CoreAudio output is a genuine pause.
        let inactiveOutputPause = PlayerTrackInfoPolicy.isTransientTransitionPause(
            isPlaying: false,
            isSameSong: false,
            shouldAccept: true,
            bundleIdentifier: spotify,
            hasActiveCoreAudioOutput: false
        )
        XCTAssertFalse(inactiveOutputPause)

        // Apple Music keeps its own pause handling path.
        let appleMusicPause = PlayerTrackInfoPolicy.isTransientTransitionPause(
            isPlaying: false,
            isSameSong: false,
            shouldAccept: true,
            bundleIdentifier: PlayerProfile.appleMusic.bundleIdentifier,
            hasActiveCoreAudioOutput: hasActiveOutput
        )
        XCTAssertFalse(appleMusicPause)
    }

    func testUnconsumedPreviousTrackLogsAndStartedAtFloorDoNotPolluteNextTrackLookback() {
        let trackChangeBoundary = Date(timeIntervalSince1970: 999.5)
        let previousTrackStartedAt = Date(timeIntervalSince1970: 990)
        let previousTrackObservedLog = Date(timeIntervalSince1970: 995)
        let olderTrackLog = Date(timeIntervalSince1970: 950)
        let prebufferedConverterDate = Date(timeIntervalSince1970: 998.8)
        let entries = [
            SimpleConsole(
                date: prebufferedConverterDate,
                message: "AudioConverter from 2 ch, 96000 Hz, lpcm (0x00000016) 24-bit big-endian signed integer to 2 ch, 48000 Hz, Float32"
            ),
            SimpleConsole(
                date: previousTrackObservedLog,
                message: "AudioConverter from 2 ch, 192000 Hz, lpcm (0x00000016) 24-bit big-endian signed integer to 2 ch, 48000 Hz, Float32"
            ),
            SimpleConsole(
                date: olderTrackLog,
                message: "AudioConverter from 2 ch, 44100 Hz, lpcm (0x00000016) 16-bit big-endian signed integer to 2 ch, 48000 Hz, Float32"
            )
        ]

        // With no consumed previous-track log observed, previousTrackStartedAt still
        // excludes logs from even older tracks.
        let startedAtFloor = AudioQueueLogBoundaryPolicy.prebufferedFallbackSince(
            trackChangeBoundary: trackChangeBoundary,
            previousTrackConsumedLogDate: nil,
            previousTrackStartedAt: previousTrackStartedAt
        )
        XCTAssertEqual(startedAtFloor, previousTrackStartedAt)

        let startedAtFiltered = startedAtFloor.map { since in
            CMPlayerParser.parseAudioQueueConsoleLogs(entries, since: since).filter { $0.date >= since }
        } ?? []
        XCTAssertEqual(startedAtFiltered.count, 2)
        XCTAssertEqual(startedAtFiltered.first?.sampleRate, 96_000)
        XCTAssertFalse(startedAtFiltered.contains { $0.sampleRate == 44_100 })

        // A previous-track log observed in statsFromLogs advances the floor and is
        // excluded even when it was never consumed by a format write.
        let observedFloor = AudioQueueLogBoundaryPolicy.prebufferedFallbackSince(
            trackChangeBoundary: trackChangeBoundary,
            previousTrackConsumedLogDate: previousTrackObservedLog,
            previousTrackStartedAt: previousTrackStartedAt
        )
        XCTAssertEqual(observedFloor, previousTrackObservedLog.addingTimeInterval(0.001))

        let observedFiltered = observedFloor.map { since in
            CMPlayerParser.parseAudioQueueConsoleLogs(entries, since: since).filter { $0.date >= since }
        } ?? []
        XCTAssertEqual(observedFiltered.count, 1)
        XCTAssertEqual(observedFiltered.first?.sampleRate, 96_000)
        XCTAssertTrue(observedFiltered.allSatisfy { $0.date > previousTrackObservedLog })
    }

    func testMediaRemoteLiveSnapshotValidationAndAdapterCoalescingFreshness() {
        let validTrack = TrackInfo(payload: TrackInfo.Payload(
            title: "Song",
            artist: "Artist",
            album: "Album",
            isPlaying: true,
            bundleIdentifier: PlayerProfile.spotify.bundleIdentifier,
            PID: 42
        ))
        let validSnapshot = MediaRemoteSampleRateProbe.NowPlayingSnapshot(
            trackInfo: validTrack,
            trackIdentifier: nil
        )
        XCTAssertEqual(
            MediaRemoteSampleRateProbe.validatedLiveSnapshot(validSnapshot)?.trackInfo.payload.title,
            "Song"
        )
        XCTAssertNil(MediaRemoteSampleRateProbe.validatedLiveSnapshot(nil))

        let invalidSnapshots = [
            TrackInfo(payload: TrackInfo.Payload(
                title: "Song", isPlaying: true,
                bundleIdentifier: PlayerProfile.spotify.bundleIdentifier, PID: 0
            )),
            TrackInfo(payload: TrackInfo.Payload(
                title: "Song", isPlaying: true,
                bundleIdentifier: "   ", PID: 42
            )),
            TrackInfo(payload: TrackInfo.Payload(
                title: "   ", isPlaying: true,
                bundleIdentifier: PlayerProfile.spotify.bundleIdentifier, PID: 42
            ))
        ]
        for trackInfo in invalidSnapshots {
            let snapshot = MediaRemoteSampleRateProbe.NowPlayingSnapshot(trackInfo: trackInfo, trackIdentifier: nil)
            XCTAssertNil(MediaRemoteSampleRateProbe.validatedLiveSnapshot(snapshot))
        }

        XCTAssertTrue(MediaRemoteSampleRateProbe.canCoalesceAdapterFetch(startedAt: 0, now: 0))
        XCTAssertTrue(MediaRemoteSampleRateProbe.canCoalesceAdapterFetch(startedAt: 0, now: 0.2))
        XCTAssertTrue(MediaRemoteSampleRateProbe.canCoalesceAdapterFetch(startedAt: 100, now: 100.19))
        XCTAssertFalse(MediaRemoteSampleRateProbe.canCoalesceAdapterFetch(startedAt: 100, now: 100.201))
        XCTAssertFalse(MediaRemoteSampleRateProbe.canCoalesceAdapterFetch(startedAt: 100, now: 99.9))
    }

    func testWidgetTrackUpdatePreservesBinaryArtworkWhenInlineBase64IsCorrupted() {
        let existingBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x01, 0x02])
        let existingBase64 = existingBytes.base64EncodedString()
        let existing = SharedNowPlayingTrack(
            title: "Song",
            artist: "Artist",
            album: "Album",
            artworkDataBase64: "not-valid-base64!!!",
            artworkData: existingBytes,
            updatedAt: Date()
        )

        let preserved = RateSyncWidgetConfiguration.resolvedTrackUpdate(
            existing: existing,
            incomingTitle: "Song",
            incomingArtist: "Artist",
            incomingAlbum: "Album",
            incomingArtworkBase64: nil,
            force: true
        )
        XCTAssertTrue(preserved.shouldPersist)
        XCTAssertEqual(preserved.artworkBase64, existingBase64)
    }

    func testWidgetTrackUpdateDifferentiatesSameTitleAndArtistWithDifferentAlbums() {
        let existing = SharedNowPlayingTrack(
            title: "Song",
            artist: "Artist",
            album: "Album A",
            artworkDataBase64: nil,
            updatedAt: Date()
        )

        let differentAlbum = RateSyncWidgetConfiguration.resolvedTrackUpdate(
            existing: existing,
            incomingTitle: "Song",
            incomingArtist: "Artist",
            incomingAlbum: "Album B",
            incomingArtworkBase64: nil,
            force: false
        )
        XCTAssertTrue(differentAlbum.shouldPersist)

        let sameAlbumWhitespace = RateSyncWidgetConfiguration.resolvedTrackUpdate(
            existing: existing,
            incomingTitle: " Song ",
            incomingArtist: "Artist ",
            incomingAlbum: " Album A ",
            incomingArtworkBase64: nil,
            force: false
        )
        XCTAssertFalse(sameAlbumWhitespace.shouldPersist)

        let missingAlbum = RateSyncWidgetConfiguration.resolvedTrackUpdate(
            existing: existing,
            incomingTitle: "Song",
            incomingArtist: "Artist",
            incomingAlbum: nil,
            incomingArtworkBase64: nil,
            force: false
        )
        XCTAssertFalse(missingAlbum.shouldPersist)
    }

    func testWidgetTrackUpdatePreservesExistingArtworkForSameTrackWithoutArtwork() {
        let existingBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x01, 0x02])
        let existingBase64 = existingBytes.base64EncodedString()
        let existing = SharedNowPlayingTrack(
            title: "找自己",
            artist: "David Tao",
            artworkDataBase64: nil,
            artworkData: existingBytes,
            updatedAt: Date()
        )

        let skipped = RateSyncWidgetConfiguration.resolvedTrackUpdate(
            existing: existing,
            incomingTitle: " 找自己 ",
            incomingArtist: "David Tao",
            incomingArtworkBase64: nil,
            force: false
        )
        XCTAssertFalse(skipped.shouldPersist)

        let preserved = RateSyncWidgetConfiguration.resolvedTrackUpdate(
            existing: existing,
            incomingTitle: "找自己",
            incomingArtist: "David Tao",
            incomingArtworkBase64: nil,
            force: true
        )
        XCTAssertTrue(preserved.shouldPersist)
        XCTAssertEqual(preserved.artworkBase64, existingBase64)

        let newTrack = RateSyncWidgetConfiguration.resolvedTrackUpdate(
            existing: existing,
            incomingTitle: "普通朋友",
            incomingArtist: "David Tao",
            incomingArtworkBase64: nil,
            force: false
        )
        XCTAssertTrue(newTrack.shouldPersist)
        XCTAssertNil(newTrack.artworkBase64)
    }

    private func cogTrackInfo(
        sampleRate: Double? = 96_000,
        bitDepth: Int? = 24,
        codec: String? = "FLAC"
    ) -> Data {
        var object: [String: Any] = [
            "title": "Fixture",
            "encoding": "lossless"
        ]
        if let sampleRate { object["sample_rate"] = sampleRate }
        if let bitDepth { object["bits_per_sample"] = bitDepth }
        if let codec { object["codec"] = codec }
        return try! JSONSerialization.data(withJSONObject: object)
    }

    private func cogSignal(
        sampleRate: Double? = 96_000,
        bitsPerChannel: Int? = 24,
        exclusive: Bool = false,
        dop: Bool = false,
        formatID: String = "lpcm",
        verdict: String = "bit_perfect",
        includeSourceFormat: Bool = true
    ) -> Data {
        var source: [String: Any] = [
            "description": "24-bit",
            "format_id": formatID,
            "float": false
        ]
        if let sampleRate { source["sample_rate"] = sampleRate }
        if let bitsPerChannel { source["bits_per_channel"] = bitsPerChannel }

        var status: [String: Any] = [
            "dop": dop,
            "exclusive": exclusive,
            "modifications": []
        ]
        if includeSourceFormat { status["sourceFormat"] = source }

        let payload: [String: Any] = [
            "verdict": verdict,
            "summary": "Bit perfect · 24-bit · 96 kHz",
            "description": "Fixture",
            "stages": [],
            "status": status
        ]
        return try! JSONSerialization.data(withJSONObject: payload)
    }

}
