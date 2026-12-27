// DarkoAudio — the Mac's default microphone, lent to Darko Microphone while the iPhone is it, and always given back: the
// one before is written down first, so a crash gives it back at the next launch. The rule is pure; Core Audio is behind
// `DefaultInputSystem` (`CoreAudioDefaultInputSystem`).
//
// Copyright 2026 darko-display contributors. Licensed under the Apache License, Version 2.0 (see LICENSE).

public import Foundation

/// One of the Mac's input devices.
public struct AudioInputDevice: Equatable, Sendable {
    public var uid: String
    public var name: String
    /// An app records from it now.
    public var isRecording: Bool

    public init(uid: String, name: String, isRecording: Bool = false) {
        self.uid = uid
        self.name = name
        self.isRecording = isRecording
    }
}

/// The Mac's inputs and its default one.
@MainActor
public protocol DefaultInputSystem: AnyObject {
    var inputDevices: [AudioInputDevice] { get }
    var defaultInputUID: String? { get }
    /// False when the Mac refused.
    func setDefaultInput(uid: String) -> Bool
}

/// Makes the virtual microphone the Mac's default input, and the one before it again.
///
/// - Never while another app records from another microphone: its recording would move to the iPhone, or break.
/// - The one before goes to `file` (0600, whole or not at all) before the switch; without that, no switch.
/// - It is put back only while the virtual microphone is still the default: a choice made meanwhile in System Settings
///   stands.
@MainActor
public final class DefaultInputSwitchLedger {
    public enum Switch: Equatable, Sendable {
        case switched
        case driverMissing
        /// This microphone is in use.
        case busyOtherMic(name: String)
        case failed
    }

    private struct Entry: Codable {
        var previousDefaultInputUID: String
        var virtualMicUID: String
    }

    public static let fileName = "mic-default-restore.json"

    private let system: any DefaultInputSystem
    private let virtualMicUID: String
    private let file: URL
    private let log: @MainActor (String) -> Void

    /// `directory`: the app's Application Support folder.
    public init(system: any DefaultInputSystem, virtualMicUID: String, directory: URL,
                log: @escaping @MainActor (String) -> Void = { _ in }) {
        self.system = system
        self.virtualMicUID = virtualMicUID
        file = directory.appendingPathComponent(Self.fileName)
        self.log = log
    }

    public func switchToVirtualMic() -> Switch {
        let devices = system.inputDevices
        guard devices.contains(where: { $0.uid == virtualMicUID }) else { return .driverMissing }
        if let busy = devices.first(where: { $0.uid != virtualMicUID && $0.isRecording }) {
            return .busyOtherMic(name: busy.name)
        }
        let previous = system.defaultInputUID
        guard previous != virtualMicUID else { return .switched }
        guard previous != nil || !devices.contains(where: { $0.uid != virtualMicUID }) else {
            return .failed
        }
        if let previous {
            do {
                try save(Entry(previousDefaultInputUID: previous, virtualMicUID: virtualMicUID))
            } catch {
                log("Remote mic: the default microphone couldn’t be written down, so it stays: \(error.localizedDescription)")
                return .failed
            }
        }
        guard system.setDefaultInput(uid: virtualMicUID) else {
            forget()
            return .failed
        }
        return .switched
    }

    /// The microphone from before the switch is the default again (nothing without one written down). One that has been
    /// unplugged since gives way to another real one. If Core Audio transiently reports no default, no other real
    /// microphone is attached yet, or the Mac refuses the switch, the entry stays for the next try.
    public func restore() {
        guard let data = try? Data(contentsOf: file) else { return }
        guard let entry = try? JSONDecoder().decode(Entry.self, from: data) else { return forget() }
        guard let current = system.defaultInputUID else {
            log("Remote mic: no default microphone reported yet; keeping the restore entry for the next try")
            return
        }
        guard current == entry.virtualMicUID else { return forget() }
        let real = system.inputDevices.map(\.uid).filter { $0 != entry.virtualMicUID }
        guard let back = real.contains(entry.previousDefaultInputUID) ? entry.previousDefaultInputUID : real.first else {
            log("Remote mic: no other microphone attached yet; keeping the restore entry for the next try")
            return
        }
        guard system.setDefaultInput(uid: back) else {
            log("Remote mic: the default microphone couldn’t be put back; tried again at the next launch")
            return
        }
        forget()
    }

    /// First thing at launch: what a crash left switched goes back.
    public func recoverAtLaunch() {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        log("Remote mic: the last run didn’t put the default microphone back; doing it now")
        restore()
    }

    private func save(_ entry: Entry) throws {
        let files = FileManager.default
        try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        let temporary = file.appendingPathExtension("tmp")
        try? files.removeItem(at: temporary)
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: JSONEncoder().encode(entry))
        try handle.synchronize()
        try handle.close()
        guard rename(temporary.path, file.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func forget() { try? FileManager.default.removeItem(at: file) }
}
