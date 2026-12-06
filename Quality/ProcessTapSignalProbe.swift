//
//  ProcessTapSignalProbe.swift
//  RateSync
//

import CoreAudio
import Foundation
import Synchronization

/// On-demand CoreAudio Process Tap probe that verifies whether an active
/// player process is actually emitting sustained audible PCM on the controlled
/// output device when higher-level playback status is `.unknown`.
final class ProcessTapSignalProbe: SignalActivityProbing {
    static let normalVerdictTTL: TimeInterval = 4.0
    static let emptyMatchCooldown: TimeInterval = 30.0
    static let baseTapFailureCooldown: TimeInterval = 30.0
    static let maxTapFailureCooldown: TimeInterval = 300.0
    static let probeWindowDuration: TimeInterval = 2.5
    static let sustainedRunMinimum: TimeInterval = 1.5
    static let defaultStreamIndex: UInt = 0

    private struct CacheKey: Hashable {
        let bundleIdentifier: String
        let deviceID: AudioObjectID
        let activeProcessIDs: Set<pid_t>
    }

    private struct CachedVerdictEntry {
        let verdict: SignalProbeVerdict
        let expiresAt: Date
    }

    private struct InvalidationToken {
        let globalGeneration: UInt64
        let deviceGeneration: UInt64
    }

    private final class ActiveProbe {
        let id = UUID()
        let key: CacheKey
        let processObjectIDs: [AudioObjectID]
        let token: InvalidationToken
        let session: ProcessTapSession
        let timer: DispatchSourceTimer
        let deadlineUptime: TimeInterval
        var previousUptime: TimeInterval
        var signal: SustainedSignal
        var completions: [(SignalProbeVerdict) -> Void]

        init(
            key: CacheKey,
            processObjectIDs: [AudioObjectID],
            token: InvalidationToken,
            session: ProcessTapSession,
            timer: DispatchSourceTimer,
            startUptime: TimeInterval,
            deadlineUptime: TimeInterval,
            completions: [(SignalProbeVerdict) -> Void]
        ) {
            self.key = key
            self.processObjectIDs = processObjectIDs
            self.token = token
            self.session = session
            self.timer = timer
            self.previousUptime = startUptime
            self.deadlineUptime = deadlineUptime
            self.signal = SustainedSignal(
                sampleRate: session.sampleRate,
                minimumRun: ProcessTapSignalProbe.sustainedRunMinimum
            )
            self.completions = completions
        }
    }

    private let probeQueue = DispatchQueue(
        label: "com.biking.RateSync.processTapSignalProbe",
        qos: .userInitiated
    )
    private let stateLock = NSLock()
    private var cache: [CacheKey: CachedVerdictEntry] = [:]
    private var tapFailureCooldownUntil: Date?
    private var consecutiveTapFailures = 0
    private var globalInvalidationGeneration: UInt64 = 0
    private var deviceInvalidationGeneration: [AudioObjectID: UInt64] = [:]

    // Strictly confined to `probeQueue` (except `deinit` after all references drop).
    private var activeProbe: ActiveProbe?

    init() {}

    deinit {
        if let probe = activeProbe {
            probe.timer.cancel()
            probe.session.stop()
            activeProbe = nil
        }
    }

    func cachedVerdict(
        for bundleIdentifier: String,
        deviceID: AudioObjectID,
        activeProcessIDs: Set<pid_t>,
        now: Date
    ) -> SignalProbeVerdict? {
        stateLock.lock()
        defer { stateLock.unlock() }

        if let cooldownUntil = tapFailureCooldownUntil {
            if now < cooldownUntil {
                return .unknown
            }
            tapFailureCooldownUntil = nil
        }

        let key = CacheKey(
            bundleIdentifier: bundleIdentifier,
            deviceID: deviceID,
            activeProcessIDs: activeProcessIDs
        )
        guard let entry = cache[key] else {
            return nil
        }
        guard now < entry.expiresAt else {
            cache.removeValue(forKey: key)
            return nil
        }
        return entry.verdict
    }

