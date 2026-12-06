//
//  AppleMusicService.swift
//  RateSync
//

import ApplicationServices
import AppKit
import OSLog

/// Encapsulates Apple Music's AppleScript and UI-automation integration.
final class AppleMusicService {
    struct PlaybackState: Equatable {
        let isPlaying: Bool
        let sampleRate: Double?
        let trackIdentifier: String?
        let title: String?
        let artist: String?
        let album: String?

        init(
            isPlaying: Bool, sampleRate: Double?, trackIdentifier: String? = nil,
            title: String? = nil, artist: String? = nil, album: String? = nil
        ) {
            self.isPlaying = isPlaying
            self.sampleRate = sampleRate
            self.trackIdentifier = trackIdentifier
            self.title = title
            self.artist = artist
            self.album = album
        }
    }

    typealias PlaybackStateReadResult = AppleMusicPlaybackStateReadResult

    private static let playbackCacheTTL: TimeInterval = 0.25
    private static let genrePresetGroups: [(preset: String, genres: [String])] = [
        ("摇滚乐", ["摇滚", "摇滚乐", "rock", "alternative", "punk", "metal", "hard rock", "j-rock", "jrock", "日语摇滚", "日本摇滚"]),
        ("流行乐", ["流行", "流行乐", "pop", "mandopop", "c-pop", "k-pop", "cpop", "kpop", "synthpop",
                  "j-pop", "jpop", "japanese pop", "japanese", "日语流行", "日本流行", "日语", "日本",
                  "anime", "动漫", "动画", "j-pop/anime", "city pop"]),
        ("古典", ["古典", "classical", "opera", "orchestra", "chamber", "symphony"]),
        ("爵士乐", ["爵士", "爵士乐", "jazz", "swing", "blues", "bebop"]),
        ("嘻哈音乐", ["嘻哈", "嘻哈音乐", "说唱", "rap", "hip hop", "hip-hop", "hiphop", "trap", "grime"]),
        ("电子乐", ["电子", "电子乐", "electronic", "edm", "techno", "house", "trance", "dubstep", "ambient", "chillout"]),
        ("舞曲", ["舞曲", "dance", "disco", "club"]),
        ("原声", ["民谣", "原声", "acoustic", "folk", "country", "indie folk", "民乐"]),
        ("R&B", ["r&b", "rnb", "soul", "funk", "neo soul"]),
        ("钢琴曲", ["钢琴", "piano", "instrumental", "new age", "solo piano", "纯音乐", "轻音乐"]),
        ("诵读音乐", ["诵读", "spoken word", "audiobook", "podcast", "有声书", "播客"]),
        ("拉丁音乐", ["拉丁", "latin", "salsa", "reggaeton", "bossa nova"]),
        ("平缓", ["休闲", "lounge", "easy listening", "chill", "lo-fi", "lofi", "氛围", "演歌", "enka"]),
    ]
    private static let genreToPreset: [String: String] = Dictionary(
        uniqueKeysWithValues: genrePresetGroups.flatMap { group in group.genres.map { ($0, group.preset) } }
    )
    private static let allowedPresets = Set(genrePresetGroups.map(\.preset))

    private static let playbackStateScriptSource = """
    if application "Music" is not running then return "not playing"
    tell application "Music"
        if player state is playing then
            set sep to character id 31
            set idBefore to ""
            try
                set rawBefore to persistent ID of current track
                if rawBefore is not missing value then set idBefore to (rawBefore as string)
            end try
            set rateText to "missing value"
            try
                set currentRate to sample rate of current track
                if currentRate is not missing value then set rateText to (currentRate as string)
            end try
            set trackName to ""
            try
                set rawName to name of current track
                if rawName is not missing value then set trackName to (rawName as string)
            end try
            set trackArtist to ""
            try
                set rawArtist to artist of current track
                if rawArtist is not missing value then set trackArtist to (rawArtist as string)
            end try
            set trackAlbum to ""
            try
                set rawAlbum to album of current track
                if rawAlbum is not missing value then set trackAlbum to (rawAlbum as string)
            end try
            set idAfter to ""
            try
                set rawAfter to persistent ID of current track
                if rawAfter is not missing value then set idAfter to (rawAfter as string)
            end try
            if idBefore is not idAfter then return "changing"
            return "playing" & sep & rateText & sep & idBefore & sep & trackName & sep & trackArtist & sep & trackAlbum
        end if
        return "not playing"
    end tell
    """
    private static let currentGenreScriptSource = """
    if application "Music" is not running then return ""
    tell application "Music"
        if player state is playing then
            return (genre of current track)
        end if
        return ""
    end tell
    """

