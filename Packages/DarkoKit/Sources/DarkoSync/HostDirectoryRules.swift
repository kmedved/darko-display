// Adapted from Duo Desktop app/DuoDesktop/ComputerSync.swift at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes (UI blueprint §13): the rules re-keyed to the Host key fingerprint (`recordName`), so there
// is no first-join matching by address; removal is a tombstone record with a 30-day garbage-collection window;
// a pin check that never re-pins a changed key by itself. No CloudKit here, so the tests run the rules directly.
import Foundation

/// How a directory entry's key compares with this device's own pin for an address.
public enum PinCheck: Equatable, Sendable {
    /// The same key: nothing to do.
    case matches
    /// No local pin for the address: the directory's may be seeded.
    case newHost
    /// A different key is pinned here. Show "Key changed" and require confirmation on this device; never re-pin
    /// automatically.
    case keyChanged(localFP: String, directoryFP: String)
}

/// What a merge decided.
public enum MergeDecision: Equatable, Sendable {
    /// Keep the local copy (it is newer); send it again.
    case keepLocal
    /// Take the remote copy.
    case takeRemote
    /// Nothing local yet: take the remote copy as new.
    case insertRemote
}

public enum HostDirectoryRules {
    /// Tombstones older than this may be deleted from the directory (and from iCloud).
    public static let tombstoneLifetime: TimeInterval = 30 * 24 * 60 * 60

    /// Newest `editedAt` wins, the whole record; on a tie the remote copy wins, so every device ends with the same
    /// record.
    public static func decide(local: HostRecordV1?, remote: HostRecordV1) -> MergeDecision {
        guard let local else { return .insertRemote }
        return remote.editedAt >= local.editedAt ? .takeRemote : .keepLocal
    }

    /// The record both sides agree on.
    public static func merged(local: HostRecordV1?, remote: HostRecordV1) -> HostRecordV1 {
        switch decide(local: local, remote: remote) {
        case .keepLocal: local ?? remote
        case .takeRemote, .insertRemote: remote
        }
    }

    /// Two directories merged, record by record.
    public static func merge(_ local: [HostRecordV1], _ remote: [HostRecordV1]) -> [HostRecordV1] {
        var byName: [String: HostRecordV1] = [:]
        for r in local { byName[r.recordName] = newest(byName[r.recordName], r) }
        for r in remote { byName[r.recordName] = merged(local: byName[r.recordName], remote: r) }
        return byName.values.sorted(by: displayOrder)
    }

    private static func newest(_ a: HostRecordV1?, _ b: HostRecordV1) -> HostRecordV1 {
        guard let a else { return b }
        return b.editedAt >= a.editedAt ? b : a
    }

    /// A removal at `time`: addresses, prefs, relay overrides and the curtain choice cleared, `removed` set. The
    /// fingerprint (and so the record name) stays; the name stays so a list of removed Hosts can still say which.
    public static func tombstone(_ r: HostRecordV1, at time: Date) -> HostRecordV1 {
        var t = r
        t.addrs = []
        t.prefs = .empty
        t.relay = nil
        t.curtainOnConnect = nil
        t.removed = true
        t.editedAt = HostRecordV1.quantized(time)
        return t
    }

    /// A tombstone at least `tombstoneLifetime` old: no offline device can still hold an older edit worth keeping.
    public static func isGarbageCollectable(_ r: HostRecordV1, now: Date) -> Bool {
        r.removed && now.timeIntervalSince(r.editedAt) >= tombstoneLifetime
    }

    /// Splits records into those to keep and the tombstones to delete.
    public static func garbageCollect(_ records: [HostRecordV1], now: Date)
        -> (kept: [HostRecordV1], purged: [HostRecordV1]) {
        var kept: [HostRecordV1] = [], purged: [HostRecordV1] = []
        for r in records {
            if isGarbageCollectable(r, now: now) { purged.append(r) } else { kept.append(r) }
        }
        return (kept, purged)
    }

