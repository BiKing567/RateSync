import Foundation
import os

struct SharedAudioFormat: Equatable {
    let sampleRate: Float64
    let bitDepth: Int?
    let updatedAt: Date

    var sampleRateText: String {
        String(format: "%.1f kHz", sampleRate / 1_000)
    }

    var bitDepthText: String {
        bitDepth.map { "\($0) bit" } ?? "— bit"
    }
}

struct SharedNowPlayingTrack: Equatable {
    let title: String?
    let artist: String?
    let artworkDataBase64: String?
    let artworkData: Data?
    let updatedAt: Date

    init(
        title: String?,
        artist: String?,
        artworkDataBase64: String?,
        artworkData: Data? = nil,
        updatedAt: Date
    ) {
        self.title = title
        self.artist = artist
        self.artworkDataBase64 = artworkDataBase64
        self.artworkData = artworkData
        self.updatedAt = updatedAt
    }

    func matchesArtwork(base64: String?) -> Bool {
        guard let base64 else {
            return artworkData == nil && artworkDataBase64 == nil
        }
        if artworkDataBase64 == base64 {
            return true
        }
        guard let artworkData else { return false }
        return Data(base64Encoded: base64) == artworkData
    }

    var titleText: String {
        normalized(title, fallback: NSLocalizedString("Not Playing", comment: "Widget placeholder when no track is playing"))
    }

    var artistText: String {
        normalized(artist, fallback: NSLocalizedString("No Artist", comment: "Widget placeholder when artist is unavailable"))
    }

    private func normalized(_ value: String?, fallback: String) -> String {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return fallback
        }
        return value
    }
}

enum RateSyncWidgetConfiguration {
    static let widgetKind = "RateSyncAudioFormatWidget"
    static let launchRefreshDelays: [TimeInterval] = [0, 5, 15]
    static let widgetExecutableName = "RateSyncWidget"
    static let fallbackRefreshInterval: TimeInterval = 3
    static let maxArtworkDataBytes = 4 * 1024 * 1024
    static let maxArtworkBase64Length = ((maxArtworkDataBytes + 2) / 3) * 4
    private static let widgetBundleIdentifier = "com.biking.RateSync.Widget"

    struct WidgetState: Codable, Equatable {
        var sampleRate: Double?
        var bitDepth: Int?
        var formatUpdatedAt: Date?
        var title: String?
        var artist: String?
        var artworkDataBase64: String?
        var trackUpdatedAt: Date?
        var formatClearedAt: Date?
        var trackClearedAt: Date?

        init(
            sampleRate: Double? = nil,
            bitDepth: Int? = nil,
            formatUpdatedAt: Date? = nil,
            title: String? = nil,
            artist: String? = nil,
            artworkDataBase64: String? = nil,
            trackUpdatedAt: Date? = nil,
            formatClearedAt: Date? = nil,
            trackClearedAt: Date? = nil
        ) {
            self.sampleRate = sampleRate
            self.bitDepth = bitDepth
            self.formatUpdatedAt = formatUpdatedAt
            self.title = title
            self.artist = artist
            self.artworkDataBase64 = artworkDataBase64
            self.trackUpdatedAt = trackUpdatedAt
            self.formatClearedAt = formatClearedAt
            self.trackClearedAt = trackClearedAt
        }
    }

