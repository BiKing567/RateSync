//
//  PlaybackWriteConfirmationCoordinator.swift
//  Quality
//

import Foundation

/// Coordinates multi-phase live playback confirmation before applying a format change.
final class PlaybackWriteConfirmationCoordinator {
    enum PlaybackStatus: Equatable { case playing, paused, stopped, unknown }
    enum RateMatchMode: Equatable { case ignore, requireExact, rejectMismatchIfReported }

    struct ProcessSnapshot: Equatable {
        let pid: Int32
        let bundleIdentifier: String?
        let isRunningOutput: Bool
        let outputDeviceIDs: [UInt32]
    }

    struct PendingCheck: Equatable {
        let id: UUID
        let generation: UInt64
        let sampleRate: Double
        let bitDepth: Int?
    }

    struct Request {
        let bundleID: String
        let deviceID: UInt32
        let generation: UInt64
        let sourceSampleRate: Double
        let sourceBitDepth: Int?
        var expectedTrackIdentifier: String? = nil
        var sampleRateMatchMode: RateMatchMode = .ignore
        let maxLiveAnswerAge: TimeInterval
        var timeout: TimeInterval = 2
    }

    struct Environment {
        let now: () -> TimeInterval
        let dispatchToQueue: (@escaping () -> Void) -> Void
        let scheduleAfter: (TimeInterval, @escaping () -> Void) -> Void
        let currentProcesses: () -> [ProcessSnapshot]
        let registeredActivePlayers: ([ProcessSnapshot], UInt32) -> Set<String>
        let activeOutputPIDs: ([ProcessSnapshot], UInt32) -> Set<Int32>
        let canWriteFormatForPlayer: (String, Set<String>, [ProcessSnapshot], UInt32) -> Bool
        let currentQueryGeneration: () -> UInt64
        let isQueryResultValid: (UInt64) -> Bool
        let isExpectedTrackCurrent: () -> Bool
        let controlledDeviceID: () -> UInt32?
        let resolvePlaybackStatus: (
            _ player: String,
            _ activeProcessIDs: Set<Int32>,
            _ hasOtherAudioSource: Bool,
            _ completion: @escaping (PlaybackStatus) -> Void
        ) -> Void
        let resolveDirectTrackPlaybackStatus: (
            _ player: String,
            _ activeProcessIDs: Set<Int32>,
            _ expectedTrackIdentifier: String?,
            _ expectedSampleRate: Double?,
            _ sampleRateMatchMode: RateMatchMode,
            _ onDiscoveredTrackIdentifier: @escaping (String) -> Void,
            _ completion: @escaping (PlaybackStatus) -> Void
        ) -> Void
        let onAuthorized: () -> Void
        let onDiscoveredTrackIdentifier: (String) -> Void
        let onRejected: (_ bundleID: String, _ targetStatus: PlaybackStatus, _ hasOtherAudioSource: Bool) -> Void
    }

    private enum CheckPhase { case initial, refreshOlderAnswers, verifyTargetAfterPeers }
    private typealias TimedAnswers = [String: (status: PlaybackStatus, at: TimeInterval)]

    private struct ConfirmationSession {
        let id: UUID
        let request: Request
        let environment: Environment
        let activePlayers: Set<String>
        let outputProcesses: [ProcessSnapshot]
        let outputPIDs: Set<Int32>
        let hasOtherAudioSource: Bool
        let queryGeneration: UInt64
        let deadline: TimeInterval
        var refreshedStalePeersAfterVerify = false
    }

    private(set) var pendingCheck: PendingCheck?
    var isCheckPending: Bool { pendingCheck != nil }

    init() {}

    /// Cancels any active confirmation check.
    func invalidate() { pendingCheck = nil }

    /// Clears the pending check if the active candidate generation or format changed.
    func invalidateIfCandidateChanged(generation: UInt64, sampleRate: Double, bitDepth: Int?) {
        guard let pendingCheck,
              (pendingCheck.generation, pendingCheck.sampleRate, pendingCheck.bitDepth)
                != (generation, sampleRate, bitDepth) else { return }
        self.pendingCheck = nil
    }

    /// Starts live playback confirmation for the requested player and format write.
    func confirm(_ request: Request, environment: Environment) {
        let processes = environment.currentProcesses()
        let activePlayers = environment.registeredActivePlayers(processes, request.deviceID)
        guard environment.canWriteFormatForPlayer(request.bundleID, activePlayers, processes, request.deviceID) else {
            return
        }

        let outputProcesses = processes.filter { $0.isRunningOutput && $0.outputDeviceIDs.contains(request.deviceID) }
        guard pendingCheck == nil else { return }

        let id = UUID()
        pendingCheck = PendingCheck(
            id: id,
            generation: request.generation,
            sampleRate: request.sourceSampleRate,
            bitDepth: request.sourceBitDepth
        )

        let session = ConfirmationSession(
            id: id,
            request: request,
            environment: environment,
            activePlayers: activePlayers,
            outputProcesses: outputProcesses,
            outputPIDs: Set(outputProcesses.map(\.pid)),
            hasOtherAudioSource: outputProcesses.contains { $0.bundleIdentifier != request.bundleID },
            queryGeneration: environment.currentQueryGeneration(),
            deadline: environment.now() + request.timeout
        )
        environment.scheduleAfter(request.timeout) { [weak self] in
            guard let self, self.pendingCheck?.id == id else { return }
            self.pendingCheck = nil
            environment.onRejected(request.bundleID, .unknown, session.hasOtherAudioSource)
        }
        read(activePlayers, keeping: [:], phase: .initial, session: session)
    }