    func probeIfNeeded(
        for bundleIdentifier: String,
        deviceID: AudioObjectID,
        deviceUID: String,
        activeProcessIDs: Set<pid_t>,
        completion: @escaping (SignalProbeVerdict) -> Void
    ) {
        let key = CacheKey(
            bundleIdentifier: bundleIdentifier,
            deviceID: deviceID,
            activeProcessIDs: activeProcessIDs
        )
        let token = currentToken(for: deviceID)

        if let cached = cachedVerdict(
            for: bundleIdentifier,
            deviceID: deviceID,
            activeProcessIDs: activeProcessIDs,
            now: Date()
        ) {
            probeQueue.async {
                completion(cached)
            }
            return
        }

        probeQueue.async { [weak self] in
            guard let self else {
                completion(.unknown)
                return
            }

            let now = Date()
            if let cached = self.cachedVerdict(
                for: bundleIdentifier,
                deviceID: deviceID,
                activeProcessIDs: activeProcessIDs,
                now: now
            ) {
                completion(cached)
                return
            }

            if !self.isTokenCurrent(token, for: deviceID) {
                completion(.unknown)
                return
            }

            if let existing = self.activeProbe {
                if existing.key == key {
                    existing.completions.append(completion)
                    return
                }
                self.cancelActiveProbe()
            }

            guard !bundleIdentifier.isEmpty,
                  deviceID != AudioObjectID(kAudioObjectUnknown),
                  !deviceUID.isEmpty,
                  !activeProcessIDs.isEmpty else {
                if !bundleIdentifier.isEmpty, deviceID != AudioObjectID(kAudioObjectUnknown) {
                    self.storeCachedVerdict(
                        .unknown,
                        for: key,
                        ttl: Self.emptyMatchCooldown,
                        token: token,
                        now: now
                    )
                }
                completion(.unknown)
                return
            }

            guard Self.hasOutputStream(on: deviceID, streamIndex: Self.defaultStreamIndex) else {
                RateSyncLog.switching.info("[ProcessTapProbe] device \(deviceID) has no output stream \(Self.defaultStreamIndex), returning unknown")
                self.storeCachedVerdict(
                    .unknown,
                    for: key,
                    ttl: Self.emptyMatchCooldown,
                    token: token,
                    now: now
                )
                completion(.unknown)
                return
            }

            let processObjectIDs = Self.resolveProcessObjectIDs(
                for: activeProcessIDs,
                on: deviceID
            )
            guard !processObjectIDs.isEmpty else {
                RateSyncLog.switching.info("[ProcessTapProbe] no matching CoreAudio process object for \(bundleIdentifier, privacy: .public) on device \(deviceID)")
                self.storeCachedVerdict(
                    .unknown,
                    for: key,
                    ttl: Self.emptyMatchCooldown,
                    token: token,
                    now: now
                )
                completion(.unknown)
                return
            }

            let session: ProcessTapSession
            do {
                session = try ProcessTapSession(
                    processObjectIDs: processObjectIDs,
                    deviceUID: deviceUID,
                    streamIndex: Self.defaultStreamIndex
                )
            } catch {
                self.recordTapFailure(now: now)
                RateSyncLog.switching.error("[ProcessTapProbe] failed to create tap for \(bundleIdentifier, privacy: .public) on device \(deviceID): \(error.localizedDescription, privacy: .public)")
                completion(.unknown)
                return
            }

            self.resetTapFailureCooldown()
            _ = session.takeReading()

            let startUptime = ProcessInfo.processInfo.systemUptime
            let deadlineUptime = startUptime + Self.probeWindowDuration
            let timer = DispatchSource.makeTimerSource(queue: self.probeQueue)
            let probe = ActiveProbe(
                key: key,
                processObjectIDs: processObjectIDs,
                token: token,
                session: session,
                timer: timer,
                startUptime: startUptime,
                deadlineUptime: deadlineUptime,
                completions: [completion]
            )
            let probeID = probe.id
            self.activeProbe = probe

            timer.schedule(
                deadline: .now() + SustainedSignal.windowLength,
                repeating: SustainedSignal.windowLength
            )
            timer.setEventHandler { [weak self] in
                self?.handleProbeTick(probeID: probeID)
            }
            timer.resume()
        }
    }

    func invalidate(deviceID: AudioObjectID?) {
        stateLock.lock()
        if let deviceID {
            cache = cache.filter { $0.key.deviceID != deviceID }
            deviceInvalidationGeneration[deviceID, default: 0] &+= 1
        } else {
            cache.removeAll()
            tapFailureCooldownUntil = nil
            consecutiveTapFailures = 0
            globalInvalidationGeneration &+= 1
            deviceInvalidationGeneration.removeAll()
        }
        stateLock.unlock()

        probeQueue.async { [weak self] in
            guard let self, let probe = self.activeProbe else { return }
            if deviceID == nil || probe.key.deviceID == deviceID {
                self.cancelActiveProbe()
            }
        }
    }