    private static let sampleRateKey = "widgetSampleRate"
    private static let bitDepthKey = "widgetBitDepth"
    private static let formatUpdatedAtKey = "widgetUpdatedAt"
    private static let titleKey = "nowPlaying.title"
    private static let artistKey = "nowPlaying.artist"
    private static let artworkKey = "nowPlaying.artworkDataBase64"
    private static let updatedAtKey = "nowPlaying.updatedAt"
    private static let formatClearedAtKey = "widgetFormatClearedAt"
    private static let trackClearedAtKey = "nowPlaying.clearedAt"
    private static let stateFileName = "ratesync-widget-state.plist"
    private static let artworkFileName = "ratesync-widget-artwork.bin"
    private static let legacyGroupIdentifier = "group.com.biking.RateSync"
    private static let logger = Logger(subsystem: "com.biking.RateSync", category: "widget-storage")
    private static let stateLock = NSRecursiveLock()
    private static let ioQueue = DispatchQueue(label: "com.biking.RateSync.widgetStorageIO", qos: .utility)
    private static var cachedState: WidgetState?
    private static var cachedArtworkData: Data?
    private static var cachedArtworkBase64: String?
    private static var pendingWriteGeneration: UInt64 = 0
    private static var lastWrittenArtworkData: Data?
    private static var hasRecordedArtworkWrite = false

    private static var isWidgetExtensionProcess: Bool {
        Bundle.main.bundleIdentifier == widgetBundleIdentifier
    }

    private static var realUserHomeURL: URL {
        if let pw = getpwuid(getuid()), let home = pw.pointee.pw_dir {
            let path = FileManager.default.string(withFileSystemRepresentation: home, length: Int(strlen(home)))
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    static var sharedApplicationSupportStateURL: URL {
        realUserHomeURL
            .appendingPathComponent("Library/Application Support/RateSync", isDirectory: true)
            .appendingPathComponent(stateFileName)
    }

    static var localWidgetStateURL: URL {
        let applicationSupportURL: URL
        if Bundle.main.bundleIdentifier == widgetBundleIdentifier,
           let extensionApplicationSupportURL = FileManager.default.urls(
               for: .applicationSupportDirectory,
               in: .userDomainMask
           ).first {
            applicationSupportURL = extensionApplicationSupportURL
        } else {
            applicationSupportURL = realUserHomeURL
                .appendingPathComponent(
                    "Library/Containers/\(widgetBundleIdentifier)/Data/Library/Application Support",
                    isDirectory: true
                )
        }
        return applicationSupportURL
            .appendingPathComponent("RateSync", isDirectory: true)
            .appendingPathComponent(stateFileName)
    }

    static func nextRefreshDate(after date: Date) -> Date {
        date.addingTimeInterval(fallbackRefreshInterval)
    }

    static func preferredAudioFormat(
        persisted: SharedAudioFormat?,
        live: SharedAudioFormat?
    ) -> SharedAudioFormat? {
        live ?? persisted
    }

    static func widgetAudioFormat(persisted: SharedAudioFormat?) -> SharedAudioFormat? {
        persisted
    }

    static func loadNowPlayingTrack() -> SharedNowPlayingTrack? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let state = loadStateLocked(), let updatedAt = state.trackUpdatedAt else {
            return nil
        }
        if let clearedAt = state.trackClearedAt, clearedAt >= updatedAt {
            return nil
        }
        let artworkData: Data?
        let artworkBase64: String?
        if isWidgetExtensionProcess {
            artworkBase64 = state.artworkDataBase64
            artworkData = artworkBase64.flatMap { Data(base64Encoded: $0) } ?? readArtworkDataFromDisk()
        } else {
            artworkData = cachedArtworkData
            artworkBase64 = state.artworkDataBase64 ?? cachedArtworkBase64
        }
        return SharedNowPlayingTrack(
            title: state.title,
            artist: state.artist,
            artworkDataBase64: artworkBase64,
            artworkData: artworkData,
            updatedAt: updatedAt
        )
    }

    static func loadAudioFormat() -> SharedAudioFormat? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let state = loadStateLocked(),
              let sampleRate = state.sampleRate,
              let updatedAt = state.formatUpdatedAt else {
            return nil
        }
        if let clearedAt = state.formatClearedAt, clearedAt >= updatedAt {
            return nil
        }
        return SharedAudioFormat(
            sampleRate: sampleRate,
            bitDepth: state.bitDepth,
            updatedAt: updatedAt
        )
    }

