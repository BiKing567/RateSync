import CryptoKit
import Foundation

struct TrackEventIdentity: Equatable {
    struct ArtworkDigest: Equatable {
        let utf8Count: Int
        let sha256: SHA256.Digest

        init(_ base64: String) {
            var hasher = SHA256()
            var count = 0
            let contiguous = base64.utf8.withContiguousStorageIfAvailable { buffer -> Int in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(buffer))
                return buffer.count
            }
            if let contiguous {
                count = contiguous
            } else {
                var scratch = [UInt8]()
                scratch.reserveCapacity(4096)
                for byte in base64.utf8 {
                    scratch.append(byte)
                    count += 1
                    if scratch.count == 4096 {
                        scratch.withUnsafeBytes { hasher.update(bufferPointer: $0) }
                        scratch.removeAll(keepingCapacity: true)
                    }
                }
                if !scratch.isEmpty {
                    scratch.withUnsafeBytes { hasher.update(bufferPointer: $0) }
                }
            }
            self.utf8Count = count
            self.sha256 = hasher.finalize()
        }
    }

    let title: String?
    let artist: String?
    let album: String?
    let artworkDigest: ArtworkDigest?
    let bundleIdentifier: String?
    let processID: Int?
    let timestampEpochMicros: Double?
    let isPlaying: Bool?

    private static let duplicateWindow: TimeInterval = 0.5

    init(
        title: String?,
        artist: String?,
        album: String?,
        artworkDataBase64: String?,
        bundleIdentifier: String?,
        processID: Int?,
        timestampEpochMicros: Double?,
        isPlaying: Bool? = nil
    ) {
        self.title = title
        self.artist = artist
        self.album = album
        self.artworkDigest = artworkDataBase64.map(ArtworkDigest.init)
        self.bundleIdentifier = bundleIdentifier
        self.processID = processID
        self.timestampEpochMicros = timestampEpochMicros
        self.isPlaying = isPlaying
    }

    static func shouldSuppressDuplicate(
        previous: TrackEventIdentity?,
        current: TrackEventIdentity,
        lastDeliveredAt: Date?,
        now: Date
    ) -> Bool {
        guard let previous,
              previous.title == current.title,
              previous.artist == current.artist,
              previous.album == current.album,
              previous.artworkDigest == current.artworkDigest,
              previous.bundleIdentifier == current.bundleIdentifier,
              previous.processID == current.processID,
              previous.isPlaying == current.isPlaying else {
            return false
        }

        if let previousTimestamp = previous.timestampEpochMicros,
           let currentTimestamp = current.timestampEpochMicros {
            return previousTimestamp == currentTimestamp
        }

        guard let lastDeliveredAt else { return true }
        return now.timeIntervalSince(lastDeliveredAt) <= duplicateWindow
    }
}
