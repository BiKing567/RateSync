//
//  ProcessTapSignalProbe.swift
//  RateSync
//

import CoreAudio
import Foundation
import Synchronization

struct TapReading {
    let observedFrames: UInt64
    let audibleFrames: UInt64
}

protocol ProcessTapSessionControlling: AnyObject {
    var sampleRate: Double { get }
    func takeReading(at nowUptime: TimeInterval) -> TapReading?
    func stop()
}

/// On-demand CoreAudio Process Tap probe that verifies whether an active
/// player process is actually emitting sustained audible PCM on the controlled
/// output device when higher-level playback status is `.unknown`.
final class ProcessTapSignalProbe: SignalActivityProbing {
    struct Environment {
        var outputStreamCount: (AudioObjectID) -> Int
        var resolveProcessObjectIDs: (Set<pid_t>, AudioObjectID) -> [AudioObjectID]
        var sessionFactory: ([AudioObjectID], String, UInt) throws -> ProcessTapSessionControlling
        var nowUptime: () -> TimeInterval

        init(
            outputStreamCount: @escaping (AudioObjectID) -> Int = { ProcessTapSignalProbe.outputStreamCount(for: $0) },
            resolveProcessObjectIDs: @escaping (Set<pid_t>, AudioObjectID) -> [AudioObjectID] = {
                ProcessTapSignalProbe.resolveProcessObjectIDs(for: $0, on: $1)
            },
            sessionFactory: @escaping ([AudioObjectID], String, UInt) throws -> ProcessTapSessionControlling = {
                try ProcessTapSession(processObjectIDs: $0, deviceUID: $1, streamIndex: $2)
            },
            nowUptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        ) {
            self.outputStreamCount = outputStreamCount
            self.resolveProcessObjectIDs = resolveProcessObjectIDs
            self.sessionFactory = sessionFactory
            self.nowUptime = nowUptime
        }
    }

    static let maxConcurrentProbes = 2
    static let normalVerdictTTL: TimeInterval = SignalProbeCacheStore.normalVerdictTTL
    static let emptyMatchCooldown: TimeInterval = SignalProbeCacheStore.emptyMatchCooldown
    static let baseTapFailureCooldown: TimeInterval = SignalProbeCacheStore.baseTapFailureCooldown
    static let maxTapFailureCooldown: TimeInterval = SignalProbeCacheStore.maxTapFailureCooldown
    static let probeWindowDuration: TimeInterval = 2.5
    static let sustainedRunMinimum: TimeInterval = 1.5
    static let quickConfirmationWindowDuration: TimeInterval = 0.50
    static let quickConfirmationRunMinimum: TimeInterval = 0.20
    static let defaultStreamIndex: UInt = 0

    private final class ActiveProbe {
        let id = UUID()
        let key: SignalProbeKey
        let mode: SignalProbeMode
        let processObjectIDs: [AudioObjectID]
        let token: SignalProbeInvalidationToken
        let session: ProcessTapSessionControlling
        let timer: DispatchSourceTimer
        let deadlineUptime: TimeInterval
        var previousUptime: TimeInterval
        var signal: SustainedSignal
        var completions: [(SignalProbeVerdict) -> Void]

        init(
            key: SignalProbeKey, mode: SignalProbeMode,
            processObjectIDs: [AudioObjectID], token: SignalProbeInvalidationToken,
            session: ProcessTapSessionControlling, timer: DispatchSourceTimer,
            startUptime: TimeInterval, deadlineUptime: TimeInterval,
            minimumRun: TimeInterval,
            completions: [(SignalProbeVerdict) -> Void]
        ) {
            self.key = key
            self.mode = mode
            self.processObjectIDs = processObjectIDs
            self.token = token
            self.session = session
            self.timer = timer
            self.previousUptime = startUptime
            self.deadlineUptime = deadlineUptime
            self.signal = SustainedSignal(sampleRate: session.sampleRate, minimumRun: minimumRun)
            self.completions = completions
        }
    }

    private let environment: Environment
    private let probeQueue = DispatchQueue(label: "com.biking.RateSync.processTapSignalProbe", qos: .userInitiated)
    private let stateLock = NSLock()
    private var cacheStore = SignalProbeCacheStore()

    // Strictly confined to `probeQueue` (except `deinit` after all references drop).
    private var activeProbes: [SignalProbeKey: ActiveProbe] = [:]
    private var pendingQueue = SignalProbePendingQueue()