    static func migrateLegacyState() {
        guard !isWidgetExtensionProcess else { return }

        stateLock.lock()
        let existing = loadStateLocked()
        let legacyStates = legacyStateURLs.compactMap { readState(at: $0) }
        let legacyPreferenceStates = legacyPreferencesURLs
            .compactMap { loadLegacyValues(at: $0) }
            .compactMap { state(from: $0) }
        guard let state = mergeStates(
            ([existing] + legacyStates + legacyPreferenceStates).compactMap { $0 }
        ), state != existing else {
            stateLock.unlock()
            return
        }
        let artworkData = state.artworkDataBase64.flatMap { sanitizedArtworkData($0) }
        cachedArtworkBase64 = artworkData != nil ? state.artworkDataBase64 : nil
        cachedArtworkData = artworkData
        cachedState = state
        stateLock.unlock()

        persistState(state, artworkData: artworkData, asynchronous: false)
    }

    static func saveAudioFormat(sampleRate: Double, bitDepth: Int?, updatedAt: Date = Date()) {
        guard sampleRate.isFinite, sampleRate > 0 else {
            clearAudioFormat(clearedAt: updatedAt)
            return
        }
        stateLock.lock()
        var state = loadStateLocked() ?? WidgetState()
        state.sampleRate = sampleRate
        state.bitDepth = bitDepth
        state.formatUpdatedAt = updatedAt
        state.formatClearedAt = nil
        cachedState = state
        let artworkData = cachedArtworkData
        stateLock.unlock()

        persistState(state, artworkData: artworkData, asynchronous: true)
    }

    static func clearAudioFormat(clearedAt: Date = Date()) {
        stateLock.lock()
        var state = loadStateLocked() ?? WidgetState()
        state.sampleRate = nil
        state.bitDepth = nil
        state.formatUpdatedAt = nil
        state.formatClearedAt = clearedAt
        cachedState = state
        let artworkData = cachedArtworkData
        stateLock.unlock()

        persistState(state, artworkData: artworkData, asynchronous: true)
    }

    static func saveNowPlayingTrack(
        title: String?,
        artist: String?,
        artworkDataBase64: String?,
        updatedAt: Date = Date()
    ) {
        let artworkData = sanitizedArtworkData(artworkDataBase64)
        let sanitizedBase64 = artworkData != nil ? artworkDataBase64 : nil

        stateLock.lock()
        var state = loadStateLocked() ?? WidgetState()
        state.title = title
        state.artist = artist
        state.artworkDataBase64 = sanitizedBase64
        state.trackUpdatedAt = updatedAt
        state.trackClearedAt = nil
        cachedState = state
        cachedArtworkBase64 = sanitizedBase64
        cachedArtworkData = artworkData
        stateLock.unlock()

        persistState(state, artworkData: artworkData, asynchronous: true)
    }

    static func clearNowPlayingTrack(clearedAt: Date = Date()) {
        stateLock.lock()
        var state = loadStateLocked() ?? WidgetState()
        state.title = nil
        state.artist = nil
        state.artworkDataBase64 = nil
        state.trackUpdatedAt = nil
        state.trackClearedAt = clearedAt
        cachedState = state
        cachedArtworkBase64 = nil
        cachedArtworkData = nil
        stateLock.unlock()

        persistState(state, artworkData: nil, asynchronous: true)
    }

    static func sanitizedArtworkData(_ value: String?) -> Data? {
        guard let value,
              value.utf8.count <= maxArtworkBase64Length,
              let data = Data(base64Encoded: value),
              data.count <= maxArtworkDataBytes else {
            return nil
        }
        return data
    }

    static func sanitizedArtworkDataBase64(_ value: String?) -> String? {
        sanitizedArtworkData(value) != nil ? value : nil
    }

