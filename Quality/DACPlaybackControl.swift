import AppKit

protocol DACPlayerAccess {
    var bundleID: String { get }
    func snapshot() throws -> DACPlayerSnapshot
    func trackID() throws -> String?
    func state() throws -> PlayerPlaybackStatus
    /// The player's sound-volume slider (0...100), independent of mute.
    func level() throws -> Int
    func setLevel(_ level: Int) throws
    func isMuted() throws -> Bool
    func clearMute() throws
    func pause() throws
    func play() throws
    func rewind() throws
}

/// A watchdog or a skip can revoke a command while a bounded Apple event is
/// awaiting its reply. Record pause ownership before dispatching that event.
final class DACCommandTicket {
    private let lock = NSLock()
    private var cancelled = false
    private var issuedID: String?

    var isCancelled: Bool { lock.withLock { cancelled } }

    func issuePause(_ id: String) -> Bool {
        lock.withLock {
            guard !cancelled else { return false }
            issuedID = id
            return true
        }
    }

    @discardableResult
    func cancel() -> String? {
        lock.withLock {
            cancelled = true
            return issuedID
        }
    }
}

/// The playback queue is the sole writer. Save the original setting before
/// issuing mute, including when its reply could time out after taking effect.
final class DACSilenceJournal {
    struct Receipt {
        let owner: String
        let level: Int
        let processID: Int32
        let legacyMusicMute: Bool
    }
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private func key(_ player: String) -> String { "RateSync.DACPendingVolume.\(player)" }

    func receipt(for player: String) -> Receipt? {
        guard let entry = defaults.dictionary(forKey: key(player)),
              let owner = entry["owner"] as? String, let level = entry["level"] as? Int,
              (1...100).contains(level), let pid = entry["pid"] as? Int32 else { return nil }
        // Older Music receipts stored 1 for "unmuted", with no slider value.
        let legacyMusicMute = player == PlayerProfile.appleMusic.bundleIdentifier && entry["property"] == nil
        return Receipt(owner: owner, level: level, processID: pid, legacyMusicMute: legacyMusicMute)
    }

    func silence(_ player: DACPlayerAccess, owner: String) throws -> Bool {
        guard receipt(for: player.bundleID) == nil else { throw CocoaError(.fileLocking) }
        guard try !player.isMuted() else { return false }
        let original = try player.level()
        guard original > 0 else { return false }
        defaults.set(["owner": owner, "level": original, "property": "pVol", "pid": ProcessInfo.processInfo.processIdentifier],
                     forKey: key(player.bundleID))
        guard defaults.synchronize() else { throw CocoaError(.fileWriteUnknown) }
        try player.setLevel(0)
        return true
    }

    func restore(_ player: DACPlayerAccess, owner: String) throws {
        guard let receipt = receipt(for: player.bundleID), receipt.owner == owner else { return }
        // A raised slider belongs to the user, even if Music now reports mute.
        let muted = try player.isMuted()
        if try receipt.legacyMusicMute || player.level() == 0 {
            if muted {
                // Release a latched mute before restoring the saved slider.
                try player.clearMute()
                guard try !player.isMuted() else { throw CocoaError(.fileWriteUnknown) }
            }
            if !receipt.legacyMusicMute {
                try player.setLevel(receipt.level)
                guard try player.level() > 0 else { throw CocoaError(.fileWriteUnknown) }
            }
        }
        defaults.removeObject(forKey: key(player.bundleID))
        defaults.synchronize()
    }
}

final class DACPlaybackSession {
    let player: DACPlayerAccess
    let owner = UUID().uuidString
    let journal: DACSilenceJournal
    let eventDate: Date
    let title: String?
    let artist: String?
    let album: String?

    init(player: DACPlayerAccess, journal: DACSilenceJournal, eventDate: Date,
         title: String?, artist: String?, album: String?) {
        self.player = player
        self.journal = journal
        self.eventDate = eventDate
        self.title = title
        self.artist = artist
        self.album = album
    }

    func timing(_ stage: String) {
        let ms = Int(Date().timeIntervalSince(eventDate) * 1000)
        RateSyncLog.switching.info("[DAC] \(player.bundleID, privacy: .public) \(stage, privacy: .public) event+\(ms)ms")
    }

    func matches(_ snapshot: DACPlayerSnapshot) -> Bool {
        guard let title, !title.isEmpty, snapshot.title == title else { return false }
        return (artist?.isEmpty != false || snapshot.artist == artist)
            && (album?.isEmpty != false || snapshot.album == album)
    }