    private func dispatchEvaluation(
        answers: TimedAnswers,
        discoveredTrackID: String?,
        phase: CheckPhase,
        session: ConfirmationSession
    ) {
        session.environment.dispatchToQueue { [weak self] in
            self?.evaluateBatch(answers: answers, discoveredTrackID: discoveredTrackID, phase: phase, session: session)
        }
    }

    private func read(
        _ players: Set<String>,
        keeping recentAnswers: TimedAnswers,
        phase: CheckPhase,
        session: ConfirmationSession
    ) {
        if players.isEmpty {
            dispatchEvaluation(answers: recentAnswers, discoveredTrackID: nil, phase: phase, session: session)
            return
        }

        let lock = NSLock()
        var answers = recentAnswers
        var discoveredTrackID: String?
        var completedPlayers = Set<String>()
        var remaining = players.count

        for player in players {
            let pids = Set(session.outputProcesses.filter { $0.bundleIdentifier == player }.map(\.pid))
            let receive: (PlaybackStatus) -> Void = { [weak self] status in
                let answeredAt = session.environment.now()
                var completedBatch: (TimedAnswers, String?)?
                lock.withLock {
                    guard completedPlayers.insert(player).inserted else { return }
                    answers[player] = (status, answeredAt)
                    remaining -= 1
                    if remaining == 0 { completedBatch = (answers, discoveredTrackID) }
                }
                if let (batchAnswers, batchTrackID) = completedBatch {
                    self?.dispatchEvaluation(
                        answers: batchAnswers,
                        discoveredTrackID: batchTrackID,
                        phase: phase,
                        session: session
                    )
                }
            }

            if phase == .verifyTargetAfterPeers, player == session.request.bundleID {
                let expectedSampleRate: Double? = session.request.sampleRateMatchMode == .ignore
                    ? nil : session.request.sourceSampleRate
                session.environment.resolveDirectTrackPlaybackStatus(
                    player, pids, session.request.expectedTrackIdentifier,
                    expectedSampleRate, session.request.sampleRateMatchMode,
                    { discoveredID in lock.withLock { discoveredTrackID = discoveredID } },
                    receive
                )
            } else {
                session.environment.resolvePlaybackStatus(player, pids, session.hasOtherAudioSource, receive)
            }
        }
    }

    private func evaluateBatch(
        answers: TimedAnswers,
        discoveredTrackID: String?,
        phase: CheckPhase,
        session: ConfirmationSession
    ) {
        guard pendingCheck?.id == session.id else { return }
        var refreshing = false
        defer {
            if !refreshing, pendingCheck?.id == session.id { pendingCheck = nil }
        }

        let env = session.environment
        let request = session.request
        guard env.isQueryResultValid(session.queryGeneration),
              env.isExpectedTrackCurrent(),
              env.controlledDeviceID() == request.deviceID else { return }

        let liveProcesses = env.currentProcesses()
        let livePlayers = env.registeredActivePlayers(liveProcesses, request.deviceID)
        guard livePlayers == session.activePlayers,
              env.activeOutputPIDs(liveProcesses, request.deviceID) == session.outputPIDs,
              env.canWriteFormatForPlayer(request.bundleID, livePlayers, liveProcesses, request.deviceID) else { return }

        let now = env.now()
        let freshAnswers = answers.filter { now - $0.value.at <= request.maxLiveAnswerAge }
        let targetStatus = freshAnswers[request.bundleID]?.status ?? .unknown
        let answersAgree = livePlayers.allSatisfy { player in
            let status = answers[player]?.status
            return player == request.bundleID ? status == .playing : (status == .paused || status == .stopped)
        }

        if now <= session.deadline, answersAgree, freshAnswers.count == livePlayers.count {
            if phase != .verifyTargetAfterPeers {
                if now < session.deadline {
                    // Confirm live track identity and playing state directly for the target
                    // (after any peer replies) before applying a format change.
                    refreshing = true
                    read(
                        [request.bundleID],
                        keeping: freshAnswers.filter { $0.key != request.bundleID },
                        phase: .verifyTargetAfterPeers,
                        session: session
                    )
                    return
                }
            } else {
                pendingCheck = nil
                env.onAuthorized()
                return
            }
        }

        let canRefreshStalePeers = phase == .initial
            || (phase == .verifyTargetAfterPeers && !session.refreshedStalePeersAfterVerify)
        if now < session.deadline, answersAgree, canRefreshStalePeers, !freshAnswers.isEmpty {
            // Retry only the earlier answers, once, without extending the deadline.
            var nextSession = session
            let verifying = phase == .verifyTargetAfterPeers
            if verifying { nextSession.refreshedStalePeersAfterVerify = true }
            refreshing = true
            read(
                livePlayers.subtracting(freshAnswers.keys),
                keeping: freshAnswers,
                phase: verifying ? .verifyTargetAfterPeers : .refreshOlderAnswers,
                session: nextSession
            )
            return
        }

        if now <= session.deadline, phase == .verifyTargetAfterPeers, let discoveredTrackID {
            pendingCheck = nil
            env.onDiscoveredTrackIdentifier(discoveredTrackID)
            return
        }

        pendingCheck = nil
        env.onRejected(request.bundleID, now <= session.deadline ? targetStatus : .unknown, session.hasOtherAudioSource)
    }
}
