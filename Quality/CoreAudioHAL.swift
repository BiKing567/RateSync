//
//  CoreAudioHAL.swift
//  RateSync
//

import CoreAudio
import Foundation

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
