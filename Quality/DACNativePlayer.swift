import AppKit
import Carbon

/// Apple event codes from the Music and Spotify scripting dictionaries.
private func code(_ name: StaticString) -> OSType {
    name.withUTF8Buffer { $0.reduce(0) { ($0 << 8) | UInt32($1) } }
}

struct DACPlayerSnapshot {
    let id: String
    let title: String
    let artist: String?
    let album: String?
    let sampleRate: Double?
}

/// Only the playback worker sends these bounded events. Addressing a live PID
/// avoids launching a stopped player and avoids script compilation or helpers.
struct DACNativePlayer: DACPlayerAccess {
    let bundleID: String
    private let processID: pid_t
    private let sendEvent: (NSAppleEventDescriptor) throws -> NSAppleEventDescriptor
    private var isMusic: Bool { bundleID == PlayerProfile.appleMusic.bundleIdentifier }
    private var idCode: OSType { isMusic ? code("pPIS") : code("ID  ") }
    private var track: NSAppleEventDescriptor {
        get throws { try property(code("pTrk")) }
    }

    init?(bundleID: String, pid: pid_t? = nil) {
        guard bundleID == PlayerProfile.appleMusic.bundleIdentifier || bundleID == PlayerProfile.spotify.bundleIdentifier,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .first(where: { pid == nil || $0.processIdentifier == pid }) else { return nil }
        self.init(bundleID: bundleID, processID: app.processIdentifier) { event in
            guard !app.isTerminated else { throw CocoaError(.userCancelled) }
            return try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: DACSwitchPolicy.playerEventTimeout)
        }
    }

    init(bundleID: String, processID: pid_t,
         sendEvent: @escaping (NSAppleEventDescriptor) throws -> NSAppleEventDescriptor) {
        self.processID = processID
        self.bundleID = bundleID
        self.sendEvent = sendEvent
    }

    private func property(_ key: OSType, of container: NSAppleEventDescriptor = .null()) throws -> NSAppleEventDescriptor {
        let spec = NSAppleEventDescriptor.record()
        spec.setDescriptor(.init(typeCode: typeProperty), forKeyword: OSType(keyAEDesiredClass))
        spec.setDescriptor(.init(enumCode: OSType(formPropertyID)), forKeyword: OSType(keyAEKeyForm))
        spec.setDescriptor(.init(typeCode: key), forKeyword: OSType(keyAEKeyData))
        spec.setDescriptor(container, forKeyword: OSType(keyAEContainer))
        guard let object = spec.coerce(toDescriptorType: typeObjectSpecifier) else {
            throw CocoaError(.coderInvalidValue)
        }
        return object
    }

    @discardableResult
    private func send(_ eventClass: OSType, _ id: OSType, object: NSAppleEventDescriptor? = nil,
                      value: NSAppleEventDescriptor? = nil) throws -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(eventClass: eventClass, eventID: id,
            targetDescriptor: .init(processIdentifier: processID), returnID: Int16(kAutoGenerateReturnID),
            transactionID: Int32(kAnyTransactionID))
        if let object { event.setParam(object, forKeyword: keyDirectObject) }
        if let value { event.setParam(value, forKeyword: keyAEData) }
        let reply = try sendEvent(event)
        if let error = reply.paramDescriptor(forKeyword: keyErrorNumber), error.int32Value != 0 {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(error.int32Value),
                          userInfo: [NSLocalizedDescriptionKey: reply.paramDescriptor(forKeyword: keyErrorString)?.stringValue
                                      ?? "Player rejected Apple event \(id) (\(error.int32Value))"])
        }
        return reply.paramDescriptor(forKeyword: keyDirectObject) ?? .null()
    }

    private func get(_ key: OSType, of object: NSAppleEventDescriptor = .null()) throws -> NSAppleEventDescriptor {
        try send(kAECoreSuite, kAEGetData, object: property(key, of: object))
    }

    func snapshot() throws -> DACPlayerSnapshot {
        // Music supplies the rate and identifying metadata in one record.
        // Some track classes (and some Spotify versions) only implement
        // individual properties. Read those from a stable track reference.
        if isMusic, let record = try? get(OSType(pProperties), of: track),
           let id = record.forKeyword(idCode)?.stringValue, !id.isEmpty,
           let title = record.forKeyword(pName)?.stringValue,
           let rate = TrackFormatResolutionPolicy.validSampleRate(record.forKeyword(code("pSRt"))?.doubleValue) {
            return DACPlayerSnapshot(id: id, title: title, artist: record.forKeyword(code("pArt"))?.stringValue,
                                     album: record.forKeyword(code("pAlb"))?.stringValue, sampleRate: rate)
        }
        let reference = try get(code("pTrk"))
        guard let id = try get(idCode, of: reference).stringValue, !id.isEmpty,
              let title = try get(pName, of: reference).stringValue else { throw CocoaError(.coderValueNotFound) }
        let rate = isMusic ? try? get(code("pSRt"), of: reference).doubleValue : nil
        let artist = try? get(code("pArt"), of: reference).stringValue
        let album = try? get(code("pAlb"), of: reference).stringValue
        return DACPlayerSnapshot(id: id, title: title, artist: artist, album: album,
                                 sampleRate: TrackFormatResolutionPolicy.validSampleRate(rate))
    }

    func trackID() throws -> String? { try get(idCode, of: track).stringValue }

    func state() throws -> PlayerPlaybackStatus {
        switch try get(code("pPlS")).enumCodeValue {
        case code("kPSP"): return .playing
        case code("kPSp"): return .paused
        case code("kPSS"): return .stopped
        default: return .unknown
        }
    }

    func level() throws -> Int {
        guard let volume = try get(code("pVol")).coerce(toDescriptorType: typeSInt32),
              (0...100).contains(volume.int32Value) else { throw CocoaError(.coderInvalidValue) }
        return Int(volume.int32Value)
    }

    func setLevel(_ level: Int) throws {
        guard (0...100).contains(level) else { throw CocoaError(.coderInvalidValue) }
        try send(kAECoreSuite, kAESetData, object: property(code("pVol")), value: .init(int32: Int32(level)))
    }

    func isMuted() throws -> Bool {
        guard isMusic else { return false }
        guard let mute = try get(code("pMut")).coerce(toDescriptorType: typeBoolean) else {
            throw CocoaError(.coderInvalidValue)
        }
        return mute.booleanValue
    }

    func clearMute() throws {
        try send(kAECoreSuite, kAESetData, object: property(code("pMut")), value: .init(boolean: false))
    }

    func pause() throws { try send(isMusic ? code("hook") : code("spfy"), code("Paus")) }
    func play() throws { try send(isMusic ? code("hook") : code("spfy"), code("Play")) }
    func rewind() throws { try send(kAECoreSuite, kAESetData, object: property(code("pPos")), value: .init(double: 0)) }
}