    /// The directory's key for an address against this device's own pin (nil: none).
    public static func checkPin(localFingerprint: String?, directoryFingerprint: String) -> PinCheck {
        guard let local = localFingerprint.map(HostRecordV1.canonicalFingerprint), !local.isEmpty else {
            return .newHost
        }
        let directory = HostRecordV1.canonicalFingerprint(directoryFingerprint)
        return local == directory ? .matches : .keyChanged(localFP: local, directoryFP: directory)
    }

    /// Each of a record's addresses against the local pins (`localPin(address)` returns the pinned fingerprint).
    public static func pinChecks(for record: HostRecordV1, localPin: (HostAddress) -> String?)
        -> [(address: HostAddress, check: PinCheck)] {
        record.addrs.map { ($0, checkPin(localFingerprint: localPin($0), directoryFingerprint: record.fp)) }
    }

    /// The addresses whose pins may be seeded into `KnownHosts` without asking: only those with no pin yet. A
    /// changed key is never among them.
    public static func seedablePins(for record: HostRecordV1, localPin: (HostAddress) -> String?) -> [HostAddress] {
        guard !record.removed else { return [] }
        return pinChecks(for: record, localPin: localPin).compactMap { $0.check == .newHost ? $0.address : nil }
    }

    /// Visible Hosts first by name (case-insensitively), then by record name for a stable order.
    public static func displayOrder(_ a: HostRecordV1, _ b: HostRecordV1) -> Bool {
        let c = a.name.localizedCaseInsensitiveCompare(b.name)
        return c == .orderedSame ? a.recordName < b.recordName : c == .orderedAscending
    }
}

/// The directory as a value: records by record name, with the rules applied on every change. Both backends keep
/// one, so local edits and synced edits follow the same rules.
public struct HostDirectorySnapshot: Equatable, Sendable {
    public private(set) var records: [String: HostRecordV1] = [:]

    public init(records: [HostRecordV1] = []) {
        for r in records { self.records[r.recordName] = HostDirectoryRules.merged(local: self.records[r.recordName],
                                                                                 remote: r) }
    }

    /// Hosts to show: not removed, in display order.
    public var visible: [HostRecordV1] {
        records.values.filter { !$0.removed }.sorted(by: HostDirectoryRules.displayOrder)
    }

    /// Every record, tombstones included, in display order.
    public var all: [HostRecordV1] { records.values.sorted(by: HostDirectoryRules.displayOrder) }

    public func record(fingerprint: String) -> HostRecordV1? {
        records[HostRecordV1.recordName(fingerprint: fingerprint)]
    }

    /// A local edit (the user saved it, or a connect learned its key). Returns false if a newer copy is already here.
    @discardableResult
    public mutating func upsert(_ r: HostRecordV1) -> Bool {
        if let existing = records[r.recordName], existing.editedAt > r.editedAt { return false }
        records[r.recordName] = r
        return true
    }

    /// A record from the other side. Returns the decision so the caller knows whether to send its own copy again.
    @discardableResult
    public mutating func receive(_ remote: HostRecordV1) -> MergeDecision {
        let decision = HostDirectoryRules.decide(local: records[remote.recordName], remote: remote)
        if decision != .keepLocal { records[remote.recordName] = remote }
        return decision
    }

    /// Removes a Host from every device: a tombstone at `time`. Nil when it isn't here.
    @discardableResult
    public mutating func remove(fingerprint: String, at time: Date) -> HostRecordV1? {
        let name = HostRecordV1.recordName(fingerprint: fingerprint)
        guard let r = records[name] else { return nil }
        let t = HostDirectoryRules.tombstone(r, at: time)
        records[name] = t
        return t
    }

    /// Drops a record outright (deleted in iCloud, or garbage-collected).
    public mutating func drop(recordName: String) { records[recordName] = nil }

    /// Deletes tombstones past their lifetime; returns their record names.
    @discardableResult
    public mutating func garbageCollect(now: Date) -> [String] {
        let purged = records.values.filter { HostDirectoryRules.isGarbageCollectable($0, now: now) }.map(\.recordName)
        for name in purged { records[name] = nil }
        return purged.sorted()
    }

    public mutating func removeAll() { records = [:] }
}
