//
//  CoreAudioDeviceController.swift
//  RateSync
//

import Foundation
import Combine
import CoreAudio
import SimplyCoreAudio

/// Encapsulates SimplyCoreAudio ownership, stream format caching, HAL device
/// notifications, and serialized `dacWriteQueue` write/readback execution.
final class CoreAudioDeviceController {
    private let coreAudio = SimplyCoreAudio()
    private let processQueue: DispatchQueue
    private let dacWriteQueue: DispatchQueue
    private let processQueueKey = DispatchSpecificKey<Void>()

    private var cancellables = Set<AnyCancellable>()
    private var cachedDeviceFormats: (deviceID: AudioObjectID, nominalRates: [Float64], formats: [AudioStreamBasicDescription])?
    private var pendingDirectFormatWrite: (id: UUID, work: DispatchWorkItem)?

    init(processQueue: DispatchQueue, dacWriteQueue: DispatchQueue) {
        self.processQueue = processQueue
        self.dacWriteQueue = dacWriteQueue
        processQueue.setSpecific(key: processQueueKey, value: ())
    }

    deinit {
        pendingDirectFormatWrite?.work.cancel()
    }

    var allOutputDevices: [AudioDevice] {
        coreAudio.allOutputDevices
    }

    var defaultOutputDevice: AudioDevice? {
        coreAudio.defaultOutputDevice
    }

    var isDirectWritePending: Bool {
        pendingDirectFormatWrite != nil
    }

    func observeDeviceEvents(
        onDeviceListChanged: @escaping ([AudioDevice]) -> Void,
        onDefaultDeviceChanged: @escaping (AudioDevice?) -> Void,
        onDeviceRateOrStreamChanged: @escaping (_ deviceID: AudioObjectID, _ deviceUID: String?) -> Void
    ) {
        cancellables.removeAll()

        NotificationCenter.default.publisher(for: .deviceListChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.invalidateFormatCache()
                onDeviceListChanged(self.coreAudio.allOutputDevices)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .defaultOutputDeviceChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                onDefaultDeviceChanged(self.coreAudio.defaultOutputDevice)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .deviceNominalSampleRateDidChange)
            .sink { [weak self] notification in
                guard let self,
                      let device = notification.object as? AudioDevice else { return }
                self.processQueue.async { [weak self] in
                    guard let self else { return }
                    self.clearCachedFormatsIfMatching(deviceID: device.id)
                    onDeviceRateOrStreamChanged(device.id, device.uid)
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .streamPhysicalFormatDidChange)
            .sink { [weak self] notification in
                guard let self,
                      let stream = notification.object as? AudioStream,
                      stream.scope == .output else { return }
                self.processQueue.async { [weak self] in
                    guard let self, let owningDevice = stream.owningDevice else { return }
                    self.clearCachedFormatsIfMatching(deviceID: owningDevice.id)
                    onDeviceRateOrStreamChanged(owningDevice.id, owningDevice.uid)
                }
            }
            .store(in: &cancellables)
    }

    func invalidateFormatCache(for deviceID: AudioObjectID? = nil) {
        onProcessQueue { [weak self] in
            self?.clearCachedFormatsIfMatching(deviceID: deviceID)
        }
    }

    func outputStreamPhysicalFormat(for device: AudioDevice?) -> AudioStreamBasicDescription? {
        device?.streams(scope: .output)?.first?.physicalFormat
    }

    func outputBitDepth(for device: AudioDevice?) -> Int? {
        outputStreamPhysicalFormat(for: device)
            .map { Int($0.mBitsPerChannel) }
            .flatMap { $0 > 0 ? $0 : nil }
    }

    func supportedSampleRates(for device: AudioDevice) -> [Float64]? {
        if let cached = cachedDeviceFormats, cached.deviceID == device.id {
            return cached.nominalRates
        }
        guard let rates = device.nominalSampleRates else { return nil }
        let _ = formats(for: device, supportedRates: rates)
        return rates
    }

    func formats(for device: AudioDevice, supportedRates: [Float64]? = nil) -> [AudioStreamBasicDescription]? {
        if let cached = cachedDeviceFormats, cached.deviceID == device.id {
            return cached.formats
        }
        let streams = device.streams(scope: .output)
        guard let rangedFormats = streams?.first?.availablePhysicalFormats else { return nil }
        let rates = supportedRates ?? device.nominalSampleRates ?? []
        let expanded = AudioFormatSelector.expandRangedFormats(rangedFormats, supportedSampleRates: rates)
        cachedDeviceFormats = (device.id, rates, expanded)
        return expanded
    }

    func cancelPendingDirectWrite() {
        onProcessQueue { [weak self] in
            self?.pendingDirectFormatWrite?.work.cancel()
            self?.pendingDirectFormatWrite = nil
        }
    }

    /// Some USB drivers acknowledge the write before publishing the new
    /// stream format. Retry only readback, without blocking or writing twice.
    func performFormatWrite(
        _ change: DeviceFormatChange,
        readbackAttempt: Int = 0,
        isStillCurrent: @escaping () -> Bool,
        canRetry: @escaping () -> Bool = { true },
        assignWork: @escaping (DispatchWorkItem) -> Void,
        completion: @escaping (Bool) -> Void
    ) {
        let work = DispatchWorkItem { [weak self] in
            let accepted = readbackAttempt > 0 || change.write()
            let applied = accepted && change.isApplied()
            self?.processQueue.async { [weak self] in
                guard let self, isStillCurrent() else { return }
                if DACSwitchPolicy.shouldRetryReadback(accepted: accepted, applied: applied, attempt: readbackAttempt),
                   canRetry() {
                    self.performFormatWrite(
                        change,
                        readbackAttempt: readbackAttempt + 1,
                        isStillCurrent: isStillCurrent,
                        canRetry: canRetry,
                        assignWork: assignWork,
                        completion: completion
                    )
                } else {
                    completion(applied)
                }
            }
        }
        assignWork(work)
        if readbackAttempt == 0 {
            dacWriteQueue.async(execute: work)
        } else {
            dacWriteQueue.asyncAfter(deadline: .now() + DACSwitchPolicy.readbackInterval, execute: work)
        }
    }

    func performDirectFormatWrite(
        _ change: DeviceFormatChange,
        isStillCurrent: @escaping () -> Bool,
        completion: @escaping (Bool) -> Void
    ) {
        onProcessQueue { [weak self] in
            guard let self else { return }
            self.pendingDirectFormatWrite?.work.cancel()
            self.pendingDirectFormatWrite = nil
            let writeID = UUID()
            self.performFormatWrite(
                change,
                isStillCurrent: { [weak self] in
                    guard let self else { return false }
                    let current = self.pendingDirectFormatWrite?.id == writeID && isStillCurrent()
                    if !current, self.pendingDirectFormatWrite?.id == writeID {
                        self.pendingDirectFormatWrite = nil
                    }
                    return current
                },
                assignWork: { [weak self] work in
                    self?.pendingDirectFormatWrite = (id: writeID, work: work)
                },
                completion: { [weak self] applied in
                    guard let self else { return }
                    if self.pendingDirectFormatWrite?.id == writeID {
                        self.pendingDirectFormatWrite = nil
                    }
                    completion(applied)
                }
            )
        }
    }

    private func clearCachedFormatsIfMatching(deviceID: AudioObjectID?) {
        if deviceID == nil || cachedDeviceFormats?.deviceID == deviceID {
            cachedDeviceFormats = nil
        }
    }

    private func onProcessQueue(_ block: @escaping () -> Void) {
        if DispatchQueue.getSpecific(key: processQueueKey) != nil {
            block()
        } else {
            processQueue.async(execute: block)
        }
    }
}

enum CoreAudioHAL {
    static let systemObject = AudioObjectID(kAudioObjectSystemObject)