    private var lastAppliedEQPreset: String?
    private let eqLock = NSLock()
    private let scriptCacheLock = NSLock()
    private var compiledScripts: [String: NSAppleScript] = [:]
    private var scriptExecutionLocks: [String: NSLock] = [:]
    private let playbackQueue = DispatchQueue(label: "AppleMusicService.playback", qos: .userInitiated)
    private var cachedPlaybackState: (result: PlaybackStateReadResult, date: Date)?

    var isRunning: Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: PlayerProfile.appleMusic.bundleIdentifier).isEmpty == false
    }

    func fetchPlaybackState(allowCached: Bool = true, completion: @escaping (PlaybackState?) -> Void) {
        playbackQueue.async { [weak self] in
            guard let self else { return }
            completion(Self.playbackState(from: self.playbackStateReadResult(allowCached: allowCached)))
        }
    }

    func fetchCurrentTrackState(completion: @escaping (AppleMusicSampleRateQueryResult, PlaybackState?) -> Void) {
        playbackQueue.async { [weak self] in
            guard let self else { return }
            let readResult = self.playbackStateReadResult()
            completion(Self.sampleRateQueryResult(from: readResult), Self.playbackState(from: readResult))
        }
    }

    /// Queue ordering makes invalidation precede any request enqueued after a track change.
    func invalidatePlaybackStateCache() {
        playbackQueue.async { [weak self] in
            self?.cachedPlaybackState = nil
        }
    }

    private static func playbackState(from result: PlaybackStateReadResult) -> PlaybackState? {
        switch result {
        case .playing(let rate, let trackID, let title, let artist, let album):
            PlaybackState(isPlaying: true, sampleRate: rate, trackIdentifier: trackID, title: title, artist: artist, album: album)
        case .notPlaying:
            PlaybackState(isPlaying: false, sampleRate: nil)
        case .unavailable:
            nil
        }
    }

    private static func sampleRateQueryResult(from result: PlaybackStateReadResult) -> AppleMusicSampleRateQueryResult {
        switch result {
        case .playing(let sampleRate, _, _, _, _): sampleRate.map { .sampleRate($0) } ?? .missingValue
        case .notPlaying: .notPlaying
        case .unavailable: .unavailable
        }
    }

    private func playbackStateReadResult(allowCached: Bool = true) -> PlaybackStateReadResult {
        if allowCached, let cachedPlaybackState,
           Date().timeIntervalSince(cachedPlaybackState.date) < Self.playbackCacheTTL {
            return cachedPlaybackState.result
        }
        let result = readPlaybackState()
        cachedPlaybackState = (result, Date())
        return result
    }

    private func readPlaybackState() -> PlaybackStateReadResult {
        guard isRunning else { return .notPlaying }
        guard let output = execute(Self.playbackStateScriptSource, logPrefix: "[AM state]") else { return .unavailable }
        return Self.parsePlaybackStateOutput(output)
    }

    static func parsePlaybackStateOutput(_ output: String) -> PlaybackStateReadResult {
        let parsed = PlayerAppleScriptOutputParser.parseAppleMusicPlaybackState(output)
        if case .unavailable = parsed {
            RateSyncLog.switching.info("[AM state] unavailable: invalid sample rate result")
        }
        return parsed
    }

    func applyEQIfNeeded(isEnabled: Bool, isCurrentSource: Bool) {
        guard isEnabled else { RateSyncLog.switching.info("[EQ] skipped: switch off"); return }
        guard isCurrentSource else { RateSyncLog.switching.info("[EQ] skipped: source is not Apple Music"); return }
        guard isRunning else { RateSyncLog.switching.info("[EQ] skipped: Music is not running"); return }
        guard let genre = currentGenre() else { RateSyncLog.switching.info("[EQ] skipped: no genre"); return }
        guard let preset = Self.eqPreset(forGenre: genre) else {
            RateSyncLog.switching.info("[EQ] skipped: genre \(genre, privacy: .public) maps to no preset")
            return
        }

        let unchanged = eqLock.withLock {
            if preset == lastAppliedEQPreset { return true }
            lastAppliedEQPreset = preset
            return false
        }
        guard !unchanged else {
            RateSyncLog.switching.info("[EQ] skipped: preset \(preset, privacy: .public) already applied")
            return
        }
        RateSyncLog.switching.info("[EQ] genre \(genre, privacy: .public) -> preset \(preset, privacy: .public)")
        DispatchQueue.global(qos: .userInitiated).async { [self] in setEQ(preset) }
    }

    /// Maps a genre to a hardcoded, localized Apple Music EQ preset.
    static func eqPreset(forGenre genre: String?) -> String? {
        guard let normalized = genre?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else { return nil }
        return genreToPreset[normalized]
    }

    private func currentGenre() -> String? {
        guard isRunning else { return nil }
        guard let output = execute(Self.currentGenreScriptSource, logPrefix: "[AM genre]"),
              !output.isEmpty, output != "missing value" else { return nil }
        return output
    }

    private func setEQ(_ preset: String) {
        guard Self.allowedPresets.contains(preset) else {
            RateSyncLog.switching.error("[EQ] rejected non-allowlisted preset \(preset, privacy: .public)")
            return
        }
        guard isRunning else { return }
        RateSyncLog.switching.info("[EQ] accessibility trusted: \(AXIsProcessTrusted(), privacy: .public)")
        let previousFrontmost = NSWorkspace.shared.frontmostApplication
        let script = """
        if application "Music" is not running then return
        tell application "Music" to activate
        delay 0.3
        tell application "System Events"
            tell process "Music"
                try
                    click menu item "均衡器" of menu 1 of menu bar item "窗口" of menu bar 1
                on error
                    click menu item "Equalizer" of menu 1 of menu bar item "Window" of menu bar 1
                end try
                delay 0.4
                set eqWin to (first window whose name contains "均衡器" or name contains "Equalizer")
                click pop up button 1 of eqWin
                delay 0.3
                click menu item "\(preset)" of menu 1 of pop up button 1 of eqWin
                delay 0.2
                if (value of checkbox 1 of eqWin) is 0 then
                    click checkbox 1 of eqWin
                end if
                try
                    click menu item "均衡器" of menu 1 of menu bar item "窗口" of menu bar 1
                on error
                    click menu item "Equalizer" of menu 1 of menu bar item "Window" of menu bar 1
                end try
            end tell
        end tell
        """
        var error: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&error)
        if let error {
            RateSyncLog.switching.info("[EQ] failed: \(String(describing: error), privacy: .public)")
        }
        if let previousFrontmost {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { previousFrontmost.activate() }
        }
    }

    private func execute(_ source: String, logPrefix: String) -> String? {
        let executionLock = scriptCacheLock.withLock {
            if let existing = scriptExecutionLocks[source] { return existing }
            let lock = NSLock()
            scriptExecutionLocks[source] = lock
            return lock
        }

        return executionLock.withLock {
            let appleScript: NSAppleScript
            if let cached = scriptCacheLock.withLock({ compiledScripts[source] }) {
                appleScript = cached
            } else {
                guard let compiled = NSAppleScript(source: source) else { return nil }
                var compileError: NSDictionary?
                guard compiled.compileAndReturnError(&compileError) else {
                    if let compileError {
                        RateSyncLog.switching.info("\(logPrefix) compile error: \(String(describing: compileError), privacy: .public)")
                    }
                    return nil
                }
                scriptCacheLock.withLock { compiledScripts[source] = compiled }
                appleScript = compiled
            }
            var error: NSDictionary?
            let output = appleScript.executeAndReturnError(&error).stringValue
            if let error {
                _ = scriptCacheLock.withLock { compiledScripts.removeValue(forKey: source) }
                RateSyncLog.switching.info("\(logPrefix) error: \(String(describing: error), privacy: .public)")
            }
            return output
        }
    }
}
