import CoreAudio
import Foundation

/// Small typed wrappers over the Core Audio property API.
enum CoreAudioHelpers {
    static func address(
        _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func defaultDevice(_ selector: AudioObjectPropertySelector) throws -> AudioDeviceID {
        var address = address(selector)
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        guard status == noErr, deviceID != kAudioObjectUnknown else {
            throw CaptureError("no default device (\(fourCC(selector))): \(status)")
        }
        return deviceID
    }

    static func deviceUID(_ deviceID: AudioDeviceID) throws -> String {
        var address = address(kAudioDevicePropertyDeviceUID)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &uid)
        guard status == noErr, let uid else { throw CaptureError("reading device UID failed: \(status)") }
        return uid.takeRetainedValue() as String
    }

    static func deviceName(_ deviceID: AudioDeviceID) -> String {
        var address = address(kAudioObjectPropertyName)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &name)
        guard status == noErr, let name else { return "device \(deviceID)" }
        return name.takeRetainedValue() as String
    }

    static func nominalSampleRate(_ deviceID: AudioDeviceID) -> Double? {
        var address = address(kAudioDevicePropertyNominalSampleRate)
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &rate)
        return status == noErr ? rate : nil
    }

    /// The Core Audio process object of a pid, or nil when the process is not an audio client.
    static func processObject(pid: pid_t) -> AudioObjectID? {
        var address = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        guard status == noErr, object != kAudioObjectUnknown else { return nil }
        return object
    }

    static func fourCC(_ value: UInt32) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((value >> $0) & 0xFF) }
        if bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) { return String(decoding: bytes, as: UTF8.self) }
        return "\(value)"
    }
}

/// Registers a Core Audio property listener block and removes it on `cancel()`.
final class PropertyListener: @unchecked Sendable {
    // @unchecked Sendable: immutable after init; the block is only used to unregister.
    private let object: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let queue: DispatchQueue
    private let block: AudioObjectPropertyListenerBlock
    private var active = false

    init?(
        object: AudioObjectID, selector: AudioObjectPropertySelector, queue: DispatchQueue,
        handler: @escaping @Sendable () -> Void
    ) {
        self.object = object
        address = CoreAudioHelpers.address(selector)
        self.queue = queue
        block = { _, _ in handler() }
        guard AudioObjectAddPropertyListenerBlock(object, &address, queue, block) == noErr else { return nil }
        active = true
    }

    func cancel() {
        guard active else { return }
        AudioObjectRemovePropertyListenerBlock(object, &address, queue, block)
        active = false
    }

    deinit { cancel() }
}
