// DarkoAudio — Core Audio for the remote mic: the Mac's inputs and its default one, the virtual microphone's device, and
// what changes about either.
//
// Copyright 2026 darko-display contributors. Licensed under the Apache License, Version 2.0 (see LICENSE).

#if os(macOS)
import CoreAudio
import DarkoMicRingBuffer
public import Foundation

/// One Core Audio object's properties.
struct CoreAudioObject {
    static let system = CoreAudioObject(id: AudioObjectID(kAudioObjectSystemObject))

    var id: AudioObjectID

    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    /// The property over `value`, which gives its type; nil when the object doesn't have it.
    func read<T: BitwiseCopyable>(_ selector: AudioObjectPropertySelector,
                                  _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                                  into value: T) -> T? {
        var address = Self.address(selector, scope), value = value
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    func flag(_ selector: AudioObjectPropertySelector) -> Bool { read(selector, into: UInt32(0)) ?? 0 != 0 }

    /// A CFString or CFDictionary the caller owns.
    func object<T: AnyObject>(_ selector: AudioObjectPropertySelector, as type: T.Type) -> T? {
        var address = Self.address(selector)
        var value: Unmanaged<CFTypeRef>?
        var size = UInt32(MemoryLayout<Unmanaged<CFTypeRef>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as? T
    }

    func ids(_ selector: AudioObjectPropertySelector,
             _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var address = Self.address(selector, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var list = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &list) == noErr else { return [] }
        return Array(list.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    func write<T: BitwiseCopyable>(_ selector: AudioObjectPropertySelector, _ value: T,
                                   scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> OSStatus {
        var address = Self.address(selector, scope), value = value
        return AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<T>.size), &value)
    }

    /// A property whose data is one CF object.
    func write(_ selector: AudioObjectPropertySelector, object: CFTypeRef) -> OSStatus {
        withExtendedLifetime(object) { write(selector, Unmanaged.passUnretained(object).toOpaque()) }
    }

    static func device(uid: String) -> CoreAudioObject? {
        var address = address(kAudioHardwarePropertyTranslateUIDToDevice)
        var id = AudioObjectID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioObjectID>.size)
        let name = uid as CFString
        let status = withExtendedLifetime(name) {
            var qualifier = Unmanaged.passUnretained(name).toOpaque()
            return AudioObjectGetPropertyData(system.id, &address, UInt32(MemoryLayout.size(ofValue: qualifier)), &qualifier,
                                              &size, &id)
        }
        return status == noErr && id != kAudioObjectUnknown ? CoreAudioObject(id: id) : nil
    }

    var uid: String? { object(kAudioDevicePropertyDeviceUID, as: NSString.self) as String? }
    var name: String { object(kAudioObjectPropertyName, as: NSString.self) as String? ?? "" }
    /// Some app runs it, for its sound or its microphone.
    var isRunningSomewhere: Bool { flag(kAudioDevicePropertyDeviceIsRunningSomewhere) }

    /// An app records from it. A device with outputs too (a USB interface, a headset) also runs while it only plays:
    /// then the apps recording say which devices they record from.
    var isRecordedFrom: Bool {
        guard isRunningSomewhere else { return false }
        guard !ids(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput).isEmpty else { return true }
        return Self.system.ids(kAudioHardwarePropertyProcessObjectList).map(CoreAudioObject.init).contains {
            $0.flag(kAudioProcessPropertyIsRunningInput)
                && $0.ids(kAudioProcessPropertyDevices, kAudioObjectPropertyScopeInput).contains(id)
        }
    }
}

/// The Mac's own inputs.
@MainActor
public final class CoreAudioDefaultInputSystem: DefaultInputSystem {
    public init() {}

    public var inputDevices: [AudioInputDevice] {
        CoreAudioObject.system.ids(kAudioHardwarePropertyDevices).map(CoreAudioObject.init).compactMap { device in
            guard !device.ids(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput).isEmpty,
                  let uid = device.uid else { return nil }
            return AudioInputDevice(uid: uid, name: device.name, isRecording: device.isRecordedFrom)
        }
    }

    public var defaultInputUID: String? {
        CoreAudioObject.system.read(kAudioHardwarePropertyDefaultInputDevice, into: AudioObjectID(0))
            .flatMap { $0 == kAudioObjectUnknown ? nil : CoreAudioObject(id: $0).uid }
    }

    public func setDefaultInput(uid: String) -> Bool {
        guard let device = CoreAudioObject.device(uid: uid) else { return false }
        return CoreAudioObject.system.write(kAudioHardwarePropertyDefaultInputDevice, device.id) == noErr
    }
}

/// "Darko Microphone", while its driver is installed and loaded.
public struct DarkoMicDevice: DarkoMicSink {
    public static let uid = DARKO_MIC_DEVICE_UID

    let id: AudioObjectID

    /// Nil without the driver.
    public init?() {
        guard let device = CoreAudioObject.device(uid: Self.uid) else { return nil }
        id = device.id
    }

    /// An app on this Mac records from it.
    public var isListening: Bool { CoreAudioObject(id: id).isRunningSomewhere }

    public func feed(_ data: Data) -> OSStatus {
        CoreAudioObject(id: id).write(AudioObjectPropertySelector(kDarkoMicPropertyFeed), object: data as CFData)
    }

    public func stop() -> OSStatus {
        CoreAudioObject(id: id).write(AudioObjectPropertySelector(kDarkoMicPropertyStop), object: Data() as CFData)
    }

    /// Every device of this Mac an app plays to or records from now, by name: restarting Core Audio cuts them off.
    public static var devicesInUse: [String] {
        CoreAudioObject.system.ids(kAudioHardwarePropertyDevices).map(CoreAudioObject.init)
            .filter(\.isRunningSomewhere).map(\.name)
    }
}

/// Says when the driver comes or goes, and when an app starts or stops recording from it (main).
@MainActor
public final class DarkoMicMonitor {
    private let changed: @MainActor (DarkoMicDevice?) -> Void
    private var device: DarkoMicDevice?
    private lazy var listener: AudioObjectPropertyListenerBlock = { [weak self] count, addresses in
        let restarted = (0..<Int(count)).contains { addresses[$0].mSelector == kAudioHardwarePropertyServiceRestarted }
        MainActor.assumeIsolated {
            // The device's own listener went with the old Core Audio, whatever the new one's IDs.
            if restarted { self?.device = nil }
            self?.look()
        }
    }

    /// `changed`: at each change of either, and once at `start()`.
    public init(changed: @escaping @MainActor (DarkoMicDevice?) -> Void) { self.changed = changed }

    public func start() {
        // (A driver installed restarts Core Audio.)
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyServiceRestarted] {
            var address = CoreAudioObject.address(selector)
            AudioObjectAddPropertyListenerBlock(CoreAudioObject.system.id, &address, .main, listener)
        }
        look()
    }

    private func look() {
        let now = DarkoMicDevice()
        if now?.id != device?.id {
            var address = CoreAudioObject.address(kAudioDevicePropertyDeviceIsRunningSomewhere)
            if let device { AudioObjectRemovePropertyListenerBlock(device.id, &address, .main, listener) }
            if let now { AudioObjectAddPropertyListenerBlock(now.id, &address, .main, listener) }
            device = now
        }
        changed(now)
    }
}
#endif