    // MARK: - Probe Lifecycle (probeQueue)

    private func handleProbeTick(probeID: UUID) {
        guard let probe = activeProbe, probe.id == probeID else { return }

        guard isTokenCurrent(probe.token, for: probe.key.deviceID) else {
            finishActiveProbe(verdict: .unknown, cacheTTL: nil)
            return
        }

        let nowUptime = ProcessInfo.processInfo.systemUptime
        let elapsed = nowUptime - probe.previousUptime
        probe.previousUptime = nowUptime

        guard let reading = probe.session.takeReading() else {
            RateSyncLog.switching.info("[ProcessTapProbe] tap format changed or stopped for \(probe.key.bundleIdentifier, privacy: .public), invalidating probe")
            finishActiveProbe(verdict: .unknown, cacheTTL: nil)
            return
        }

        let liveProcessObjectIDs = Self.resolveProcessObjectIDs(
            for: probe.key.activeProcessIDs,
            on: probe.key.deviceID
        )
        guard liveProcessObjectIDs == probe.processObjectIDs else {
            RateSyncLog.switching.info("[ProcessTapProbe] process route changed mid-probe for \(probe.key.bundleIdentifier, privacy: .public)")
            finishActiveProbe(verdict: .unknown, cacheTTL: nil)
            return
        }

        _ = probe.signal.observe(SignalWindow(
            observedFrames: reading.observedFrames,
            audibleFrames: reading.audibleFrames,
            elapsed: elapsed
        ))

        if probe.signal.isSustained {
            RateSyncLog.switching.info("[ProcessTapProbe] sustained audible signal detected for \(probe.key.bundleIdentifier, privacy: .public) on device \(probe.key.deviceID)")
            finishActiveProbe(verdict: .sustainedAudible, cacheTTL: Self.normalVerdictTTL)
            return
        }

        if nowUptime >= probe.deadlineUptime {
            let verdict: SignalProbeVerdict
            if probe.signal.validWindows >= 4 && probe.signal.longestAudibleTime == 0 {
                verdict = .silent
            } else {
                verdict = .unknown
            }
            RateSyncLog.switching.info("[ProcessTapProbe] window completed for \(probe.key.bundleIdentifier, privacy: .public) validWindows=\(probe.signal.validWindows) longest=\(probe.signal.longestAudibleTime, privacy: .public) verdict=\(String(describing: verdict), privacy: .public)")
            finishActiveProbe(verdict: verdict, cacheTTL: Self.normalVerdictTTL)
        }
    }

    private func cancelActiveProbe() {
        finishActiveProbe(verdict: .unknown, cacheTTL: nil)
    }

    private func finishActiveProbe(verdict: SignalProbeVerdict, cacheTTL: TimeInterval?) {
        guard let probe = activeProbe else { return }
        activeProbe = nil
        probe.timer.cancel()
        probe.session.stop()

        if let cacheTTL {
            storeCachedVerdict(
                verdict,
                for: probe.key,
                ttl: cacheTTL,
                token: probe.token,
                now: Date()
            )
        }

        let finalVerdict = isTokenCurrent(probe.token, for: probe.key.deviceID) ? verdict : .unknown
        for completion in probe.completions {
            completion(finalVerdict)
        }
    }

    // MARK: - Cache & Cooldown Helpers

    private func currentToken(for deviceID: AudioObjectID) -> InvalidationToken {
        stateLock.lock()
        defer { stateLock.unlock() }
        return InvalidationToken(
            globalGeneration: globalInvalidationGeneration,
            deviceGeneration: deviceInvalidationGeneration[deviceID] ?? 0
        )
    }

