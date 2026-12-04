// Adapted from Duo Desktop app/DuoDesktop/ComputerSync.swift at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes (UI blueprint §13): the rules re-keyed to the Host key fingerprint (`recordName`), so there
// is no first-join matching by address; removal is a tombstone record with a 30-day garbage-collection window;
// a pin check that never re-pins a changed key by itself; the merge goes field by field on `HostFieldStamps` (M3
// review F) rather than taking the newest whole record. No CloudKit here, so the tests run the rules directly.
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
    /// The merged copy isn't the remote one (this device knew something newer): keep it, and send it again.
    case keepLocal
    /// The merged copy is the remote one: take it.
    case takeRemote
    /// Nothing local yet: take the remote copy as new.
    case insertRemote
}

public enum HostDirectoryRules {
    /// Tombstones older than this may be deleted from the directory (and from iCloud).
    public static let tombstoneLifetime: TimeInterval = 30 * 24 * 60 * 60
    /// The smallest step between two stamps (the JSON date's precision).
    static let tick: TimeInterval = 0.001

    /// `.keepLocal` when the merge isn't the remote copy (send it again), else `.takeRemote`.
    public static func decide(local: HostRecordV1?, remote: HostRecordV1) -> MergeDecision {
        guard let local else { return .insertRemote }
        return merged(local: local, remote: remote).isIdentical(to: remote) ? .takeRemote : .keepLocal
    }

    /// The record both sides agree on, field by field (M3 review F): each of the name, the prefs, the relay
    /// overrides, the curtain choice and the address order from the side that changed it last; the addresses as a
    /// union, less those removed after they were added (or added before the Host's latest removal); removed while a removal is newer than the last re-add on a
    /// device that held the tombstone (a live copy alone, however new, never brings a Host back). A tie between
    /// different values goes to the same one on every device. Commutative and idempotent, so devices converge
    /// whatever order the copies meet in. The result is one of the two when it says the same as it.
    public static func merged(local: HostRecordV1?, remote: HostRecordV1) -> HostRecordV1 {
        guard let local, !local.isIdentical(to: remote) else { return remote }
        let m = join(local, remote)
        if m.isIdentical(to: remote) { return remote }
        if m.isIdentical(to: local) { return local }
        return m
    }

    /// Two directories merged, record by record.
    public static func merge(_ local: [HostRecordV1], _ remote: [HostRecordV1]) -> [HostRecordV1] {
        var byName: [String: HostRecordV1] = [:]
        for r in local + remote { byName[r.recordName] = merged(local: byName[r.recordName], remote: r) }
        return byName.values.sorted(by: displayOrder)
    }

    /// A removal at `time`: addresses, prefs, relay overrides and the curtain choice cleared, `removed` set. The
    /// fingerprint (and so the record name) stays; the name stays so a list of removed Hosts can still say which.
    /// Stamped no earlier than anything the record knows (`editedAt`, so no earlier than a re-add, and a tie is a
    /// removal), so it takes effect here even when an edit came from a device whose clock runs ahead.
    public static func tombstone(_ r: HostRecordV1, at time: Date) -> HostRecordV1 {
        let at = max(HostRecordV1.quantized(time), r.editedAt)
        var s = r.resolvedStamps
        s.added = [:] // an address added before the removal is gone with it, wherever it is still listed
        s.removed = at
        s.prefs = at
        s.relay = at
        s.curtain = at
        s.order = at
        var t = r
        t.addrs = []
        t.prefs = .empty
        t.relay = nil
        t.curtainOnConnect = nil
        t.removed = true
        t.editedAt = at
        t.stamps = s.stored
        return t
    }

