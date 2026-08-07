import CoreAudio
import Foundation

/// Thin, typed wrapper over the CoreAudio property API. Every capture and detection
/// path goes through these helpers so the raw `AudioObjectGetPropertyData` dance
/// appears exactly once.
public enum CoreAudioProperty {
    public static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    public static func dataSize(
        _ objectID: AudioObjectID, _ address: AudioObjectPropertyAddress
    ) -> UInt32? {
        var size: UInt32 = 0
        var address = address
        let status = AudioObjectGetPropertyDataSize(objectID, &address, 0, nil, &size)
        return status == noErr ? size : nil
    }

    public static func value<T>(
        _ objectID: AudioObjectID, _ address: AudioObjectPropertyAddress, default fallback: T
    ) -> T {
        var address = address
        var value = fallback
        var size = UInt32(MemoryLayout<T>.size)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &value)
        return status == noErr ? value : fallback
    }

    public static func array<T>(
        _ objectID: AudioObjectID, _ address: AudioObjectPropertyAddress, of type: T.Type
    ) -> [T] {
        guard let size = dataSize(objectID, address), size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<T>.size
        var address = address
        var values = [T](repeating: unsafeBitCast(
            [UInt8](repeating: 0, count: MemoryLayout<T>.size), to: T.self), count: count)
        var mutableSize = size
        let status = values.withUnsafeMutableBufferPointer { pointer -> OSStatus in
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &mutableSize, pointer.baseAddress!)
        }
        guard status == noErr else { return [] }
        return Array(values.prefix(Int(mutableSize) / MemoryLayout<T>.size))
    }

    public static func objectIDs(
        _ objectID: AudioObjectID, _ address: AudioObjectPropertyAddress
    ) -> [AudioObjectID] {
        guard let size = dataSize(objectID, address), size > 0 else { return [] }
        var values = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        var mutableSize = size
        var address = address
        let status = values.withUnsafeMutableBufferPointer { pointer -> OSStatus in
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &mutableSize, pointer.baseAddress!)
        }
        guard status == noErr else { return [] }
        return values
    }

    public static func string(
        _ objectID: AudioObjectID, _ address: AudioObjectPropertyAddress
    ) -> String? {
        var address = address
        var value: CFString? = nil
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer -> OSStatus in
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, pointer)
        }
        guard status == noErr, let value else { return nil }
        return value as String
    }

    public static func bool(
        _ objectID: AudioObjectID, _ address: AudioObjectPropertyAddress
    ) -> Bool {
        value(objectID, address, default: UInt32(0)) != 0
    }
}

/// One entry of the system's audio process list (PRD 10.2). This object is exactly
/// what a `CATapDescription` needs, so detection directly names the tap target.
public struct AudioProcessInfo: Sendable, Equatable, Identifiable {
    public var id: AudioObjectID
    public var bundleID: String
    public var pid: pid_t
    public var isRunningInput: Bool
    public var isRunningOutput: Bool

    public init(
        id: AudioObjectID, bundleID: String, pid: pid_t,
        isRunningInput: Bool, isRunningOutput: Bool
    ) {
        self.id = id
        self.bundleID = bundleID
        self.pid = pid
        self.isRunningInput = isRunningInput
        self.isRunningOutput = isRunningOutput
    }
}

public enum AudioProcesses {
    public static func all() -> [AudioProcessInfo] {
        let address = CoreAudioProperty.address(kAudioHardwarePropertyProcessObjectList)
        let ids = CoreAudioProperty.objectIDs(AudioObjectID(kAudioObjectSystemObject), address)
        return ids.compactMap { info(for: $0) }
    }

    public static func info(for objectID: AudioObjectID) -> AudioProcessInfo? {
        let bundleID = CoreAudioProperty.string(
            objectID, CoreAudioProperty.address(kAudioProcessPropertyBundleID))
        let pid = CoreAudioProperty.value(
            objectID, CoreAudioProperty.address(kAudioProcessPropertyPID), default: pid_t(-1))
        guard let bundleID, !bundleID.isEmpty else { return nil }
        return AudioProcessInfo(
            id: objectID,
            bundleID: bundleID,
            pid: pid,
            isRunningInput: CoreAudioProperty.bool(
                objectID, CoreAudioProperty.address(kAudioProcessPropertyIsRunningInput)),
            isRunningOutput: CoreAudioProperty.bool(
                objectID, CoreAudioProperty.address(kAudioProcessPropertyIsRunningOutput)))
    }

    /// Processes currently holding the microphone open - the primary detection signal.
    public static func usingInput() -> [AudioProcessInfo] {
        all().filter(\.isRunningInput)
    }

    public static func process(bundleID: String) -> AudioProcessInfo? {
        all().first { $0.bundleID == bundleID }
    }

    public static var defaultInputDeviceID: AudioDeviceID {
        CoreAudioProperty.value(
            AudioObjectID(kAudioObjectSystemObject),
            CoreAudioProperty.address(kAudioHardwarePropertyDefaultInputDevice),
            default: AudioDeviceID(kAudioObjectUnknown))
    }

    public static var defaultOutputDeviceID: AudioDeviceID {
        CoreAudioProperty.value(
            AudioObjectID(kAudioObjectSystemObject),
            CoreAudioProperty.address(kAudioHardwarePropertyDefaultOutputDevice),
            default: AudioDeviceID(kAudioObjectUnknown))
    }

    public static func deviceUID(_ deviceID: AudioDeviceID) -> String? {
        CoreAudioProperty.string(deviceID, CoreAudioProperty.address(kAudioDevicePropertyDeviceUID))
    }

    public static func deviceName(_ deviceID: AudioDeviceID) -> String? {
        CoreAudioProperty.string(deviceID, CoreAudioProperty.address(kAudioObjectPropertyName))
    }

    /// Whether any process currently has the device open - the property the detection
    /// listener watches. Observing device state needs no permission (PRD 10.2).
    public static func isDeviceRunningSomewhere(_ deviceID: AudioDeviceID) -> Bool {
        CoreAudioProperty.bool(
            deviceID, CoreAudioProperty.address(kAudioDevicePropertyDeviceIsRunningSomewhere))
    }
}
