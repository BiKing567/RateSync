import CoreAudio
import Foundation
import Synchronization

struct TapReading {
    let observedFrames: UInt64
    let audibleFrames: UInt64
}

@available(macOS 15.0, *)
final class ProcessTapSession {
    let sampleRate: Double
    private let format: TapPCMFormat
    private var resources: TapResources

    init(processObjectIDs: [AudioObjectID], deviceUID: String, streamIndex: UInt) throws {
        guard !processObjectIDs.isEmpty,
              !processObjectIDs.contains(kAudioObjectUnknown),
              !deviceUID.isEmpty, streamIndex <= UInt(Int.max) else {
            throw TapError.invalidSelection
        }

        let description = CATapDescription(
            processes: processObjectIDs, deviceUID: deviceUID, stream: streamIndex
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
                "create aggregate", AudioHardwareCreateAggregateDevice(composition as CFDictionary, &resources.aggregateID)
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

    // Call takeReading and stop from the same control thread. Readings drain the current window.
    func takeReading() -> TapReading {
        guard let context = resources.context else {
            return TapReading(observedFrames: 0, audibleFrames: 0)
        }
        let reading = context.pointee.drain()
        guard (try? TapPCMFormat(tapID: resources.tapID)) == format else {
            stop()
            return TapReading(observedFrames: 0, audibleFrames: 0)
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
            return "没有有效的进程或 DAC 输出流。"
        case .unsupportedFormat:
            return "Tap 没有提供可分析的 Float32 PCM。"
        case .missingIOProc:
            return "Core Audio 没有返回有效的读取回调。"
        case .coreAudio(let operation, let status):
            return "\(operation)：Core Audio 错误 \(status)"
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
