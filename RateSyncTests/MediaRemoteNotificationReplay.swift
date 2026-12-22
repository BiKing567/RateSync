// Standalone replay. From the repository root, run:
// test_dir=$(mktemp -d)
// adapter=build/SourcePackages/checkouts/mediaremote-adapter/Sources/MediaRemoteAdapter
// replay=RateSyncTests/MediaRemoteNotificationReplay.swift
// xcrun swiftc -swift-version 5 -module-cache-path "$test_dir/cache" -emit-module -emit-library -module-name MediaRemoteAdapter -D NOTIFICATION_ADAPTER_FAKE -emit-module-path "$test_dir/MediaRemoteAdapter.swiftmodule" "$adapter/TrackInfo.swift" "$replay" -o "$test_dir/libMediaRemoteAdapter.dylib"
// xcrun swiftc -swift-version 5 -module-cache-path "$test_dir/cache" -I "$test_dir" -L "$test_dir" -lMediaRemoteAdapter -Xlinker -rpath -Xlinker "$test_dir" Quality/MediaRemoteController.swift Quality/PlayerProfile.swift Quality/TrackEventIdentity.swift "$replay" -o "$test_dir/notification-replay"
// "$test_dir/notification-replay"
import Foundation

#if NOTIFICATION_ADAPTER_FAKE
public final class MediaController {
    public var onTrackInfoReceived: ((TrackInfo?) -> Void)?

    public init() {}

    public func startListening() { Self.listener = self }
    public func stopListening() {}
    public func getTrackInfo(_ onReceive: @escaping (TrackInfo?) -> Void) {
        Self.getTrackInfoCallCount += 1
        guard Self.getTrackInfoResponds else { return }
        onReceive(Self.nextTrackInfo?() ?? nil)
    }

    private static weak var listener: MediaController?
    public static var nextTrackInfo: (() -> TrackInfo?)?
    public static var getTrackInfoResponds = true
    public static var getTrackInfoCallCount = 0

    public static func emit(_ track: TrackInfo?) {
        guard let callback = listener?.onTrackInfoReceived else {
            fatalError("No adapter listener")
        }
        callback(track)
    }
}
#else
import MediaRemoteAdapter
import OSLog

private final class Mailbox<Value> {
    private let lock = NSLock()
    private let ready = DispatchSemaphore(value: 0)
    private var values: [Value] = []

    func put(_ value: Value) {
        lock.lock()
        values.append(value)
        lock.unlock()
        ready.signal()
    }

    func take() -> Value {
        guard ready.wait(timeout: .now() + 3) == .success else {
            fatalError("Timed out waiting for controller boundary callback")
        }
        lock.lock()
        defer { lock.unlock() }
        return values.removeFirst()
    }
}

enum RateSyncLog {
    static let switching = Logger(subsystem: "RateSync.NotificationReplay", category: "test")
}

enum MediaRemoteSampleRateProbe {
    fileprivate static let requests = Mailbox<(TrackInfo?) -> Void>()

    static func fetchNowPlayingInfo(includeArtwork: Bool, completion: @escaping (TrackInfo?) -> Void) {
        requests.put(completion)
    }
}

final class OutputDevices {
    fileprivate let events = Mailbox<String>()
    fileprivate var lastDeliveredArtwork: String?

    func clearNowPlayingTrack() { events.put("clear") }
    func evaluateMultiPlayerActivity() {}
    func externalPlaybackDidBecomeActive() {}

    func playerTrackInfoDidChange(_ track: TrackInfo, bundleIdentifier: String?, eventDate: Date?) {
        lastDeliveredArtwork = track.payload.artworkDataBase64
        events.put("\(bundleIdentifier ?? "?"):\(track.payload.title ?? "?"):\(String(describing: track.payload.isPlaying))")
    }
}

@main
enum MediaRemoteNotificationReplay {
    private static let spotify = PlayerProfile.spotify.bundleIdentifier
    private static let music = PlayerProfile.appleMusic.bundleIdentifier
    private static let netease = PlayerProfile.neteaseMusic.bundleIdentifier
    private static let bilibili = "com.bilibili.bilibiliPC"

