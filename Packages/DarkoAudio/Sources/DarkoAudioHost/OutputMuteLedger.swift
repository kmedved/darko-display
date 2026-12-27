// DarkoAudio — mute only the Mac's loud outputs, with a record to undo a mute even after a crash.
//
// Copyright 2026 darko-display contributors. Licensed under the Apache License, Version 2.0 (see LICENSE).

public import Foundation

public struct AudioOutputDevice: Sendable {
    public enum Kind: Sendable { case speaker, headphones, other }

    public let uid: String
    public let name: String
    public let kind: Kind

    public init(uid: String, name: String, kind: Kind) {
        self.uid = uid
        self.name = name
        self.kind = kind
    }
}

public struct AudioOutputRoute: Sendable {
    public let uid: String
    public let name: String
    /// One device for a direct output, or the active sub-devices of a multi-output device.
    public let devices: [AudioOutputDevice]

    public init(uid: String, name: String, devices: [AudioOutputDevice]) {
        self.uid = uid
        self.name = name
        self.devices = devices
    }
}

@MainActor
public protocol OutputMuteSystem: AnyObject {
    var defaultOutput: AudioOutputRoute? { get }
    /// Nil when the device is absent or its main output mute can't be read and set.
    func mute(uid: String) -> UInt32?
    func setMute(uid: String, muted: Bool) -> Bool
}

@MainActor
public final class OutputMuteLedger {
    public enum Result: Equatable, Sendable {
        case muted(String)
        case unsupported(String)
        case headphones(String)
        case overridden(String)
        case failed(String)
    }

    public static let fileName = "output-mute-restore.json"

    private let system: any OutputMuteSystem
    private let file: URL
    private let log: @MainActor (String) -> Void
    /// Includes mutes still to be restored when a device comes back.
    private var recorded: Set<String> = []
    private var active: Set<String> = []
    private var attempted: Set<String> = []
    private var failed: Set<String> = []
    private var overridden: Set<String> = []
    /// Some devices acknowledge a write before the new mute value can be read.
    private var pending: [String: Bool] = [:]
    private var routeUID: String?

    public init(system: any OutputMuteSystem, directory: URL, log: @escaping @MainActor (String) -> Void = { _ in }) {
        self.system = system
        file = directory.appendingPathComponent(Self.fileName)
        self.log = log
    }

    public var hasMutedOutput: Bool { recorded.contains { (system.mute(uid: $0) ?? 0) != 0 } }
    public var recordedUIDs: Set<String> { recorded }

    public func recoverAtLaunch() {
        guard let data = try? Data(contentsOf: file) else { return }
        guard let uids = try? JSONDecoder().decode(Set<String>.self, from: data) else {
            save([])
            return
        }
        recorded = uids
        restore()
    }

    /// Reconcile what the Mac plays through now and what a person may have changed at the Mac.
    public func apply() -> Result {
        let route = system.defaultOutput
        let speakers = route?.devices.filter { $0.kind == .speaker } ?? []
        let target = Set(speakers.map(\.uid))
        noticeLocalUnmute()
        if routeUID != route?.uid {
            clearRoute()
            routeUID = route?.uid
        }
        active.formIntersection(target)
        attempted.formIntersection(target)
        failed.formIntersection(target)
        let restored = restoreRecordedOutputs()

        // Muted at the Mac before, and turned on there since.
        overridden.formUnion(target.filter {
            attempted.contains($0) && !recorded.contains($0) && !failed.contains($0) && system.mute(uid: $0) == 0
        })

        for device in speakers where !overridden.contains(device.uid) && !attempted.contains(device.uid) {
            let uid = device.uid
            guard !recorded.contains(uid) else { continue }
            attempted.insert(uid)
            guard system.mute(uid: uid) == 0 else { continue }
            guard save(recorded.union([uid])) else {
                failed.insert(uid)
                continue
            }
            if system.setMute(uid: uid, muted: true) {
                active.insert(uid)
                if (system.mute(uid: uid) ?? 0) == 0 { pending[uid] = true }
            } else {
                failed.insert(uid)
                if system.mute(uid: uid) == 0 { save(recorded.subtracting([uid])) }
            }
        }
        if let device = speakers.first(where: { overridden.contains($0.uid) }) { return .overridden(device.name) }
        if !restored || !failed.isEmpty { return .failed(route?.name ?? "") }
        let muted = speakers.filter { active.contains($0.uid) }
        if let first = muted.first { return .muted(muted.count == 1 ? first.name : route?.name ?? first.name) }
        if let device = speakers.first(where: { (system.mute(uid: $0.uid) ?? 0) != 0 }) { return .muted(device.name) }
        if let device = route?.devices.first(where: { $0.kind == .headphones }) { return .headphones(device.name) }
        return .unsupported(route?.name ?? "")
    }

    /// Give back the outputs even when sound is only temporarily off. Local overrides last for the session.
    @discardableResult
    public func restore() -> Bool {
        noticeLocalUnmute()
        clearRoute()
        return restoreRecordedOutputs()
    }

    private func clearRoute() {
        active.removeAll()
        attempted.removeAll()
        failed.removeAll()
        routeUID = nil
    }

    public func endSession() {
        restore()
        overridden.removeAll()
    }

    private func noticeLocalUnmute() {
        for (uid, expectedMute) in pending {
            let value = system.mute(uid: uid)
            if value == nil || value.map({ $0 != 0 }) == expectedMute {
                pending.removeValue(forKey: uid)
            }
        }
        let unmuted = active.filter { pending[$0] == nil && system.mute(uid: $0) == 0 }
        guard !unmuted.isEmpty else { return }
        overridden.formUnion(unmuted)
        active.subtract(unmuted)
        forget(unmuted)
    }

    private func restoreRecordedOutputs() -> Bool {
        var restored: Set<String> = []
        var refused = false
        for uid in recorded.subtracting(active) {
            guard pending[uid] == nil, let mute = system.mute(uid: uid) else { continue }
            if mute == 0 {
                restored.insert(uid)
            } else if system.setMute(uid: uid, muted: false) {
                if system.mute(uid: uid) == 0 { restored.insert(uid) }
                else { pending[uid] = false }
            } else {
                refused = true
            }
        }
        if !restored.isEmpty { forget(restored) }
        return !refused
    }

    private func forget(_ uids: Set<String>) {
        // A local choice stands even if the disk won't take the update.
        save(recorded.subtracting(uids))
        recorded.subtract(uids)
    }

    @discardableResult
    private func save(_ uids: Set<String>) -> Bool {
        do {
            let files = FileManager.default
            if uids.isEmpty {
                try files.removeItem(at: file)
            } else {
                try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                          attributes: [.posixPermissions: 0o700])
                let temporary = file.appendingPathExtension("tmp")
                try? files.removeItem(at: temporary)
                let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
                guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
                try handle.write(contentsOf: JSONEncoder().encode(uids.sorted()))
                try handle.synchronize()
                try handle.close()
                guard rename(temporary.path, file.path) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            recorded = uids
            return true
        } catch {
            log("Keep This Mac Quiet couldn’t update its restore file: \(error.localizedDescription)")
            return false
        }
    }
}
