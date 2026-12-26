// DarkoAudio — the Mac's current output route and the main mute property of its devices.
//
// Copyright 2026 darko-display contributors. Licensed under the Apache License, Version 2.0 (see LICENSE).

#if os(macOS)
import CoreAudio
import Foundation

@MainActor
public final class CoreAudioOutputMuteSystem: OutputMuteSystem {
    private static let output = kAudioObjectPropertyScopeOutput
    /// Output data-source ID ('hdpn') on Macs that share an audio device between the speakers and the jack.
    private static let headphoneSource: UInt32 = 0x6864_706E

    private struct Property: Hashable {
        let device: AudioObjectID
        let selector: AudioObjectPropertySelector
        let scope: AudioObjectPropertyScope

        var address: AudioObjectPropertyAddress { CoreAudioObject.address(selector, scope) }
    }

    private var watched: Set<Property> = []
    private var recordedUIDs: @MainActor () -> Set<String> = { [] }
    private var changed: @MainActor () -> Void = {}
    private lazy var listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        MainActor.assumeIsolated {
            guard let self else { return }
            self.refreshListeners()
            self.changed()
        }
    }

    public init() {}

    public var defaultOutput: AudioOutputRoute? {
        guard let root = defaultDevice, let uid = root.uid else { return nil }
        let devices = outputs(for: root).compactMap { device -> AudioOutputDevice? in
            guard let uid = device.uid else { return nil }
            return AudioOutputDevice(uid: uid, name: device.name, kind: kind(of: device, uid: uid))
        }
        return AudioOutputRoute(uid: uid, name: root.name, devices: devices)
    }

    public func mute(uid: String) -> UInt32? {
        guard let device = CoreAudioObject.device(uid: uid) else { return nil }
        var address = CoreAudioObject.address(kAudioDevicePropertyMute, Self.output)
        var settable: DarwinBoolean = false
        guard AudioObjectHasProperty(device.id, &address),
              AudioObjectIsPropertySettable(device.id, &address, &settable) == noErr,
              settable.boolValue else { return nil }
        return device.read(kAudioDevicePropertyMute, Self.output, into: UInt32(0))
    }

    public func setMute(uid: String, muted: Bool) -> Bool {
        guard let device = CoreAudioObject.device(uid: uid) else { return false }
        return device.write(kAudioDevicePropertyMute, UInt32(muted ? 1 : 0), scope: Self.output) == noErr
    }

    /// A route switch, an active member coming or going, or a local mute change.
    public func observeChanges(recordedUIDs: @escaping @MainActor () -> Set<String>,
                               _ changed: @escaping @MainActor () -> Void) {
        self.recordedUIDs = recordedUIDs
        self.changed = changed
        refreshListeners()
        changed()
    }

    private var defaultDevice: CoreAudioObject? {
        guard let id = CoreAudioObject.system.read(kAudioHardwarePropertyDefaultOutputDevice, into: AudioObjectID(0)),
              id != kAudioObjectUnknown else { return nil }
        return CoreAudioObject(id: id)
    }

    private func isAggregate(_ device: CoreAudioObject) -> Bool {
        let transport = device.read(kAudioDevicePropertyTransportType, into: UInt32(0))
        return transport == kAudioDeviceTransportTypeAggregate || transport == kAudioDeviceTransportTypeAutoAggregate
    }

    private func outputs(for root: CoreAudioObject) -> [CoreAudioObject] {
        guard isAggregate(root) else { return [root] }
        return root.ids(kAudioAggregateDevicePropertyActiveSubDeviceList).map(CoreAudioObject.init).filter {
            !$0.ids(kAudioDevicePropertyStreams, Self.output).isEmpty
        }
    }

    private func kind(of device: CoreAudioObject, uid: String) -> AudioOutputDevice.Kind {
        switch device.read(kAudioDevicePropertyTransportType, into: UInt32(0)) {
        case kAudioDeviceTransportTypeBuiltIn:
            if uid == "BuiltInHeadphoneOutputDevice"
                || device.read(kAudioDevicePropertyDataSource, Self.output, into: UInt32(0)) == Self.headphoneSource {
                return .headphones
            }
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort,
             kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt:
            break
        default:
            return .other
        }
        let hasHeadphones = device.ids(kAudioDevicePropertyStreams, Self.output).contains {
            CoreAudioObject(id: $0).read(kAudioStreamPropertyTerminalType, into: UInt32(0))
                == kAudioStreamTerminalTypeHeadphones
        }
        return hasHeadphones ? .headphones : .speaker
    }

    private func refreshListeners() {
        let global = kAudioObjectPropertyScopeGlobal
        var next: Set<Property> = [
            Property(device: CoreAudioObject.system.id, selector: kAudioHardwarePropertyDefaultOutputDevice, scope: global),
            Property(device: CoreAudioObject.system.id, selector: kAudioHardwarePropertyDevices, scope: global),
        ]
        if let root = defaultDevice {
            if isAggregate(root) {
                next.insert(Property(device: root.id, selector: kAudioAggregateDevicePropertyActiveSubDeviceList,
                                     scope: global))
            }
            for device in outputs(for: root) {
                for selector in [kAudioDevicePropertyDataSource, kAudioDevicePropertyMute] {
                    let property = Property(device: device.id, selector: selector, scope: Self.output)
                    var address = property.address
                    if AudioObjectHasProperty(device.id, &address) { next.insert(property) }
                }
            }
        }
        for uid in recordedUIDs() {
            if let device = CoreAudioObject.device(uid: uid) {
                next.insert(Property(device: device.id, selector: kAudioDevicePropertyMute, scope: Self.output))
            }
        }
        for property in watched.subtracting(next) {
            var address = property.address
            AudioObjectRemovePropertyListenerBlock(property.device, &address, .main, listener)
        }
        for property in next.subtracting(watched) {
            var address = property.address
            AudioObjectAddPropertyListenerBlock(property.device, &address, .main, listener)
        }
        watched = next
    }
}
#endif