    static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func read<T: BitwiseCopyable>(
        _ object: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        initial: T
    ) -> (status: OSStatus, value: T?) {
        var addr = address(selector, scope: scope)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value)
        return (status, status == noErr && size == MemoryLayout<T>.size ? value : nil)
    }

    static func readCFString(
        _ object: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> String? {
        var addr = address(selector, scope: scope)
        var ref: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &ref) == noErr, let ref else { return nil }
        return ref.takeRetainedValue() as String
    }

    static func objectIDs(
        _ object: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> [AudioObjectID]? {
        var addr = address(selector, scope: scope)
        var size: UInt32 = 0
        let stride = UInt32(MemoryLayout<AudioObjectID>.stride)
        guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, stride > 0, size % stride == 0 else {
            return nil
        }
        guard size > 0 else { return [] }
        var values = [AudioObjectID](repeating: 0, count: Int(size / stride))
        let status = values.withUnsafeMutableBufferPointer { buffer -> OSStatus in
            guard let base = buffer.baseAddress else { return kAudioHardwareUnspecifiedError }
            return AudioObjectGetPropertyData(object, &addr, 0, nil, &size, base)
        }
        guard status == noErr, size % stride == 0, size / stride <= values.count else { return nil }
        return Array(values.prefix(Int(size / stride)))
    }

    @discardableResult
    static func addListener(
        _ object: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        queue: DispatchQueue,
        block: @escaping AudioObjectPropertyListenerBlock
    ) -> AudioObjectPropertyAddress? {
        var addr = address(selector, scope: scope)
        return AudioObjectAddPropertyListenerBlock(object, &addr, queue, block) == noErr ? addr : nil
    }

    static func removeListeners(
        on object: AudioObjectID,
        _ listeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)],
        queue: DispatchQueue
    ) {
        for (var addr, block) in listeners {
            AudioObjectRemovePropertyListenerBlock(object, &addr, queue, block)
        }
    }
}