    private static func track(
        _ title: String, _ bundle: String, _ pid: pid_t?, playing: Bool = true,
        artist: String? = nil, album: String? = nil, artwork: String? = nil
    ) -> TrackInfo {
        TrackInfo(payload: .init(
            title: title, artist: artist, album: album, isPlaying: playing,
            bundleIdentifier: bundle, artworkDataBase64: artwork, PID: pid
        ))
    }

    private static func notify(_ track: TrackInfo) -> (TrackInfo?) -> Void {
        MediaController.emit(track)
        return MediaRemoteSampleRateProbe.requests.take()
    }

    private static func expect(_ output: OutputDevices, _ expected: String) {
        let actual = output.events.take()
        precondition(actual == expected, "Expected \(expected), got \(actual)")
    }

    static func main() {
        let output = OutputDevices()
        let controller = MediaRemoteController(outputDevices: output)
        withExtendedLifetime(controller) {
            // The adapter can label a Bilibili title with Spotify's PID.
            notify(track("Bilibili video", spotify, 100))(track("Bilibili video", bilibili, 200))
            notify(track("Music song", music, 300))(track("Music song", music, 300))
            expect(output, "\(music):Music song:Optional(true)")
            print("PASS mixed notification cannot deliver Bilibili metadata as Spotify")

            // Only the bracketed snapshot supplies metadata and playback state.
            notify(track("Bilibili video", spotify, 100))(track("Spotify song", spotify, 100, playing: false))
            expect(output, "\(spotify):Spotify song:Optional(false)")
            print("PASS matching source delivers verified metadata and paused state")

            notify(track("Wrong process", spotify, 100))(track("Wrong process", spotify, 101))
            notify(track("Wrong bundle", spotify, 100))(track("Wrong bundle", bilibili, 100))
            notify(track("Unstable source", spotify, 100))(nil)
            MediaController.emit(track("Bilibili", bilibili, 200))
            MediaController.emit(track("Missing PID", spotify, nil))
            notify(track("Resumed", spotify, 100))(track("Resumed", spotify, 100))
            expect(output, "\(spotify):Resumed:Optional(true)")
            print("PASS wrong PID, wrong bundle, unavailable snapshot, unregistered source and missing PID are ignored; verified resume is delivered")

            let older = notify(track("Playing", spotify, 100))
            let paused = notify(track("Paused", spotify, 100, playing: false))
            paused(track("Paused", spotify, 100, playing: false))
            older(track("Playing", spotify, 100))
            notify(track("Next song", music, 300))(track("Next song", music, 300))
            expect(output, "\(spotify):Paused:Optional(false)")
            expect(output, "\(music):Next song:Optional(true)")
            print("PASS late same-source playing result cannot overwrite newer pause")

            let musicRead = notify(track("Music independent", music, 300))
            let spotifyRead = notify(track("Spotify independent", spotify, 100))
            spotifyRead(track("Spotify independent", spotify, 100))
            musicRead(track("Music independent", music, 300))
            expect(output, "\(spotify):Spotify independent:Optional(true)")
            expect(output, "\(music):Music independent:Optional(true)")
            print("PASS both registered sources reach the routing boundary when verified independently")

            let beforeClear = notify(track("Before clear", music, 300))
            MediaController.emit(nil)
            beforeClear(track("Before clear", music, 300))
            notify(track("After clear", music, 300))(track("After clear", music, 300))
            expect(output, "clear")
            expect(output, "\(music):After clear:Optional(true)")
            print("PASS clear invalidates pending reads and allows subsequent verified playback")
        }

        let directOutput = OutputDevices()
        let verifiedController = MediaRemoteController(
            outputDevices: directOutput,
            directTrackVerifier: { bundleID, expectedPID, completion in
                if bundleID == music && expectedPID == 300 {
                    completion(track("Direct Music First", music, 300))
                } else if bundleID == netease && expectedPID == 400 {
                    completion(track("NetEase Timeout", netease, 400, playing: true))
                } else {
                    completion(nil)
                }
            }
        )
        withExtendedLifetime(verifiedController) {
            notify(track("Bilibili video", spotify, 100))(track("Video on second output", bilibili, 200))
            notify(track("Direct Music First", music, 300))(track("Video on second output", bilibili, 200))
            expect(directOutput, "\(music):Direct Music First:Optional(true)")
            print("PASS direct player verification delivers first target track even when Bilibili owns global Now Playing")

            MediaController.nextTrackInfo = {
                track("NetEase Paused", netease, 400, playing: false, artist: "Artist", artwork: "NETEASE-ART")
            }
            notify(track("NetEase Paused", netease, 400, playing: false, artist: "Artist", artwork: "NETEASE-ART"))(nil)
            expect(directOutput, "\(netease):NetEase Paused:Optional(false)")
            guard directOutput.lastDeliveredArtwork == "NETEASE-ART" else {
                fatalError("Expected artwork via getTrackInfo fallback")
            }
            MediaController.nextTrackInfo = nil
            print("PASS getTrackInfo fallback delivers paused NetEase notification with artwork when in-process probe returns nil")

            MediaController.nextTrackInfo = {
                track("NetEase Verified", netease, 400, playing: true, artist: "Artist")
            }
            let malformedCallCount = MediaController.getTrackInfoCallCount
            notify(track("NetEase Verified", netease, 400, playing: true, artist: "Artist"))(
                track("   ", netease, 400, playing: true)
            )
            expect(directOutput, "\(netease):NetEase Verified:Optional(true)")
            guard MediaController.getTrackInfoCallCount == malformedCallCount + 1 else {
                fatalError("Malformed in-process snapshot must fall back to getTrackInfo")
            }
            MediaController.nextTrackInfo = nil
            print("PASS malformed/empty-title in-process snapshot falls back to getTrackInfo")

            let bilibiliCallCount = MediaController.getTrackInfoCallCount
            MediaController.nextTrackInfo = {
                track("Should Not Be Used", spotify, 100, playing: true)
            }
            notify(track("Direct Music First", music, 300))(
                track("Video on second output", bilibili, 200)
            )
            expect(directOutput, "\(music):Direct Music First:Optional(true)")
            guard MediaController.getTrackInfoCallCount == bilibiliCallCount else {
                fatalError("Valid mismatched in-process snapshot must skip getTrackInfo")
            }
            MediaController.nextTrackInfo = nil
            print("PASS valid mismatched Bilibili snapshot skips getTrackInfo and uses directTrackVerifier")

            let timeoutCallCount = MediaController.getTrackInfoCallCount
            MediaController.getTrackInfoResponds = false
            notify(track("NetEase Timeout", netease, 400, playing: true))(
                track("", netease, 400, playing: true)
            )
            expect(directOutput, "\(netease):NetEase Timeout:Optional(true)")
            guard MediaController.getTrackInfoCallCount == timeoutCallCount + 1 else {
                fatalError("Malformed in-process snapshot must call getTrackInfo once before timeout")
            }
            MediaController.getTrackInfoResponds = true
            MediaController.nextTrackInfo = {
                track("NetEase Recovered", netease, 400, playing: true)
            }
            notify(track("NetEase Recovered", netease, 400, playing: true))(
                track("", netease, 400, playing: true)
            )
            expect(directOutput, "\(netease):NetEase Recovered:Optional(true)")
            MediaController.nextTrackInfo = nil
            print("PASS getTrackInfo timeout does not wedge delivery and later requests succeed")
        }

        let artworkOutput = OutputDevices()
        let artworkController = MediaRemoteController(
            outputDevices: artworkOutput,
            directTrackVerifier: { bundleID, expectedPID, completion in
                if bundleID == music && expectedPID == 300 {
                    completion(track("Find Myself", music, 300, artist: "David Tao", album: ""))
                } else {
                    completion(nil)
                }
            }
        )
        withExtendedLifetime(artworkController) {
            notify(track("Find Myself", music, 300, artist: "David Tao", album: nil, artwork: "COVER-BASE64"))(nil)
            expect(artworkOutput, "\(music):Find Myself:Optional(true)")
            guard artworkOutput.lastDeliveredArtwork == "COVER-BASE64" else {
                fatalError("Expected notification artwork to be merged into directTrackVerifier snapshot")
            }
            print("PASS directTrackVerifier merges notification artwork across nil vs empty album field")
        }
    }
}
#endif