    private func isTokenCurrent(_ token: InvalidationToken, for deviceID: AudioObjectID) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return globalInvalidationGeneration == token.globalGeneration
            && (deviceInvalidationGeneration[deviceID] ?? 0) == token.deviceGeneration
    }

    private func storeCachedVerdict(
        _ verdict: SignalProbeVerdict,
        for key: CacheKey,
        ttl: TimeInterval,
        token: InvalidationToken,
        now: Date
    ) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard globalInvalidationGeneration == token.globalGeneration,
              (deviceInvalidationGeneration[key.deviceID] ?? 0) == token.deviceGeneration else {
            return
        }
        cache[key] = CachedVerdictEntry(
            verdict: verdict,
            expiresAt: now.addingTimeInterval(ttl)
        )
    }

    private func recordTapFailure(now: Date) {
        stateLock.lock()
        consecutiveTapFailures += 1
        let multiplier = pow(2.0, Double(max(0, consecutiveTapFailures - 1)))
        let cooldown = min(Self.maxTapFailureCooldown, Self.baseTapFailureCooldown * multiplier)
        tapFailureCooldownUntil = now.addingTimeInterval(cooldown)
        stateLock.unlock()
    }

    private func resetTapFailureCooldown() {
        stateLock.lock()
        consecutiveTapFailures = 0
        tapFailureCooldownUntil = nil
        stateLock.unlock()
    }

    // MARK: - CoreAudio Process & Route Lookup

    private static func hasOutputStream(on deviceID: AudioObjectID, streamIndex: UInt) -> Bool {
        guard let streams = try? HALObjectQuery.objects(
            deviceID,
            selector: kAudioDevicePropertyStreams,
            scope: kAudioObjectPropertyScopeOutput
        ) else {
            return false
        }
        return streamIndex < UInt(streams.count)
    }

    private static func resolveProcessObjectIDs(
        for activeProcessIDs: Set<pid_t>,
        on deviceID: AudioObjectID
    ) -> [AudioObjectID] {
        guard !activeProcessIDs.isEmpty,
              deviceID != AudioObjectID(kAudioObjectUnknown),
              let objects = try? HALObjectQuery.objects(
                HALObjectQuery.system,
                selector: kAudioHardwarePropertyProcessObjectList
              ) else {
            return []
        }

        var matched = [AudioObjectID]()
        for objectID in objects where objectID != AudioObjectID(kAudioObjectUnknown) {
            guard let pid = try? HALObjectQuery.read(
                objectID,
                selector: kAudioProcessPropertyPID,
                initial: pid_t(0)
            ), activeProcessIDs.contains(pid) else {
                continue
            }

            let outputDevices = (try? HALObjectQuery.objects(
                objectID,
                selector: kAudioProcessPropertyDevices,
                scope: kAudioObjectPropertyScopeOutput
            )) ?? []
            let devices: [AudioObjectID]
            if outputDevices.isEmpty {
                devices = (try? HALObjectQuery.objects(
                    objectID,
                    selector: kAudioProcessPropertyDevices,
                    scope: kAudioObjectPropertyScopeGlobal
                )) ?? []
            } else {
                devices = outputDevices
            }

            if devices.contains(deviceID) {
                matched.append(objectID)
            }
        }
        return matched.sorted()
    }
}

// MARK: - CoreAudio HAL Query & Process Tap Session

private enum HALObjectQuery {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    static func read<T: BitwiseCopyable>(
        _ object: AudioObjectID,
        selector: AudioObjectPropertySelector,
        initial: T
    ) throws -> T {
        var address = address(selector)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value)
        guard status == noErr, size == MemoryLayout<T>.size else {
            throw TapError.coreAudio(operation: "read property \(selector)", status: status)
        }
        return value
    }

    static func objects(
        _ object: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) throws -> [AudioObjectID] {
        var address = address(selector, scope: scope)
        var size: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size)
        guard sizeStatus == noErr else {
            throw TapError.coreAudio(operation: "read object list size \(selector)", status: sizeStatus)
        }
        let stride = UInt32(MemoryLayout<AudioObjectID>.stride)
        guard stride > 0, size % stride == 0 else {
            throw TapError.invalidSelection
        }
        guard size > 0 else { return [] }
        var values = [AudioObjectID](repeating: 0, count: Int(size / stride))
        let status = values.withUnsafeMutableBufferPointer { buffer -> OSStatus in
            guard let base = buffer.baseAddress else { return kAudioHardwareUnspecifiedError }
            return AudioObjectGetPropertyData(object, &address, 0, nil, &size, base)
        }
        guard status == noErr, size % stride == 0, size / stride <= values.count else {
            throw TapError.coreAudio(operation: "read object list \(selector)", status: status)
        }
        return Array(values.prefix(Int(size / stride)))
    }
}

