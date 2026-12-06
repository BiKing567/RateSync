//
//  AppleMusicSessionState.swift
//  Quality
//
//  Consolidates Apple Music sample-rate resolution, Atmos probe latches,
//  retry/recovery timers, and format evidence for the active session.
//

import Foundation

struct AppleMusicSessionState {
    struct RateBoundTrack: Equatable {
        let generation: UInt64
        let trackIdentifier: String?
        let sampleRate: Double
    }

    var rateBoundTrack: RateBoundTrack?
    var sampleRateState: AppleMusicSampleRateState = .inactive
    var waitStartedAt: Date?
    var lastQueriedAt: Date?
    var queryID: UInt64 = 0
    var lastKnownSampleRate: Double?
    var atmosProbeScheduledGeneration: UInt64?
    var atmosProbeCompletedGeneration: UInt64?
    var atmosProbeLastCompletedAt: Date?
    var resumeRetryWorkItem: DispatchWorkItem?
    var resumeCheckAttempts: Int = 0
    var recoveryWorkItem: DispatchWorkItem?
    var recoveryAttempts: Int = 0
    var formatEvidence: CMPlayerStats?
    var decoderFormatEvidence: CMPlayerStats?
    var minimumLogDate: Date?

    mutating func cancelTimersAndInvalidateQuery(resetAtmosLatches: Bool = false) {
        queryID &+= 1
        resumeRetryWorkItem?.cancel()
        resumeRetryWorkItem = nil
        resumeCheckAttempts = 0
        recoveryWorkItem?.cancel()
        recoveryWorkItem = nil
        recoveryAttempts = 0
        if resetAtmosLatches {
            resetAtmosProbeLatches()
        }
    }

    mutating func resetAtmosProbeLatches() {
        atmosProbeScheduledGeneration = nil
        atmosProbeCompletedGeneration = nil
        atmosProbeLastCompletedAt = nil
    }

    mutating func markAtmosProbeCompleted(generation: UInt64, at now: Date = Date()) {
        atmosProbeCompletedGeneration = generation
        atmosProbeScheduledGeneration = nil
        atmosProbeLastCompletedAt = now
    }

    mutating func clearEvidence(
        clearRateBoundTrack: Bool = false,
        clearDecoderEvidence: Bool = true,
        resetAtmosLatches: Bool = false,
        minimumLogDate: Date?? = nil
    ) {
        if clearRateBoundTrack {
            rateBoundTrack = nil
        }
        lastKnownSampleRate = nil
        formatEvidence = nil
        if clearDecoderEvidence {
            decoderFormatEvidence = nil
        }
        if let minimumLogDate {
            self.minimumLogDate = minimumLogDate
        }
        if resetAtmosLatches {
            resetAtmosProbeLatches()
        }
    }

    mutating func beginWaiting(
        at now: Date,
        resetQueryID: Bool = true,
        resetAtmosCompletion: Bool = true
    ) {
        if resetQueryID {
            queryID &+= 1
        }
        sampleRateState = .waiting
        waitStartedAt = now
        lastQueriedAt = nil
        if resetAtmosCompletion {
            atmosProbeCompletedGeneration = nil
            atmosProbeLastCompletedAt = nil
        }
    }

    func effectiveLogThreshold(lastTrackChangeDate: Date?, recursion: Bool) -> Date? {
        let base = recursion
            ? lastTrackChangeDate?.addingTimeInterval(-1.5)
            : lastTrackChangeDate
        switch (base, minimumLogDate) {
        case (let lhs?, let rhs?):
            return max(lhs, rhs)
        case (let lhs?, nil):
            return lhs
        case (nil, let rhs?):
            return rhs
        case (nil, nil):
            return nil
        }
    }

    func isCurrentQuery(_ expectedQueryID: UInt64) -> Bool {
        AppleMusicSampleRateQueryPolicy.isCurrent(
            expectedQueryID: expectedQueryID,
            currentQueryID: queryID
        )
    }
}