    convenience init() {
        self.init(environment: Environment())
    }

    init(environment: Environment) {
        self.environment = environment
    }

    deinit {
        var orphanCompletions: [(SignalProbeVerdict) -> Void] = []
        for probe in activeProbes.values {
            probe.timer.cancel()
            probe.session.stop()
            orphanCompletions.append(contentsOf: probe.completions)
        }
        activeProbes.removeAll()
        orphanCompletions.append(contentsOf: pendingQueue.drainAll())
        for completion in orphanCompletions {
            completion(.unknown)
        }
    }

    func cachedReading(
        for bundleIdentifier: String,
        deviceID: AudioObjectID,
        activeProcessIDs: Set<pid_t>,
        nowUptime: TimeInterval
    ) -> SignalProbeReading? {
        let key = SignalProbeKey(bundleIdentifier: bundleIdentifier, deviceID: deviceID, activeProcessIDs: activeProcessIDs)
        return stateLock.withLock { cacheStore.cachedReading(for: key, nowUptime: nowUptime) }
    }

    func probeIfNeeded(
        for bundleIdentifier: String,
        deviceID: AudioObjectID,
        deviceUID: String,
        activeProcessIDs: Set<pid_t>,
        mode: SignalProbeMode,
        completion: @escaping (SignalProbeVerdict) -> Void
    ) {
        let key = SignalProbeKey(bundleIdentifier: bundleIdentifier, deviceID: deviceID, activeProcessIDs: activeProcessIDs)
        let nowUptime = environment.nowUptime()
        let (token, precheckCached) = stateLock.withLock {
            (
                cacheStore.captureToken(for: key),
                cacheStore.cachedReading(for: key, nowUptime: nowUptime, mode: mode)
            )
        }

        if let cached = precheckCached {
            probeQueue.async { [weak self] in
                guard let self, self.isTokenCurrent(token, for: key) else {
                    completion(.unknown)
                    return
                }
                completion(cached.verdict)
            }
            return
        }

        probeQueue.async { [weak self] in
            guard let self else { completion(.unknown); return }
            let nowUptime = self.environment.nowUptime()
            if let cached = self.stateLock.withLock({
                self.cacheStore.cachedReading(for: key, nowUptime: nowUptime, mode: mode)
            }) {
                let verdict = self.isTokenCurrent(token, for: key) ? cached.verdict : .unknown
                completion(verdict)
                return
            }
            guard self.isTokenCurrent(token, for: key) else { completion(.unknown); return }

            self.pruneInvalidatedActiveProbes()
            self.startNextQueuedProbe()

            if let existing = self.activeProbes[key] {
                existing.completions.append(completion)
                return
            }
            if self.activeProbes.count >= Self.maxConcurrentProbes {
                self.pendingQueue.enqueueOrCoalesce(
                    key: key,
                    deviceUID: deviceUID,
                    token: token,
                    mode: mode,
                    completion: completion
                )
                return
            }

            self.startProbe(
                key: key,
                deviceUID: deviceUID,
                token: token,
                mode: mode,
                completions: [completion],
                nowUptime: nowUptime
            )
        }
    }

    func invalidate(deviceID: AudioObjectID?) {
        stateLock.withLock { cacheStore.invalidate(deviceID: deviceID) }
        probeQueue.async { [weak self] in
            guard let self else { return }
            let cancelledQueued = self.pendingQueue.removeMatching(deviceID: deviceID)
            for completion in cancelledQueued { completion(.unknown) }
            let matchingKeys = self.activeProbes.keys.filter { deviceID == nil || $0.deviceID == deviceID }
            for key in matchingKeys {
                self.finishActiveProbe(forKey: key, verdict: .unknown, cacheResult: false, startQueued: false)
            }
            self.startNextQueuedProbe()
        }
    }

    func invalidate(bundleIdentifier: String, deviceID: AudioObjectID?) {
        stateLock.withLock { cacheStore.invalidate(bundleIdentifier: bundleIdentifier, deviceID: deviceID) }
        probeQueue.async { [weak self] in
            guard let self else { return }
            let cancelledQueued = self.pendingQueue.removeMatching(bundleIdentifier: bundleIdentifier, deviceID: deviceID)
            for completion in cancelledQueued { completion(.unknown) }
            let matchingKeys = self.activeProbes.keys.filter {
                $0.bundleIdentifier == bundleIdentifier && (deviceID == nil || $0.deviceID == deviceID)
            }
            for key in matchingKeys {
                self.finishActiveProbe(forKey: key, verdict: .unknown, cacheResult: false, startQueued: false)
            }
            self.startNextQueuedProbe()
        }
    }