private struct TapReading {
    let observedFrames: UInt64
    let audibleFrames: UInt64
}

@available(macOS 15.0, *)
private final class ProcessTapSession {
    let sampleRate: Double
    private let format: TapPCMFormat
    private var resources: TapResources

    init(processObjectIDs: [AudioObjectID], deviceUID: String, streamIndex: UInt) throws {
        guard !processObjectIDs.isEmpty,
              !processObjectIDs.contains(AudioObjectID(kAudioObjectUnknown)),
              !deviceUID.isEmpty,
              streamIndex <= UInt(Int.max) else {
            throw TapError.invalidSelection
        }

        let description = CATapDescription(
            processes: processObjectIDs,
            deviceUID: deviceUID,
            stream: streamIndex
        )
        description.isExclusive = false
        description.isPrivate = true
        description.muteBehavior = .unmuted
        if #available(macOS 26.0, *) {
            description.isProcessRestoreEnabled = false
        }

        var resources = TapResources()
        do {
            try TapError.check("create tap", AudioHardwareCreateProcessTap(description, &resources.tapID))
            let format = try TapPCMFormat(tapID: resources.tapID)
            let composition: [String: Any] = [
                kAudioAggregateDeviceNameKey: "RateSync Process Tap Probe",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceSubDeviceListKey: [],
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString]],
                kAudioAggregateDeviceTapAutoStartKey: false,
            ]
            try TapError.check(
                "create aggregate",
                AudioHardwareCreateAggregateDevice(composition as CFDictionary, &resources.aggregateID)
            )
            let context = UnsafeMutablePointer<TapFrameMeter>.allocate(capacity: 1)
            context.initialize(to: TapFrameMeter(format: format))
            resources.context = context
            try TapError.check(
                "create I/O callback",
                AudioDeviceCreateIOProcID(resources.aggregateID, { _, _, input, _, _, _, context in
                    if let context {
                        context.assumingMemoryBound(to: TapFrameMeter.self).pointee.observe(input)
                    }
                    return noErr
                }, context, &resources.procID)
            )
            guard let procID = resources.procID else { throw TapError.missingIOProc }
            resources.attemptedStart = true
            try TapError.check("start aggregate", AudioDeviceStart(resources.aggregateID, procID))
            self.sampleRate = format.sampleRate
            self.format = format
            self.resources = resources
        } catch {
            resources.stop()
            throw error
        }
    }

    // Call takeReading and stop strictly from `probeQueue`.
    func takeReading() -> TapReading? {
        guard let context = resources.context else {
            return nil
        }
        let reading = context.pointee.drain()
        guard (try? TapPCMFormat(tapID: resources.tapID)) == format else {
            stop()
            return nil
        }
        return reading
    }

    func stop() {
        resources.stop()
    }

    deinit {
        stop()
    }
}

private enum TapError: LocalizedError {
    case invalidSelection
    case unsupportedFormat
    case missingIOProc
    case coreAudio(operation: String, status: OSStatus)

    var errorDescription: String? {
        switch self {
        case .invalidSelection:
            return "Invalid process or output device stream selection."
        case .unsupportedFormat:
            return "Process tap did not provide analyzable Float32 PCM."
        case .missingIOProc:
            return "Core Audio did not return a valid I/O callback."
        case .coreAudio(let operation, let status):
            return "\(operation): Core Audio status \(status)"
        }
    }

    static func check(_ operation: String, _ status: OSStatus) throws {
        guard status == noErr else { throw Self.coreAudio(operation: operation, status: status) }
    }
}

@available(macOS 15.0, *)
private struct TapResources {
    var tapID = AudioObjectID(kAudioObjectUnknown)
    var aggregateID = AudioObjectID(kAudioObjectUnknown)
    var procID: AudioDeviceIOProcID?
    var context: UnsafeMutablePointer<TapFrameMeter>?
    var attemptedStart = false

    mutating func stop() {
        var callbackRemoved = true
        if let procID {
            if attemptedStart { _ = AudioDeviceStop(aggregateID, procID) }
            callbackRemoved = AudioDeviceDestroyIOProcID(aggregateID, procID) == noErr
        }
        // If HAL could not remove the callback, keep its context alive for the life of the process.
        if callbackRemoved, let context {
            context.deinitialize(count: 1)
            context.deallocate()
        }
        if aggregateID != kAudioObjectUnknown { _ = AudioHardwareDestroyAggregateDevice(aggregateID) }
        if tapID != kAudioObjectUnknown { _ = AudioHardwareDestroyProcessTap(tapID) }
        self = Self()
    }
}

