import CoreAudio
import Foundation
import Synchronization

enum ProbeError: LocalizedError {
    case usage
    case coreAudio(step: String, status: OSStatus)
    case routeUnavailable
    case streamUnavailable(index: UInt, count: Int)

    var errorDescription: String? {
        switch self {
        case .usage:
            return "用法：ratesync-process-tap list | netease [输出流编号] | qq [输出流编号]"
        case .coreAudio(let step, let status):
            return "\(step)：Core Audio 错误 \(status)"
        case .routeUnavailable:
            return "读不到默认输出设备及其格式。"
        case .streamUnavailable(let index, let count):
            return "找不到输出流 \(index)，当前设备有 \(count) 个输出流（编号从 0 开始）。"
        }
    }
}

enum ProbePlayer: String, CaseIterable {
    case netease
    case qq

    var bundleID: String {
        switch self {
        case .netease: return "com.netease.163music"
        case .qq: return "com.tencent.QQMusicMac"
        }
    }
}

struct ProbeProcess: Hashable {
    let objectID: AudioObjectID
    let pid: pid_t
}

struct ProbeRoute: Equatable {
    let deviceID: AudioObjectID
    let deviceUID: String
    let streamID: AudioObjectID
    let streamCount: Int
    let nominalRate: Double
    let bitsPerChannel: UInt32

    static func read(streamIndex: UInt) throws -> ProbeRoute {
        let device = try HALProbe.read(
            HALProbe.system, selector: kAudioHardwarePropertyDefaultOutputDevice, initial: AudioObjectID(0)
        )
        guard device != kAudioObjectUnknown else { throw ProbeError.routeUnavailable }
        let streams = try HALProbe.objects(device, selector: kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        guard streamIndex < UInt(streams.count) else {
            throw ProbeError.streamUnavailable(index: streamIndex, count: streams.count)
        }
        let streamID = streams[Int(streamIndex)]
        let format = try HALProbe.read(streamID, selector: kAudioStreamPropertyPhysicalFormat, initial: AudioStreamBasicDescription())
        let rate = try HALProbe.read(device, selector: kAudioDevicePropertyNominalSampleRate, initial: Float64(0))
        let uid = try HALProbe.string(device, selector: kAudioDevicePropertyDeviceUID)
        guard rate.isFinite, rate > 0, let uid, !uid.isEmpty else { throw ProbeError.routeUnavailable }
        return ProbeRoute(
            deviceID: device, deviceUID: uid, streamID: streamID, streamCount: streams.count,
            nominalRate: rate, bitsPerChannel: format.mBitsPerChannel
        )
    }

    func playersOnDevice() throws -> [ProbePlayer: Set<ProbeProcess>] {
        let objects = try HALProbe.objects(HALProbe.system, selector: kAudioHardwarePropertyProcessObjectList)
        var players: [ProbePlayer: Set<ProbeProcess>] = [:]
        for object in objects {
            guard let bundle = try? HALProbe.string(object, selector: kAudioProcessPropertyBundleID),
                  let player = ProbePlayer.allCases.first(where: { $0.bundleID == bundle }) else { continue }
            let routes = try HALProbe.objects(object, selector: kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput)
            guard routes.contains(deviceID) else { continue }
            let pid = try HALProbe.read(object, selector: kAudioProcessPropertyPID, initial: pid_t(0))
            guard pid > 0 else { continue }
            players[player, default: []].insert(ProbeProcess(objectID: object, pid: pid))
        }
        return players
    }
}

enum HALProbe {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
        -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func read<T: BitwiseCopyable>(
        _ object: AudioObjectID, selector: AudioObjectPropertySelector, initial: T
    ) throws -> T {
        var address = address(selector)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value)
        guard status == noErr, size == MemoryLayout<T>.size else {
            throw ProbeError.coreAudio(step: "读取属性 \(selector)", status: status)
        }
        return value
    }

    static func string(_ object: AudioObjectID, selector: AudioObjectPropertySelector) throws -> String? {
        let value = try read(object, selector: selector, initial: Optional<Unmanaged<CFString>>.none)
        return value.map { $0.takeRetainedValue() as String }
    }

    static func objects(
        _ object: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) throws -> [AudioObjectID] {
        var address = address(selector, scope: scope)
        var size: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size)
        guard sizeStatus == noErr else {
            throw ProbeError.coreAudio(step: "读取对象列表长度 \(selector)", status: sizeStatus)
        }
        let stride = UInt32(MemoryLayout<AudioObjectID>.stride)
        guard size % stride == 0 else { throw ProbeError.routeUnavailable }
        guard size > 0 else { return [] }
        var values = [AudioObjectID](repeating: 0, count: Int(size / stride))
        let status = values.withUnsafeMutableBufferPointer { buffer -> OSStatus in
            guard let base = buffer.baseAddress else { return kAudioHardwareUnspecifiedError }
            return AudioObjectGetPropertyData(object, &address, 0, nil, &size, base)
        }
        guard status == noErr, size % stride == 0, size / stride <= values.count else {
            throw ProbeError.coreAudio(step: "读取对象列表 \(selector)", status: status)
        }
        return Array(values.prefix(Int(size / stride)))
    }
}

final class DefaultOutputWatch {
    private let queue = DispatchQueue(label: "RateSync.ProcessTapProbe.route")
    private var address: AudioObjectPropertyAddress {
        HALProbe.address(kAudioHardwarePropertyDefaultOutputDevice)
    }
    private let listener: AudioObjectPropertyListenerBlock

    init() throws {
        let flag = Flag()
        listener = { _, _ in flag.changed.store(true, ordering: .relaxed) }
        self.flag = flag
        var address = address
        let status = AudioObjectAddPropertyListenerBlock(HALProbe.system, &address, queue, listener)
        guard status == noErr else {
            throw ProbeError.coreAudio(step: "监听默认输出变化", status: status)
        }
    }

    private final class Flag: Sendable {
        let changed = Atomic(false)
    }
    private let flag: Flag

    var didChange: Bool { queue.sync { flag.changed.load(ordering: .relaxed) } }

    deinit {
        var address = address
        AudioObjectRemovePropertyListenerBlock(HALProbe.system, &address, queue, listener)
    }
}