    /// A local edit of `existing` (the user saved it, or a connect learned its key): the fields `edit` changes,
    /// each stamped after everything the record knows, so a local edit always takes effect here. Nil when it
    /// changes nothing (a connect that learned nothing new doesn't touch the record). Over a tombstone: a re-add
    /// (`restoringRemoved`), or nil.
    public static func edited(_ existing: HostRecordV1, to edit: HostRecordV1,
                              restoringRemoved: Bool = true) -> HostRecordV1? {
        let at = max(HostRecordV1.quantized(edit.editedAt), after(existing.editedAt))
        let old = existing.resolvedStamps
        if edit.removed { return existing.removed ? nil : tombstone(existing, at: edit.editedAt) }
        if existing.removed {
            guard restoringRemoved else { return nil }
            // Added back: everything as saved, newer than the removal.
            var r = edit
            r.addrs = unique(edit.addrs)
            r.editedAt = at
            r.removed = false
            var s = ResolvedStamps(name: at, prefs: at, relay: at, curtain: at, order: at, removed: old.removed,
                                   restored: at, added: [:], addrsRemoved: old.addrsRemoved)
            for a in r.addrs { s.added[a.pinKey] = at }
            r.stamps = s.stored
            return r
        }
        var r = existing, s = old, changed = false
        if edit.name != existing.name { r.name = edit.name; s.name = at; changed = true }
        if edit.prefs != existing.prefs { r.prefs = edit.prefs; s.prefs = at; changed = true }
        if edit.relay != existing.relay { r.relay = edit.relay; s.relay = at; changed = true }
        if edit.curtainOnConnect != existing.curtainOnConnect {
            r.curtainOnConnect = edit.curtainOnConnect
            s.curtain = at
            changed = true
        }
        if edit.keyAlg != existing.keyAlg { r.keyAlg = edit.keyAlg; changed = true }
        let before = unique(existing.addrs), after = unique(edit.addrs)
        let was = Dictionary(before.map { ($0.pinKey, $0) }, uniquingKeysWith: { a, _ in a })
        let now = Set(after.map(\.pinKey))
        for a in after where was[a.pinKey] != a { s.added[a.pinKey] = at; changed = true }
        for a in before where !now.contains(a.pinKey) {
            s.added[a.pinKey] = nil
            s.addrsRemoved[a.pinKey] = at
            changed = true
        }
        if before.map(\.pinKey) != after.map(\.pinKey) { s.order = at; changed = true }
        guard changed else { return nil }
        r.addrs = after
        r.editedAt = at
        r.stamps = s.stored
        return r
    }