    // MARK: - Probe Lifecycle (probeQueue)

    private func pruneInvalidatedActiveProbes() {
        let staleKeys = activeProbes.compactMap { key, probe in
            isTokenCurrent(probe.token, for: probe.key) ? nil : key
        }
        for key in staleKeys {
            finishActiveProbe(forKey: key, verdict: .unknown, cacheResult: false, startQueued: false)
        }
    }

    private func startProbe(
        key: SignalProbeKey,
        deviceUID: String,
        token: SignalProbeInvalidationToken,
        mode: SignalProbeMode,
        completions: [(SignalProbeVerdict) -> Void],
        nowUptime: TimeInterval
    ) {
        let failUnknown: (Bool) -> Void = { shouldCache in
            if shouldCache {
                _ = self.stateLock.withLock {
                    self.cacheStore.recordVerdict(
                        .unknown, for: key, token: token,
                        ttlOverride: SignalProbeCacheStore.emptyMatchCooldown,
                        isCooldown: true,
                        nowUptime: nowUptime
                    )
                }
            }
            for completion in completions { completion(.unknown) }
        }

        guard !key.bundleIdentifier.isEmpty,
              key.deviceID != AudioObjectID(kAudioObjectUnknown),
              !deviceUID.isEmpty,
              !key.activeProcessIDs.isEmpty else {
            failUnknown(!key.bundleIdentifier.isEmpty && key.deviceID != AudioObjectID(kAudioObjectUnknown))
            return
        }

        let streamCount = environment.outputStreamCount(key.deviceID)
        guard streamCount == 1 else {
            RateSyncLog.switching.info("[ProcessTapProbe] device \(key.deviceID) has \(streamCount) output streams (expected 1), returning unknown")
            failUnknown(true)
            return
        }

        let processObjectIDs = environment.resolveProcessObjectIDs(key.activeProcessIDs, key.deviceID)
        guard !processObjectIDs.isEmpty else {
            RateSyncLog.switching.info("[ProcessTapProbe] no matching CoreAudio process object for \(key.bundleIdentifier, privacy: .public) on device \(key.deviceID)")
            failUnknown(true)
            return
        }

        let session: ProcessTapSessionControlling
        do {
            session = try environment.sessionFactory(processObjectIDs, deviceUID, Self.defaultStreamIndex)
        } catch {
            stateLock.withLock { cacheStore.recordTapFailure(nowUptime: nowUptime) }
            RateSyncLog.switching.error("[ProcessTapProbe] failed to create tap for \(key.bundleIdentifier, privacy: .public) on device \(key.deviceID): \(error.localizedDescription, privacy: .public)")
            for completion in completions { completion(.unknown) }
            return
        }

        stateLock.withLock { cacheStore.clearTapFailure() }
        let startUptime = environment.nowUptime()
        _ = session.takeReading(at: startUptime)

        let windowDuration: TimeInterval
        let minimumRun: TimeInterval
        switch mode {
        case .sustained:
            windowDuration = Self.probeWindowDuration
            minimumRun = Self.sustainedRunMinimum
        case .quickConfirmation:
            windowDuration = Self.quickConfirmationWindowDuration
            minimumRun = Self.quickConfirmationRunMinimum
        }

        let timer = DispatchSource.makeTimerSource(queue: probeQueue)
        let probe = ActiveProbe(
            key: key, mode: mode, processObjectIDs: processObjectIDs, token: token, session: session,
            timer: timer, startUptime: startUptime, deadlineUptime: startUptime + windowDuration,
            minimumRun: minimumRun, completions: completions
        )
        let probeID = probe.id
        activeProbes[key] = probe
        timer.schedule(deadline: .now() + SustainedSignal.windowLength, repeating: SustainedSignal.windowLength)
        timer.setEventHandler { [weak self] in self?.handleProbeTick(forKey: key, probeID: probeID) }
        timer.resume()
    }

