import Foundation
import os

struct SharedAudioFormat: Equatable {
    let sampleRate: Float64
    let bitDepth: Int?
    let updatedAt: Date

    var sampleRateText: String { String(format: "%.1f kHz", sampleRate / 1_000) }
    var bitDepthText: String { bitDepth.map { "\($0) bit" } ?? "— bit" }
}

struct SharedNowPlayingTrack: Equatable {
    let title: String?
    let artist: String?
    let album: String?
    let artworkDataBase64: String?
    let artworkData: Data?
    let updatedAt: Date

    init(
        title: String?,
        artist: String?,
        album: String? = nil,
        artworkDataBase64: String?,
        artworkData: Data? = nil,
        updatedAt: Date
    ) {
        self.title = title
        self.artist = artist
        self.album = album
        self.artworkDataBase64 = artworkDataBase64
        self.artworkData = artworkData
        self.updatedAt = updatedAt
    }

    func matchesArtwork(base64: String?) -> Bool {
        guard let base64 else { return artworkData == nil && artworkDataBase64 == nil }
        if artworkDataBase64 == base64 { return true }
        return artworkData.map { Data(base64Encoded: base64) == $0 } ?? false
    }

    var titleText: String {
        normalized(title, fallback: NSLocalizedString("Not Playing", comment: "Widget placeholder when no track is playing"))
    }

    var artistText: String {
        normalized(artist, fallback: NSLocalizedString("No Artist", comment: "Widget placeholder when artist is unavailable"))
    }

    private func normalized(_ value: String?, fallback: String) -> String {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return fallback }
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
        var sampleRate: Double? = nil
        var bitDepth: Int? = nil
        var formatUpdatedAt: Date? = nil
        var title: String? = nil
        var artist: String? = nil
        var album: String? = nil
        var artworkDataBase64: String? = nil
        var trackUpdatedAt: Date? = nil
        var formatClearedAt: Date? = nil
        var trackClearedAt: Date? = nil