    /// A tombstone whose removal is at least `tombstoneLifetime` old: no offline device can still hold an older
    /// edit worth keeping.
    public static func isGarbageCollectable(_ r: HostRecordV1, now: Date) -> Bool {
        r.removed && now.timeIntervalSince(r.resolvedStamps.removed ?? r.editedAt) >= tombstoneLifetime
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

    // MARK: Merge

    private static func join(_ a: HostRecordV1, _ b: HostRecordV1) -> HostRecordV1 {
        let sa = a.resolvedStamps, sb = b.resolvedStamps
        var r = pick(a, a.editedAt, b, b.editedAt).value
        var s = sa
        (r.name, s.name) = pick(a.name, sa.name, b.name, sb.name)
        (r.prefs, s.prefs) = pick(a.prefs, sa.prefs, b.prefs, sb.prefs)
        (r.relay, s.relay) = pick(a.relay, sa.relay, b.relay, sb.relay)
        (r.curtainOnConnect, s.curtain) = pick(a.curtainOnConnect, sa.curtain, b.curtainOnConnect, sb.curtain)
        r.v = max(a.v, b.v)
        r.editedAt = max(a.editedAt, b.editedAt)
        s.removed = latest(sa.removed, sb.removed)
        s.restored = latest(sa.restored, sb.restored)
        s.addrsRemoved = sa.addrsRemoved.merging(sb.addrsRemoved, uniquingKeysWith: max)

        // Addresses: the union, each spelled as on the side that added it last, less those removed since.
        var value: [String: (address: HostAddress, at: Date)] = [:]
        for (rec, st) in [(a, sa), (b, sb)] {
            for addr in unique(rec.addrs) {
                let at = st.added[addr.pinKey] ?? rec.editedAt
                if let have = value[addr.pinKey] {
                    let p = pick(have.address, have.at, addr, at)
                    value[addr.pinKey] = (p.value, p.at)
                } else {
                    value[addr.pinKey] = (addr, at)
                }
            }
        }
        // An address added before the latest removal of the Host went with it, wherever it is still listed.
        value = value.filter { key, v in
            v.at > max(s.addrsRemoved[key] ?? .distantPast, s.removed ?? .distantPast)
        }
        // In the order of the side that ordered them last, then any others newest first.
        let orderA = unique(a.addrs).map(\.pinKey), orderB = unique(b.addrs).map(\.pinKey)
        let base: [String]
        (base, s.order) = pick(orderA, sa.order, orderB, sb.order)
        let lead = base.filter { value[$0] != nil }
        let rest = value.keys.filter { !lead.contains($0) }.sorted { x, y in
            let tx = value[x]!.at, ty = value[y]!.at
            return tx == ty ? x < y : tx > ty
        }
        r.addrs = (lead + rest).map { value[$0]!.address }
        s.added = value.mapValues(\.at)

        if let removal = s.removed, (s.restored.map { $0 <= removal } ?? true) {
            // Removed: what a tombstone keeps, the rest cleared as of the removal.
            s.added = [:]
            r.addrs = []
            r.prefs = .empty
            r.relay = nil
            r.curtainOnConnect = nil
            r.removed = true
            s.prefs = removal
            s.relay = removal
            s.curtain = removal
            s.order = removal
        } else {
            r.removed = false
        }
        r.stamps = s.stored
        return r
    }

    /// The value stamped later; on a tie the larger value (as canonical JSON), so every device picks the same one.
    private static func pick<T: Encodable>(_ x: T, _ tx: Date, _ y: T, _ ty: Date) -> (value: T, at: Date) {
        if tx != ty { return tx > ty ? (x, tx) : (y, ty) }
        return tieKey(x) >= tieKey(y) ? (x, tx) : (y, ty)
    }

    private static func tieKey<T: Encodable>(_ v: T) -> String {
        String(decoding: (try? HostRecordV1.makeEncoder().encode(v)) ?? Data(), as: UTF8.self)
    }

    private static func latest(_ a: Date?, _ b: Date?) -> Date? {
        switch (a, b) {
        case let (a?, b?): max(a, b)
        case let (a?, nil): a
        case let (nil, b): b
        }
    }

    /// One millisecond after `date`.
    private static func after(_ date: Date) -> Date { HostRecordV1.quantized(date + tick) }

    /// The first address for each pin key.
    private static func unique(_ addrs: [HostAddress]) -> [HostAddress] {
        var seen = Set<String>()
        return addrs.filter { seen.insert($0.pinKey).inserted }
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

    /// A local edit (the user saved it, or a connect learned its key): the fields it changes, stamped after
    /// everything held here (`HostDirectoryRules.edited`). Returns false when it changes nothing. Over a tombstone
    /// it adds the Host back, unless `restoringRemoved` is false (a connect that shouldn't undo a removal).
    @discardableResult
    public mutating func upsert(_ r: HostRecordV1, restoringRemoved: Bool = true) -> Bool {
        guard let existing = records[r.recordName] else {
            records[r.recordName] = r
            return true
        }
        guard let edited = HostDirectoryRules.edited(existing, to: r, restoringRemoved: restoringRemoved) else {
            return false
        }
        records[r.recordName] = edited
        return true
    }

    /// A record from the other side, merged field by field into this one. Returns the decision so the caller knows
    /// whether to send the merged copy (`.keepLocal`: it isn't the remote one).
    @discardableResult
    public mutating func receive(_ remote: HostRecordV1) -> MergeDecision {
        guard let local = records[remote.recordName] else {
            records[remote.recordName] = remote
            return .insertRemote
        }
        let m = HostDirectoryRules.merged(local: local, remote: remote)
        records[remote.recordName] = m
        return m.isIdentical(to: remote) ? .takeRemote : .keepLocal
    }

    /// Removes a Host from every device: a tombstone at `time` (or just after the newest edit held here). Nil when
    /// it isn't here; an existing tombstone is returned as it is.
    @discardableResult
    public mutating func remove(fingerprint: String, at time: Date) -> HostRecordV1? {
        let name = HostRecordV1.recordName(fingerprint: fingerprint)
        guard let r = records[name] else { return nil }
        guard !r.removed else { return r }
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