    private func startNextQueuedProbe() {
        while activeProbes.count < Self.maxConcurrentProbes, let next = pendingQueue.popFirst() {
            let nowUptime = environment.nowUptime()
            if let existing = activeProbes[next.key] {
                if isTokenCurrent(next.token, for: next.key), isTokenCurrent(existing.token, for: existing.key) {
                    existing.completions.append(contentsOf: next.completions)
                } else {
                    for completion in next.completions { completion(.unknown) }
                }
                continue
            }
            if let cached = stateLock.withLock({
                cacheStore.cachedReading(for: next.key, nowUptime: nowUptime, mode: next.mode)
            }) {
                let verdict = isTokenCurrent(next.token, for: next.key) ? cached.verdict : .unknown
                for completion in next.completions { completion(verdict) }
                continue
            }
            guard isTokenCurrent(next.token, for: next.key) else {
                for completion in next.completions { completion(.unknown) }
                continue
            }
            startProbe(
                key: next.key,
                deviceUID: next.deviceUID,
                token: next.token,
                mode: next.mode,
                completions: next.completions,
                nowUptime: nowUptime
            )
        }
    }

    private func handleProbeTick(forKey key: SignalProbeKey, probeID: UUID) {
        guard let probe = activeProbes[key], probe.id == probeID else { return }
        guard isTokenCurrent(probe.token, for: probe.key) else {
            finishActiveProbe(forKey: key, verdict: .unknown, cacheResult: false)
            return
        }

        let nowUptime = environment.nowUptime()
        let elapsed = nowUptime - probe.previousUptime
        probe.previousUptime = nowUptime

        guard let reading = probe.session.takeReading(at: nowUptime) else {
            RateSyncLog.switching.info("[ProcessTapProbe] tap format changed or stopped for \(probe.key.bundleIdentifier, privacy: .public), invalidating probe")
            finishActiveProbe(forKey: key, verdict: .unknown, cacheResult: false)
            return
        }

        guard environment.resolveProcessObjectIDs(probe.key.activeProcessIDs, probe.key.deviceID) == probe.processObjectIDs else {
            RateSyncLog.switching.info("[ProcessTapProbe] process route changed mid-probe for \(probe.key.bundleIdentifier, privacy: .public)")
            finishActiveProbe(forKey: key, verdict: .unknown, cacheResult: false)
            return
        }

        _ = probe.signal.observe(SignalWindow(observedFrames: reading.observedFrames, audibleFrames: reading.audibleFrames, elapsed: elapsed))
        if probe.signal.isSustained {
            RateSyncLog.switching.info("[ProcessTapProbe] sustained audible signal detected for \(probe.key.bundleIdentifier, privacy: .public) on device \(probe.key.deviceID)")
            finishActiveProbe(forKey: key, verdict: .sustainedAudible, cacheResult: true)
        } else if nowUptime >= probe.deadlineUptime {
            let requiredValidWindows = probe.mode == .quickConfirmation ? 2 : 4
            let verdict: SignalProbeVerdict = (probe.signal.validWindows >= requiredValidWindows && probe.signal.longestAudibleTime == 0) ? .silent : .unknown
            RateSyncLog.switching.info("[ProcessTapProbe] window completed for \(probe.key.bundleIdentifier, privacy: .public) validWindows=\(probe.signal.validWindows) longest=\(probe.signal.longestAudibleTime, privacy: .public) verdict=\(String(describing: verdict), privacy: .public)")
            finishActiveProbe(forKey: key, verdict: verdict, cacheResult: true)
        }
    }

    private func finishActiveProbe(
        forKey key: SignalProbeKey,
        verdict: SignalProbeVerdict,
        cacheResult: Bool,
        startQueued: Bool = true
    ) {
        guard let probe = activeProbes.removeValue(forKey: key) else { return }
        probe.timer.cancel()
        probe.session.stop()

        let nowUptime = environment.nowUptime()
        if cacheResult {
            _ = stateLock.withLock {
                cacheStore.recordVerdict(verdict, for: probe.key, token: probe.token, nowUptime: nowUptime)
            }
        }
        let finalVerdict = isTokenCurrent(probe.token, for: probe.key) ? verdict : .unknown
        for completion in probe.completions { completion(finalVerdict) }
        if startQueued {
            startNextQueuedProbe()
        }
    }

    // MARK: - Lock Helpers

    private func isTokenCurrent(_ token: SignalProbeInvalidationToken, for key: SignalProbeKey) -> Bool {
        stateLock.withLock { cacheStore.isTokenCurrent(token, for: key) }
    }

    // MARK: - CoreAudio Process & Route Lookup

    private static func outputStreamCount(for deviceID: AudioObjectID) -> Int {
        CoreAudioHAL.objectIDs(deviceID, selector: kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)?.count ?? 0
    }

