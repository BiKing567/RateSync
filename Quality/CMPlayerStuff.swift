//
//  CMPlayerStats.swift
//  Quality
//
//  Created by Vincent Neo on 19/4/22.
//

import Foundation
import OSLog
import Sweep

enum TrackAttribution: Equatable {
    case matched, mismatched, unattributed
}

struct CMPlayerStats {
    let sampleRate: Double // Hz
    let bitDepth: Int?
    let date: Date
    let isAppleMusicFormat: Bool
    let isDolbyAtmos: Bool
    let isSpatialAudio: Bool
    let trackIdentifier: String?

    var isPriorityAppleMusicFormat: Bool { isDolbyAtmos || isSpatialAudio }

    var normalizedTrackIdentifier: String? {
        guard let raw = trackIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty, raw.caseInsensitiveCompare("<private>") != .orderedSame else { return nil }
        return raw
    }

    init(
        sampleRate: Double, bitDepth: Int?, date: Date,
        isAppleMusicFormat: Bool = false, isDolbyAtmos: Bool = false,
        isSpatialAudio: Bool = false, trackIdentifier: String? = nil
    ) {
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.date = date
        self.isAppleMusicFormat = isAppleMusicFormat
        self.isDolbyAtmos = isDolbyAtmos
        self.isSpatialAudio = isSpatialAudio
        self.trackIdentifier = trackIdentifier
    }

    func attribution(trackID: String?, title: String? = nil) -> TrackAttribution {
        guard let raw = normalizedTrackIdentifier else { return .unattributed }
        let normalize: (String?) -> String? = {
            guard let trimmed = $0?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
            return trimmed
        }
        let normalizedID = normalize(trackID)
        let normalizedTitle = normalize(title)
        guard normalizedID != nil || normalizedTitle != nil else { return .unattributed }
        if let normalizedID, raw.caseInsensitiveCompare(normalizedID) == .orderedSame { return .matched }
        if let normalizedTitle, raw.caseInsensitiveCompare(normalizedTitle) == .orderedSame { return .matched }
        return .mismatched
    }

    func isAttributed(trackID: String?, title: String? = nil) -> Bool {
        attribution(trackID: trackID, title: title) == .matched
    }

    func isMismatched(trackID: String?, title: String? = nil) -> Bool {
        attribution(trackID: trackID, title: title) == .mismatched
    }

    static func sampleRateOnly(sampleRate: Double, bitDepth: Int? = nil, date: Date = Date()) -> CMPlayerStats {
        CMPlayerStats(sampleRate: sampleRate, bitDepth: bitDepth, date: date)
    }
}

extension CMPlayerStats: CustomStringConvertible {
    var description: String {
        let bitDepthDescription = bitDepth.map(String.init) ?? "unknown"
        return "CMPlayerStats(sampleRate: \(sampleRate), bitDepth: \(bitDepthDescription), appleMusicFormat: \(isAppleMusicFormat), dolbyAtmos: \(isDolbyAtmos), spatialAudio: \(isSpatialAudio))"
    }
}

class CMPlayerParser {
    static func parseAppleMusicConsoleLogs(_ entries: [SimpleConsole]) -> [CMPlayerStats] {
        let logEntries = entries.map { AppleMusicLogEntry(date: $0.date, message: $0.message) }
        let highLevelStats = AppleMusicFormatParser.parse(logEntries).map {
            CMPlayerStats(
                sampleRate: $0.sampleRate, bitDepth: $0.bitDepth, date: $0.date,
                isAppleMusicFormat: true, isDolbyAtmos: $0.isDolbyAtmos,
                isSpatialAudio: $0.isSpatialAudio, trackIdentifier: $0.trackIdentifier
            )
        }
        return highLevelStats + parseCoreAudioConsoleLogs(entries)
    }

