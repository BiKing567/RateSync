//
//  TrackFormatCache.swift
//  Quality
//
//  Bounded FIFO cache storing per-track locked formats and confirmed device matches.
//

import Foundation

struct TrackFormatCache<Track: Hashable> {
    struct LockedFormat: Equatable {
        let sampleRate: Float64
        let bitDepth: Int?
        let deviceUID: String?
    }

    struct Entry: Equatable {
        var locked: LockedFormat?
        var confirmedMatch: SteadyStatePollingPolicy.ConfirmedDeviceMatch?
    }

    static var defaultMaxEntries: Int { 200 }

    private(set) var entries: [Track: Entry] = [:]
    private var order: [Track] = []
    let maxEntries: Int

    init(maxEntries: Int = Self.defaultMaxEntries) {
        self.maxEntries = max(1, maxEntries)
    }

    func lockedFormat(for track: Track) -> LockedFormat? { entries[track]?.locked }
    func confirmedMatch(for track: Track) -> SteadyStatePollingPolicy.ConfirmedDeviceMatch? { entries[track]?.confirmedMatch }

    func hasConfirmedFormat(for track: Track) -> Bool {
        guard let entry = entries[track] else { return false }
        return entry.locked != nil || entry.confirmedMatch != nil
    }

    func isTrackLocked(_ track: Track, deviceRate: Float64?, deviceUID: String?) -> Bool {
        guard let locked = entries[track]?.locked, deviceRate == locked.sampleRate else { return false }
        if let lockedUID = locked.deviceUID, let deviceUID, lockedUID != deviceUID { return false }
        return true
    }

    func isDeviceMatched(
        _ track: Track, deviceUID: String?, sampleRate: Float64?, bitDepth: Int?, enableBitDepthDetection: Bool
    ) -> Bool {
        let entry = entries[track]
        return SteadyStatePollingPolicy.isDeviceMatched(
            lockedSampleRate: entry?.locked?.sampleRate,
            lockedBitDepth: entry?.locked?.bitDepth,
            lockedDeviceUID: entry?.locked?.deviceUID,
            confirmedMatch: entry?.confirmedMatch,
            currentDeviceUID: deviceUID,
            currentDeviceSampleRate: sampleRate,
            currentDeviceBitDepth: bitDepth,
            enableBitDepthDetection: enableBitDepthDetection
        )
    }

    mutating func recordLockedResult(
        _ track: Track, deviceUID: String?, sampleRate: Float64, bitDepth: Int?,
        sourceSampleRate: Float64?, protecting currentTrack: Track?
    ) {
        upsert(track, protecting: currentTrack) { entry in
            entry.locked = LockedFormat(sampleRate: sampleRate, bitDepth: bitDepth, deviceUID: deviceUID)
            entry.confirmedMatch = SteadyStatePollingPolicy.ConfirmedDeviceMatch(
                deviceUID: deviceUID, sampleRate: sampleRate, bitDepth: bitDepth,
                sourceSampleRate: sourceSampleRate ?? sampleRate
            )
        }
    }

    mutating func recordConfirmedMatch(
        _ track: Track, deviceUID: String?, sampleRate: Float64, bitDepth: Int?,
        sourceSampleRate: Float64?, protecting currentTrack: Track?
    ) {
        upsert(track, protecting: currentTrack) { entry in
            entry.confirmedMatch = SteadyStatePollingPolicy.ConfirmedDeviceMatch(
                deviceUID: deviceUID, sampleRate: sampleRate, bitDepth: bitDepth,
                sourceSampleRate: sourceSampleRate
            )
        }
    }

    mutating func clearLock(for track: Track) { pruneOrUpdate(track) { $0.locked = nil } }
    mutating func removeConfirmedMatch(for track: Track) { pruneOrUpdate(track) { $0.confirmedMatch = nil } }

    mutating func remove(_ track: Track) {
        guard entries.removeValue(forKey: track) != nil else { return }
        order.removeAll { $0 == track }
    }

    mutating func removeAll() {
        entries.removeAll()
        order.removeAll()
    }

    private mutating func upsert(_ track: Track, protecting currentTrack: Track?, _ mutate: (inout Entry) -> Void) {
        var entry = entries[track] ?? { order.append(track); return Entry() }()
        mutate(&entry)
        entries[track] = entry
        while entries.count > maxEntries {
            guard let victimIndex = order.firstIndex(where: { $0 != currentTrack }) ?? (order.isEmpty ? nil : 0) else { break }
            entries.removeValue(forKey: order.remove(at: victimIndex))
        }
    }

    private mutating func pruneOrUpdate(_ track: Track, _ mutate: (inout Entry) -> Void) {
        guard var entry = entries[track] else { return }
        mutate(&entry)
        if entry.locked == nil && entry.confirmedMatch == nil {
            remove(track)
        } else {
            entries[track] = entry
        }
    }
}