    private static func resolveProcessObjectIDs(for activeProcessIDs: Set<pid_t>, on deviceID: AudioObjectID) -> [AudioObjectID] {
        guard !activeProcessIDs.isEmpty,
              deviceID != AudioObjectID(kAudioObjectUnknown),
              let objects = CoreAudioHAL.objectIDs(CoreAudioHAL.systemObject, selector: kAudioHardwarePropertyProcessObjectList) else {
            return []
        }
        return objects.filter { objectID in
            guard objectID != AudioObjectID(kAudioObjectUnknown),
                  let pid = CoreAudioHAL.read(objectID, selector: kAudioProcessPropertyPID, initial: pid_t(0)).value,
                  activeProcessIDs.contains(pid),
                  (CoreAudioHAL.read(objectID, selector: kAudioProcessPropertyIsRunningOutput, initial: UInt32(0)).value ?? 0) > 0,
                  let outputDevices = CoreAudioHAL.objectIDs(objectID, selector: kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput) else {
                return false
            }
            return outputDevices.contains(deviceID)
        }.sorted()
    }
}

// MARK: - Process Tap Session

@available(macOS 15.0, *)
private final class ProcessTapSession: ProcessTapSessionControlling {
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

        let description = CATapDescription(processes: processObjectIDs, deviceUID: deviceUID, stream: streamIndex)
        description.isExclusive = false
        description.isPrivate = true
        description.muteBehavior = .unmuted
        if #available(macOS 26.0, *) { description.isProcessRestoreEnabled = false }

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
            try TapError.check("create aggregate", AudioHardwareCreateAggregateDevice(composition as CFDictionary, &resources.aggregateID))
            let context = UnsafeMutablePointer<TapFrameMeter>.allocate(capacity: 1)
            context.initialize(to: TapFrameMeter(format: format))
            resources.context = context
            try TapError.check("create I/O callback", AudioDeviceCreateIOProcID(resources.aggregateID, { _, _, input, _, _, _, context in
                context?.assumingMemoryBound(to: TapFrameMeter.self).pointee.observe(input)
                return noErr
            }, context, &resources.procID))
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
    func takeReading(at nowUptime: TimeInterval) -> TapReading? {
        _ = nowUptime
        guard let context = resources.context else { return nil }
        let reading = context.pointee.drain()
        guard (try? TapPCMFormat(tapID: resources.tapID)) == format else {
            stop()
            return nil
        }
        return reading
    }

    func stop() { resources.stop() }
    deinit { stop() }
}

private enum TapError: LocalizedError {
    case invalidSelection, unsupportedFormat, missingIOProc
    case coreAudio(operation: String, status: OSStatus)

    var errorDescription: String? {
        switch self {
        case .invalidSelection: "Invalid process or output device stream selection."
        case .unsupportedFormat: "Process tap did not provide analyzable Float32 PCM."
        case .missingIOProc: "Core Audio did not return a valid I/O callback."
        case .coreAudio(let operation, let status): "\(operation): Core Audio status \(status)"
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
        let (status, asbd) = CoreAudioHAL.read(tapID, selector: kAudioTapPropertyFormat, initial: AudioStreamBasicDescription())
        try TapError.check("read tap format", status)
        guard let asbd else { throw TapError.unsupportedFormat }

        let requiredFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
        let optionalFlags = kAudioFormatFlagIsNonInterleaved | kAudioFormatFlagIsNonMixable
        let channels = Int(asbd.mChannelsPerFrame)
        let planar = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let stride = (planar ? 1 : channels) * MemoryLayout<Float>.size
        guard asbd.mFormatID == kAudioFormatLinearPCM,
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

    init(format: TapPCMFormat) { self.format = format }

    func drain() -> TapReading {
        let packed = packedFrames.exchange(0, ordering: .relaxed)
        return TapReading(observedFrames: packed >> 32, audibleFrames: packed & UInt64(UInt32.max))
    }

    func observe(_ input: UnsafePointer<AudioBufferList>) {
        let format = self.format
        let bufferCount = Int(input.pointee.mNumberBuffers)
        guard bufferCount == format.channels / format.channelsPerBuffer else { return }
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
            let result = packedFrames.compareExchange(expected: previous, desired: previous &+ increment, ordering: .relaxed)
            if result.exchanged { return }
            previous = result.original
        }
    }
}