    private static var legacyGroupContainerURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers", isDirectory: true)
            .appendingPathComponent(legacyGroupIdentifier, isDirectory: true)
    }

    private static var legacyStateURLs: [URL] {
        [
            legacyGroupContainerURL
                .appendingPathComponent("Library/Application Support/RateSync", isDirectory: true)
                .appendingPathComponent(stateFileName),
        ]
    }

    private static var legacyPreferencesURLs: [URL] {
        [
            legacyGroupContainerURL
                .appendingPathComponent("Library/Preferences", isDirectory: true)
                .appendingPathComponent("\(legacyGroupIdentifier).plist"),
        ]
    }

    private static var stateURLs: [URL] {
        [sharedApplicationSupportStateURL, localWidgetStateURL]
    }

    static var stateStorageURLs: [URL] {
        stateURLs
    }

    private static func readState(at url: URL) -> WidgetState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? PropertyListDecoder().decode(WidgetState.self, from: data)
    }

    private static func loadLegacyValues(at url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              let propertyList = try? PropertyListSerialization.propertyList(
                  from: data,
                  options: [],
                  format: nil
              ) else { return nil }
        return propertyList as? [String: Any]
    }

    static func mergeStates(_ states: [WidgetState]) -> WidgetState? {
        guard !states.isEmpty else { return nil }

        // Format resolution: compare newest set vs newest cleared
        let newestFormatSet = states
            .filter { state in
                guard let sampleRate = state.sampleRate,
                      sampleRate.isFinite,
                      sampleRate > 0 else {
                    return false
                }
                return state.formatUpdatedAt != nil
            }
            .max {
                ($0.formatUpdatedAt ?? .distantPast) < ($1.formatUpdatedAt ?? .distantPast)
            }

        let newestFormatCleared = states
            .filter { $0.formatClearedAt != nil }
            .max {
                ($0.formatClearedAt ?? .distantPast) < ($1.formatClearedAt ?? .distantPast)
            }

        let isFormatCleared: Bool = {
            guard let clearedAt = newestFormatCleared?.formatClearedAt else { return false }
            let setAt = newestFormatSet?.formatUpdatedAt ?? .distantPast
            return clearedAt >= setAt
        }()

        let effectiveFormat = isFormatCleared ? nil : newestFormatSet
        let effectiveFormatClearedAt = isFormatCleared ? newestFormatCleared?.formatClearedAt : nil

        // Track resolution: compare newest set vs newest cleared
        let newestTrackSet = states
            .filter { $0.trackUpdatedAt != nil }
            .max {
                ($0.trackUpdatedAt ?? .distantPast) < ($1.trackUpdatedAt ?? .distantPast)
            }

        let newestTrackCleared = states
            .filter { $0.trackClearedAt != nil }
            .max {
                ($0.trackClearedAt ?? .distantPast) < ($1.trackClearedAt ?? .distantPast)
            }

        let isTrackCleared: Bool = {
            guard let clearedAt = newestTrackCleared?.trackClearedAt else { return false }
            let setAt = newestTrackSet?.trackUpdatedAt ?? .distantPast
            return clearedAt >= setAt
        }()

        let effectiveTrack = isTrackCleared ? nil : newestTrackSet
        let effectiveTrackClearedAt = isTrackCleared ? newestTrackCleared?.trackClearedAt : nil

        let merged = WidgetState(
            sampleRate: effectiveFormat?.sampleRate,
            bitDepth: effectiveFormat?.bitDepth,
            formatUpdatedAt: effectiveFormat?.formatUpdatedAt,
            title: effectiveTrack?.title,
            artist: effectiveTrack?.artist,
            artworkDataBase64: effectiveTrack?.artworkDataBase64,
            trackUpdatedAt: effectiveTrack?.trackUpdatedAt,
            formatClearedAt: effectiveFormatClearedAt,
            trackClearedAt: effectiveTrackClearedAt
        )
        return merged.formatUpdatedAt != nil || merged.trackUpdatedAt != nil ||
               merged.formatClearedAt != nil || merged.trackClearedAt != nil
            ? merged
            : nil
    }

    static func mergePersistedStates(
        fileStates: [WidgetState],
        sharedDefaultsState: WidgetState?
    ) -> WidgetState? {
        mergeStates(fileStates + [sharedDefaultsState].compactMap { $0 })
    }

    private static var artworkURLs: [URL] {
        stateURLs.map { $0.deletingLastPathComponent().appendingPathComponent(artworkFileName) }
    }

    private static func readArtworkDataFromDisk() -> Data? {
        for url in artworkURLs {
            if let data = try? Data(contentsOf: url), data.count <= maxArtworkDataBytes {
                return data
            }
        }
        return nil
    }

    private static func loadStateLocked() -> WidgetState? {
        if !isWidgetExtensionProcess, let cachedState {
            return cachedState
        }
        let fileStates = stateURLs.compactMap { readState(at: $0) }
        let merged = mergeStates(fileStates)
        if !isWidgetExtensionProcess {
            if cachedArtworkData == nil {
                if let inlineBase64 = merged?.artworkDataBase64,
                   let decoded = sanitizedArtworkData(inlineBase64) {
                    cachedArtworkBase64 = inlineBase64
                    cachedArtworkData = decoded
                } else {
                    cachedArtworkData = readArtworkDataFromDisk()
                }
            }
            cachedState = merged
        }
        return merged
    }

    private static func persistState(_ state: WidgetState, artworkData: Data?, asynchronous: Bool) {
        stateLock.lock()
        pendingWriteGeneration &+= 1
        let generation = pendingWriteGeneration
        stateLock.unlock()

        let writeBlock = {
            stateLock.lock()
            let isSuperseded = generation != pendingWriteGeneration
            let shouldUpdateArtwork = !hasRecordedArtworkWrite || lastWrittenArtworkData != artworkData
            if isSuperseded {
                stateLock.unlock()
                return
            }
            stateLock.unlock()

            var diskState = state
            diskState.artworkDataBase64 = nil
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            guard let data = try? encoder.encode(diskState) else {
                logger.error("Failed to encode widget state")
                return
            }
            for stateURL in stateURLs {
                do {
                    try FileManager.default.createDirectory(
                        at: stateURL.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try data.write(to: stateURL, options: .atomic)
                } catch {
                    logger.debug("Failed to write widget state to \(stateURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }

            if shouldUpdateArtwork {
                for artworkURL in artworkURLs {
                    do {
                        if let artworkData {
                            try FileManager.default.createDirectory(
                                at: artworkURL.deletingLastPathComponent(),
                                withIntermediateDirectories: true
                            )
                            try artworkData.write(to: artworkURL, options: .atomic)
                        } else if FileManager.default.fileExists(atPath: artworkURL.path) {
                            try FileManager.default.removeItem(at: artworkURL)
                        }
                    } catch {
                        logger.debug("Failed to update widget artwork at \(artworkURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    }
                }
                stateLock.lock()
                lastWrittenArtworkData = artworkData
                hasRecordedArtworkWrite = true
                stateLock.unlock()
            }
        }

        if asynchronous {
            ioQueue.async(execute: writeBlock)
        } else {
            ioQueue.sync(execute: writeBlock)
        }
    }

    private static func state(from values: [String: Any]) -> WidgetState? {
        let state = WidgetState(
            sampleRate: (values[sampleRateKey] as? NSNumber)?.doubleValue,
            bitDepth: (values[bitDepthKey] as? NSNumber)?.intValue,
            formatUpdatedAt: values[formatUpdatedAtKey] as? Date,
            title: values[titleKey] as? String,
            artist: values[artistKey] as? String,
            artworkDataBase64: sanitizedArtworkDataBase64(values[artworkKey] as? String),
            trackUpdatedAt: values[updatedAtKey] as? Date,
            formatClearedAt: values[formatClearedAtKey] as? Date,
            trackClearedAt: values[trackClearedAtKey] as? Date
        )
        guard state.formatUpdatedAt != nil || state.trackUpdatedAt != nil ||
              state.formatClearedAt != nil || state.trackClearedAt != nil else {
            return nil
        }
        return state
    }

}