        fileprivate var hasAnyTimestamp: Bool {
            formatUpdatedAt != nil || trackUpdatedAt != nil || formatClearedAt != nil || trackClearedAt != nil
        }
    }

    private static let sampleRateKey = "widgetSampleRate"
    private static let bitDepthKey = "widgetBitDepth"
    private static let formatUpdatedAtKey = "widgetUpdatedAt"
    private static let titleKey = "nowPlaying.title"
    private static let artistKey = "nowPlaying.artist"
    private static let albumKey = "nowPlaying.album"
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
        let applicationSupportURL: URL = if isWidgetExtensionProcess,
           let extensionURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            extensionURL
        } else {
            realUserHomeURL.appendingPathComponent(
                "Library/Containers/\(widgetBundleIdentifier)/Data/Library/Application Support",
                isDirectory: true
            )
        }
        return applicationSupportURL.appendingPathComponent("RateSync", isDirectory: true).appendingPathComponent(stateFileName)
    }

    static func nextRefreshDate(after date: Date) -> Date { date.addingTimeInterval(fallbackRefreshInterval) }
    static func preferredAudioFormat(persisted: SharedAudioFormat?, live: SharedAudioFormat?) -> SharedAudioFormat? { live ?? persisted }
    static func widgetAudioFormat(persisted: SharedAudioFormat?) -> SharedAudioFormat? { persisted }

    static func loadNowPlayingTrack() -> SharedNowPlayingTrack? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let state = loadStateLocked(), let updatedAt = state.trackUpdatedAt else { return nil }
        if let clearedAt = state.trackClearedAt, clearedAt >= updatedAt { return nil }

        let artworkBase64: String?
        let artworkData: Data?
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
            album: state.album,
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
              let updatedAt = state.formatUpdatedAt else { return nil }
        if let clearedAt = state.formatClearedAt, clearedAt >= updatedAt { return nil }
        return SharedAudioFormat(sampleRate: sampleRate, bitDepth: state.bitDepth, updatedAt: updatedAt)
    }

    static func migrateLegacyState() {
        guard !isWidgetExtensionProcess else { return }

        stateLock.lock()
        let existing = loadStateLocked()
        let legacyStates = legacyStateURLs.compactMap { readState(at: $0) }
        let legacyPreferenceStates = legacyPreferencesURLs.compactMap { loadLegacyValues(at: $0) }.compactMap { state(from: $0) }
        guard let state = mergeStates(([existing] + legacyStates + legacyPreferenceStates).compactMap { $0 }),
              state != existing else {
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
        updateState {
            $0.sampleRate = sampleRate
            $0.bitDepth = bitDepth
            $0.formatUpdatedAt = updatedAt
            $0.formatClearedAt = nil
        }
    }

    static func clearAudioFormat(clearedAt: Date = Date()) {
        updateState {
            $0.sampleRate = nil
            $0.bitDepth = nil
            $0.formatUpdatedAt = nil
            $0.formatClearedAt = clearedAt
        }
    }

    static func saveNowPlayingTrack(
        title: String?,
        artist: String?,
        album: String? = nil,
        artworkDataBase64: String?,
        updatedAt: Date = Date()
    ) {
        let artworkData = sanitizedArtworkData(artworkDataBase64)
        let sanitizedBase64 = artworkData != nil ? artworkDataBase64 : nil
        updateState(artworkDataOverride: (artworkData, sanitizedBase64)) {
            $0.title = title
            $0.artist = artist
            $0.album = album
            $0.artworkDataBase64 = sanitizedBase64
            $0.trackUpdatedAt = updatedAt
            $0.trackClearedAt = nil
        }
    }

    static func clearNowPlayingTrack(clearedAt: Date = Date()) {
        updateState(artworkDataOverride: (nil, nil)) {
            $0.title = nil
            $0.artist = nil
            $0.album = nil
            $0.artworkDataBase64 = nil
            $0.trackUpdatedAt = nil
            $0.trackClearedAt = clearedAt
        }
    }

    static func normalizedMetadataField(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    static func resolvedTrackUpdate(
        existing: SharedNowPlayingTrack?,
        incomingTitle: String?,
        incomingArtist: String?,
        incomingAlbum: String? = nil,
        incomingArtworkBase64: String?,
        force: Bool
    ) -> (shouldPersist: Bool, artworkBase64: String?) {
        let artwork = sanitizedArtworkDataBase64(incomingArtworkBase64)
        let existingAlbum = normalizedMetadataField(existing?.album)
        let normalizedIncomingAlbum = normalizedMetadataField(incomingAlbum)
        let albumsConflict = existingAlbum != nil
            && normalizedIncomingAlbum != nil
            && existingAlbum != normalizedIncomingAlbum
        let sameTitleAndArtist = existing != nil
            && normalizedMetadataField(existing?.title) == normalizedMetadataField(incomingTitle)
            && normalizedMetadataField(existing?.artist) == normalizedMetadataField(incomingArtist)
            && !albumsConflict
        if sameTitleAndArtist, artwork == nil {
            guard force else { return (false, nil) }
            let preserved = sanitizedArtworkDataBase64(existing?.artworkDataBase64)
                ?? existing?.artworkData?.base64EncodedString()
            return (true, preserved)
        }
        let changed = !sameTitleAndArtist
            || !(existing?.matchesArtwork(base64: artwork) ?? (artwork == nil))
        return (force || changed, artwork)
    }

    static func sanitizedArtworkData(_ value: String?) -> Data? {
        guard let value,
              value.utf8.count <= maxArtworkBase64Length,
              let data = Data(base64Encoded: value),
              data.count <= maxArtworkDataBytes else { return nil }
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
        [legacyGroupContainerURL.appendingPathComponent("Library/Application Support/RateSync", isDirectory: true).appendingPathComponent(stateFileName)]
    }

    private static var legacyPreferencesURLs: [URL] {
        [legacyGroupContainerURL.appendingPathComponent("Library/Preferences", isDirectory: true).appendingPathComponent("\(legacyGroupIdentifier).plist")]
    }

    private static var stateURLs: [URL] { [sharedApplicationSupportStateURL, localWidgetStateURL] }
    static var stateStorageURLs: [URL] { stateURLs }

    private static func updateState(
        artworkDataOverride: (data: Data?, base64: String?)? = nil,
        mutate: (inout WidgetState) -> Void
    ) {
        stateLock.lock()
        var state = loadStateLocked() ?? WidgetState()
        mutate(&state)
        cachedState = state
        if let artworkDataOverride {
            cachedArtworkData = artworkDataOverride.data
            cachedArtworkBase64 = artworkDataOverride.base64
        }
        let artworkData = cachedArtworkData
        stateLock.unlock()

        persistState(state, artworkData: artworkData, asynchronous: true)
    }

    private static func readState(at url: URL) -> WidgetState? {
        (try? Data(contentsOf: url)).flatMap { try? PropertyListDecoder().decode(WidgetState.self, from: $0) }
    }

    private static func loadLegacyValues(at url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              let propertyList = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) else { return nil }
        return propertyList as? [String: Any]
    }

    static func mergeStates(_ states: [WidgetState]) -> WidgetState? {
        guard !states.isEmpty else { return nil }

        let (effectiveFormat, effectiveFormatClearedAt) = resolveLatest(
            in: states,
            setDate: \.formatUpdatedAt,
            clearedDate: \.formatClearedAt,
            isValidSet: { $0.sampleRate.map { $0.isFinite && $0 > 0 } ?? false }
        )
        let (effectiveTrack, effectiveTrackClearedAt) = resolveLatest(
            in: states,
            setDate: \.trackUpdatedAt,
            clearedDate: \.trackClearedAt
        )

        let merged = WidgetState(
            sampleRate: effectiveFormat?.sampleRate,
            bitDepth: effectiveFormat?.bitDepth,
            formatUpdatedAt: effectiveFormat?.formatUpdatedAt,
            title: effectiveTrack?.title,
            artist: effectiveTrack?.artist,
            album: effectiveTrack?.album,
            artworkDataBase64: effectiveTrack?.artworkDataBase64,
            trackUpdatedAt: effectiveTrack?.trackUpdatedAt,
            formatClearedAt: effectiveFormatClearedAt,
            trackClearedAt: effectiveTrackClearedAt
        )
        return merged.hasAnyTimestamp ? merged : nil
    }

    private static func resolveLatest(
        in states: [WidgetState],
        setDate: (WidgetState) -> Date?,
        clearedDate: (WidgetState) -> Date?,
        isValidSet: (WidgetState) -> Bool = { _ in true }
    ) -> (active: WidgetState?, clearedAt: Date?) {
        let newestSet = states
            .filter { setDate($0) != nil && isValidSet($0) }
            .max { (setDate($0) ?? .distantPast) < (setDate($1) ?? .distantPast) }
        if let clearedAt = states.compactMap(clearedDate).max(),
           clearedAt >= (newestSet.flatMap(setDate) ?? .distantPast) {
            return (nil, clearedAt)
        }
        return (newestSet, nil)
    }

    static func mergePersistedStates(fileStates: [WidgetState], sharedDefaultsState: WidgetState?) -> WidgetState? {
        mergeStates(fileStates + [sharedDefaultsState].compactMap { $0 })
    }

    private static var artworkURLs: [URL] {
        stateURLs.map { $0.deletingLastPathComponent().appendingPathComponent(artworkFileName) }
    }

    private static func readArtworkDataFromDisk() -> Data? {
        for url in artworkURLs {
            if let data = try? Data(contentsOf: url), data.count <= maxArtworkDataBytes { return data }
        }
        return nil
    }

    private static func loadStateLocked() -> WidgetState? {
        if !isWidgetExtensionProcess, let cachedState { return cachedState }
        let merged = mergeStates(stateURLs.compactMap { readState(at: $0) })
        if !isWidgetExtensionProcess {
            if cachedArtworkData == nil {
                if let inlineBase64 = merged?.artworkDataBase64, let decoded = sanitizedArtworkData(inlineBase64) {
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

    private static func writeAtomically(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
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
            stateLock.unlock()
            guard !isSuperseded else { return }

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
                    try writeAtomically(data, to: stateURL)
                } catch {
                    logger.debug("Failed to write widget state to \(stateURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }

            if shouldUpdateArtwork {
                for artworkURL in artworkURLs {
                    do {
                        if let artworkData {
                            try writeAtomically(artworkData, to: artworkURL)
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
            album: values[albumKey] as? String,
            artworkDataBase64: sanitizedArtworkDataBase64(values[artworkKey] as? String),
            trackUpdatedAt: values[updatedAtKey] as? Date,
            formatClearedAt: values[formatClearedAtKey] as? Date,
            trackClearedAt: values[trackClearedAtKey] as? Date
        )
        return state.hasAnyTimestamp ? state : nil
    }
}