    struct AuthorizedPause {
        let rate: Double?
        let ticket: DACCommandTicket
        let complete: (DACSwitchState.Event) -> Void
    }

    /// Stay on the same worker invocation from the rate query through mute.
    /// The caller selects the actual supported device format and reserves
    /// ownership before returning permission to silence the player.
    func queryRateAndPauseIfNeeded(authorize: (AppleMusicSampleRateQueryResult) -> AuthorizedPause?) {
        queryRateAndSnapshotThenPauseIfNeeded { result, _ in authorize(result) }
    }

    func queryRateAndSnapshotThenPauseIfNeeded(
        authorize: (AppleMusicSampleRateQueryResult, DACPlayerSnapshot?) -> AuthorizedPause?
    ) {
        do {
            guard try player.state() == .playing else {
                _ = authorize(.notPlaying, nil)
                return
            }
            let snapshot = try player.snapshot()
            guard matches(snapshot), let rate = snapshot.sampleRate else {
                _ = authorize(.missingValue, nil)
                return
            }
            if let command = authorize(.sampleRate(rate), snapshot) {
                command.complete(pause(snapshot: snapshot, scriptRate: command.rate, ticket: command.ticket))
            }
        } catch {
            RateSyncLog.switching.error("[DAC] rate query: \(error.localizedDescription, privacy: .public)")
            _ = authorize(.unavailable, nil)
        }
    }

    /// Called on the playback worker. Only the initial Music path supplies the
    /// exact snapshot whose rate the normal format selector just authorized.
    func pause(
        snapshot: DACPlayerSnapshot?,
        scriptRate: Double?,
        ticket: DACCommandTicket,
        expectedTrackIdentifier: String? = nil,
        expectedSampleRate: Double? = nil,
        sampleRateMatchMode: SampleRateMatchMode = .ignore,
        enforceAppleMusicWritePolicy: Bool = false
    ) -> DACSwitchState.Event {
        var issuedID: String?
        do {
            guard !ticket.isCancelled else { return .skipped }
            let snapshot = try snapshot ?? player.snapshot()
            guard matches(snapshot), scriptRate == nil || snapshot.sampleRate == scriptRate,
                  try player.state() == .playing, try player.trackID() == snapshot.id,
                  !ticket.isCancelled else { return .skipped }
            if let expectedTrackIdentifier, snapshot.id != expectedTrackIdentifier {
                return .skipped
            }
            if player.bundleID == PlayerProfile.appleMusic.bundleIdentifier,
               enforceAppleMusicWritePolicy || expectedTrackIdentifier != nil || sampleRateMatchMode != .ignore {
                let expectedIdentity = PlayerTrackIdentity(
                    playerTrackID: expectedTrackIdentifier,
                    title: title,
                    artist: artist,
                    album: album,
                    sampleRate: expectedSampleRate
                )
                let liveIdentity = PlayerTrackIdentity(
                    playerTrackID: snapshot.id,
                    title: snapshot.title,
                    artist: snapshot.artist,
                    album: snapshot.album,
                    sampleRate: snapshot.sampleRate
                )
                guard AppleMusicFormatPolicy.verifyLiveWriteCandidate(
                    expected: expectedIdentity,
                    live: liveIdentity,
                    sampleRateMatchMode: sampleRateMatchMode
                ) == .authorized else {
                    return .skipped
                }
            }
            if try journal.silence(player, owner: owner) { timing("mute acknowledged") }
            // Muting (especially Spotify volume) can wait on a player reply.
            // A user skip or pause during that interval relinquishes control.
            guard !ticket.isCancelled, try player.trackID() == snapshot.id,
                  try player.state() == .playing, ticket.issuePause(snapshot.id) else { return .skipped }
            issuedID = snapshot.id
            timing("pause issued")
            try player.pause()
            if try confirm(.paused, id: snapshot.id, ticket: ticket) {
                timing("paused confirmed")
                return .paused(snapshot.id)
            }
            if !ticket.isCancelled {
                RateSyncLog.switching.error("[DAC] pause was issued but the player did not confirm it for the same track")
            }
        } catch {
            RateSyncLog.switching.error("[DAC] pause: \(error.localizedDescription, privacy: .public)")
        }
        return issuedID.map(DACSwitchState.Event.uncertainPause) ?? .skipped
    }