    static func parseCoreAudioConsoleLogs(_ entries: [SimpleConsole]) -> [CMPlayerStats] {
        let kTimeDifferenceAcceptance = 5.0
        var lastDate: Date?
        var sampleRate: Double?
        var bitDepth: Int?
        var stats = [CMPlayerStats]()

        for entry in entries {
            let date = entry.date
            let rawMessage = entry.message
            if let lastDate, date.timeIntervalSince(lastDate) > kTimeDifferenceAcceptance {
                sampleRate = nil
                bitDepth = nil
            }
            if rawMessage.contains("ACAppleLosslessDecoder.cpp") && rawMessage.contains("Input format:") {
                if let sub = rawMessage.firstSubstring(between: "ch, ", and: " Hz") {
                    sampleRate = Double(String(sub).trimmingCharacters(in: .whitespacesAndNewlines))
                }
                if let sub = rawMessage.firstSubstring(between: "from ", and: "-bit source") {
                    bitDepth = Int(String(sub).trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }
            if let sr = sampleRate, let bd = bitDepth {
                stats.append(CMPlayerStats(sampleRate: sr, bitDepth: bd, date: date))
                RateSyncLog.switching.info("detected stat sampleRate=\(sr, privacy: .public) Hz bitDepth=\(bd, privacy: .public)")
                break
            }
            lastDate = date
        }
        return stats
    }

    static func parseAudioQueueConsoleLogs(_ entries: [SimpleConsole]) -> [CMPlayerStats] {
        parseAudioQueueConsoleLogs(entries, since: nil)
    }

    static func parseAudioQueueConsoleLogs(_ entries: [SimpleConsole], since: Date?) -> [CMPlayerStats] {
        let kCompanionMaxTimeDelta = 1.0
        let filteredEntries = since.map { boundary in entries.filter { $0.date >= boundary } } ?? entries

        var converterEvidences: [(stat: CMPlayerStats, targetRate: Double?)] = []
        var queueStats: [CMPlayerStats] = []

        for entry in filteredEntries {
            let date = entry.date
            let rawMessage = entry.message

            // Inspect only the source segment ("from " ..< " to ") so output-side LPCM is never mistaken for source depth.
            if let fromRange = rawMessage.range(of: "from "),
               let sampleRate = extractRate(in: rawMessage, from: fromRange.upperBound) {
                let toRange = rawMessage.range(of: " to ", range: fromRange.upperBound..<rawMessage.endIndex)
                let sourceSegment = rawMessage[fromRange.upperBound..<(toRange?.lowerBound ?? rawMessage.endIndex)]
                if sourceSegment.contains("lpcm") {
                    var bitDepth: Int?
                    if !isFloatingPointLPCM(sourceSegment),
                       let lpcmRange = sourceSegment.range(of: "lpcm"),
                       let bitRange = sourceSegment.range(of: "-bit", range: lpcmRange.upperBound..<sourceSegment.endIndex),
                       let depthPart = sourceSegment[lpcmRange.upperBound..<bitRange.lowerBound].split(separator: " ").last,
                       let bd = Int(depthPart), bd > 0 {
                        bitDepth = bd
                    }
                    let targetRate = toRange.flatMap { extractRate(in: rawMessage, from: $0.upperBound) }
                    converterEvidences.append((stat: CMPlayerStats(sampleRate: sampleRate, bitDepth: bitDepth, date: date), targetRate: targetRate))
                }
            }

            if rawMessage.contains("New output"), rawMessage.contains("AudioQueueObject"),
               let formatRange = rawMessage.range(of: "format "),
               let rate = extractRate(in: rawMessage, from: formatRange.upperBound) {
                queueStats.append(CMPlayerStats(sampleRate: rate, bitDepth: nil, date: date))
            }
        }

        let standaloneQueueStats = queueStats.filter { qStat in
            !converterEvidences.contains { conv in
                guard abs(conv.stat.date.timeIntervalSince(qStat.date)) <= kCompanionMaxTimeDelta else { return false }
                return conv.targetRate.map { abs($0 - qStat.sampleRate) < 1.0 } ?? true
            }
        }

        let combined = (converterEvidences.map(\.stat) + standaloneQueueStats).sorted { $0.date > $1.date }
        if let first = combined.first {
            RateSyncLog.switching.info("detected audioqueue stat sampleRate=\(first.sampleRate, privacy: .public) Hz bitDepth=\(first.bitDepth.map { "\($0)bit" } ?? "nil", privacy: .public)")
        }
        return combined
    }

    private static func extractRate(in text: String, from start: String.Index) -> Double? {
        guard let hzRange = text.range(of: " Hz", range: start..<text.endIndex),
              let ratePart = text[start..<hzRange.lowerBound].split(separator: ",").last?.trimmingCharacters(in: .whitespaces),
              let rate = Double(ratePart), rate > 0 else { return nil }
        return rate
    }

    private static func isFloatingPointLPCM(_ sourceSegment: Substring) -> Bool {
        if sourceSegment.range(of: "float", options: .caseInsensitive) != nil { return true }
        if let lpcmRange = sourceSegment.range(of: "lpcm"),
           let openParen = sourceSegment.range(of: "(", range: lpcmRange.upperBound..<sourceSegment.endIndex),
           let closeParen = sourceSegment.range(of: ")", range: openParen.upperBound..<sourceSegment.endIndex) {
            let inside = sourceSegment[openParen.upperBound..<closeParen.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            let hexDigits = inside.lowercased().hasPrefix("0x") ? String(inside.dropFirst(2)) : inside
            if let flags = UInt32(hexDigits, radix: 16), (flags & 0x1) != 0 { return true }
        }
        return false
    }
}