private struct TapPCMFormat: Equatable {
    let sampleRate: Double
    let channels: Int
    let channelsPerBuffer: Int
    let bytesPerFrame: Int
    let bufferOffset: Int

    @available(macOS 15.0, *)
    init(tapID: AudioObjectID) throws {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        let expectedSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var size = expectedSize
        try TapError.check("read tap format", AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd))

        let requiredFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
        let optionalFlags = kAudioFormatFlagIsNonInterleaved | kAudioFormatFlagIsNonMixable
        let channels = Int(asbd.mChannelsPerFrame)
        let planar = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let stride = (planar ? 1 : channels) * MemoryLayout<Float>.size
        guard size == expectedSize, asbd.mFormatID == kAudioFormatLinearPCM,
              (asbd.mFormatFlags & requiredFlags) == requiredFlags,
              (asbd.mFormatFlags & ~(requiredFlags | optionalFlags)) == 0,
              asbd.mSampleRate.isFinite, asbd.mSampleRate > 0, channels > 0,
              asbd.mBitsPerChannel == 32, asbd.mFramesPerPacket == 1,
              asbd.mBytesPerFrame == stride, asbd.mBytesPerPacket == stride,
              let bufferOffset = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers) else {
            throw TapError.unsupportedFormat
        }
        self.sampleRate = asbd.mSampleRate
        self.channels = channels
        self.channelsPerBuffer = planar ? 1 : channels
        self.bytesPerFrame = stride
        self.bufferOffset = bufferOffset
    }
}

@available(macOS 15.0, *)
private struct TapFrameMeter: ~Copyable {
    private let format: TapPCMFormat
    // High word: observed frames. Low word: audible frames. Both drain in one atomic exchange.
    private let packedFrames = Atomic<UInt64>(0)

    init(format: TapPCMFormat) {
        self.format = format
    }

    func drain() -> TapReading {
        let packed = packedFrames.exchange(0, ordering: .relaxed)
        return TapReading(observedFrames: packed >> 32, audibleFrames: packed & UInt64(UInt32.max))
    }

    func observe(_ input: UnsafePointer<AudioBufferList>) {
        let format = self.format
        let bufferCount = Int(input.pointee.mNumberBuffers)
        guard bufferCount == format.channels / format.channelsPerBuffer else { return }
        // Core Audio supplies a variable-length buffer array starting at mBuffers.
        let buffers = UnsafeRawPointer(input).advanced(by: format.bufferOffset).assumingMemoryBound(to: AudioBuffer.self)

        var frames = 0
        var sumOfSquares = 0.0
        for index in 0..<bufferCount {
            let buffer = buffers[index]
            let byteCount = Int(buffer.mDataByteSize)
            guard buffer.mNumberChannels == format.channelsPerBuffer,
                  byteCount > 0, byteCount % format.bytesPerFrame == 0,
                  let data = buffer.mData,
                  Int(bitPattern: data) % MemoryLayout<Float>.alignment == 0 else { return }
            let bufferFrames = byteCount / format.bytesPerFrame
            guard frames == 0 || frames == bufferFrames else { return }
            frames = bufferFrames

            let samples = data.assumingMemoryBound(to: Float.self)
            for i in 0..<(byteCount / MemoryLayout<Float>.size) {
                let sample = Double(samples[i])
                guard sample.isFinite else { return }
                sumOfSquares += sample * sample
            }
        }

        // Compare mean square to 10^(-55/10): -55 dBFS RMS across all frames and channels.
        let audible = sumOfSquares >= Double(frames * format.channels) * 3.162277660168379e-6
        let count = UInt64(frames)
        let increment = (count << 32) | (audible ? count : 0)
        var previous = packedFrames.load(ordering: .relaxed)
        while (previous >> 32) + count <= UInt64(UInt32.max) {
            let result = packedFrames.compareExchange(
                expected: previous, desired: previous &+ increment, ordering: .relaxed
            )
            if result.exchanged { return }
            previous = result.original
        }
        // A full window stays intact until the next drain.
    }
}