    func resume(id: String?, rewind: Bool, ticket: DACCommandTicket) -> DACSwitchState.Event {
        do {
            guard !ticket.isCancelled, let id, try player.trackID() == id, try player.state() == .paused else {
                return .skipped
            }
            if player.bundleID == PlayerProfile.spotify.bundleIdentifier { try journal.restore(player, owner: owner) }
            if rewind {
                guard !ticket.isCancelled, try player.trackID() == id, try player.state() == .paused else {
                    return .skipped
                }
                try player.rewind()
            }
            guard !ticket.isCancelled, try player.trackID() == id else { return .skipped }
            try player.play()
            // Music stays silent through seek and play. Verify its slider as
            // soon as play replies, including recovery at the current position.
            try journal.restore(player, owner: owner)
            return .played(try confirm(.playing, id: id, ticket: ticket))
        } catch {
            RateSyncLog.switching.error("[DAC] resume: \(error.localizedDescription, privacy: .public)")
            return .played(false)
        }
    }

    private func confirm(_ desired: PlayerPlaybackStatus, id: String, ticket: DACCommandTicket) throws -> Bool {
        for _ in 0...DACSwitchPolicy.confirmationPolls {
            guard !ticket.isCancelled, try player.trackID() == id else { return false }
            let state = try player.state()
            if state == desired { return true }
            if state == .stopped { return false }
            // This worker is dedicated to external player I/O.
            Thread.sleep(forTimeInterval: DACSwitchPolicy.confirmationInterval)
        }
        return false
    }
}

/// Serialization also orders cleanup after an in-flight mute and before a new
/// session can claim the same player's setting. Failed restores remain durable.
final class DACPlaybackWorker {
    let queue = DispatchQueue(label: "com.biking.RateSync.dac-playback", qos: .userInitiated)
    let journal: DACSilenceJournal

    private let runningPlayer: (String) -> DACPlayerAccess?
    init(journal: DACSilenceJournal = DACSilenceJournal(),
         runningPlayer: @escaping (String) -> DACPlayerAccess? = { DACNativePlayer(bundleID: $0) }) {
        self.journal = journal
        self.runningPlayer = runningPlayer
    }
    private var retryOwners: [String: String] = [:]

    func finish(_ session: DACPlaybackSession) {
        queue.async { self.restore(player: session.player.bundleID, owner: session.owner, target: session.player) }
    }

    func restorePending(completion: @escaping () -> Void = {}) {
        queue.async {
            for player in [PlayerProfile.appleMusic.bundleIdentifier, PlayerProfile.spotify.bundleIdentifier] {
                if let receipt = self.journal.receipt(for: player) {
                    self.restore(player: player, owner: receipt.owner)
                }
            }
            completion()
        }
    }

    func restoreBeforeQuit(completion: @escaping () -> Void) {
        restorePending { self.waitForActiveRestores(completion: completion) }
    }

    private func waitForActiveRestores(completion: @escaping () -> Void) {
        let awaitingReply = retryOwners.contains { player, owner in
            journal.receipt(for: player)?.owner == owner && runningPlayer(player) != nil
        }
        guard awaitingReply else { completion(); return }
        queue.asyncAfter(deadline: .now() + 0.5) {
            self.waitForActiveRestores(completion: completion)
        }
    }

    private func restore(player: String, owner: String, target: DACPlayerAccess? = nil) {
        guard let saved = journal.receipt(for: player), saved.owner == owner else { return }
        // Another running copy of RateSync may currently own this guard.
        if saved.processID != ProcessInfo.processInfo.processIdentifier,
           let app = NSRunningApplication(processIdentifier: saved.processID),
           app.bundleIdentifier == Bundle.main.bundleIdentifier { return }
        do {
            guard let target = target ?? runningPlayer(player) else { throw CocoaError(.executableNotLoadable) }
            try journal.restore(target, owner: owner)
        } catch {
            guard retryOwners[player] != owner else { return }
            RateSyncLog.switching.error("[DAC] restore pending for \(player, privacy: .public): \(error.localizedDescription, privacy: .public)")
            retryOwners[player] = owner
            queue.asyncAfter(deadline: .now() + 5) {
                guard self.retryOwners[player] == owner else { return }
                self.retryOwners.removeValue(forKey: player)
                self.restore(player: player, owner: owner)
            }
        }
    }
}
