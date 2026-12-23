// darko-display (MIT). Forget Saved Key after a saved Mac's key changed (its identity reset, say). The forget reaches
// the directory, not only the one address's pin (which the Mac's row or its other addresses would seed back): every
// saved Mac under that key is removed (a tombstone, on every device), the caller forgets each of its addresses' pins
// that still holds that key, and its name, addresses and settings wait here, in memory only, until a session proves a
// key at one of those addresses. The Mac is then saved again under the proven key. Nothing here keeps the old key or
// trusts a key by itself: the session that proves the new one is the user's own Connect, trusted on first use as for
// any new Mac.
import Foundation

/// What one Forget Saved Key did to the directory (`ForgottenHosts.forgetKey`). The caller finishes the rest:
/// pins (`pinsToForget`), and everything it keeps for the removed Macs by key (a saved Mac password, the address
/// that last worked, a "Key Changed" waiting).
public struct ForgottenHostKey: Equatable, Sendable {
    /// The key forgotten (canonical).
    public var fingerprint: String
    /// The saved Macs removed for holding that key, as they were.
    public var removed: [HostRecordV1]
    /// The address that presented another key, then every address of the removed Macs: one per `pinKey`.
    public var addresses: [HostAddress]

    public init(fingerprint: String, removed: [HostRecordV1] = [], addresses: [HostAddress] = []) {
        self.fingerprint = HostRecordV1.canonicalFingerprint(fingerprint)
        self.removed = removed
        self.addresses = addresses
    }

    /// The addresses whose pin on this device (`localPin`) is the forgotten key. An address pinned to any other
    /// key is another Mac's (or the user's own choice) and is never forgotten here.
    public func pinsToForget(localPin: (HostAddress) -> String?) -> [HostAddress] {
        guard !fingerprint.isEmpty else { return [] }
        return addresses.filter { localPin($0).map(HostRecordV1.canonicalFingerprint) == fingerprint }
    }
}

/// The saved Macs a Forget Saved Key removed, by every `pinKey` they were reachable at, until a session proves a key
/// at one of them (`restore`). In memory only: a relaunch, or a Connect that proves a key elsewhere first, leaves the
/// Mac to be saved afresh as any new Mac.
@MainActor
public struct ForgottenHosts {
    /// What a removed Mac carried besides its key: never the key itself.
    private struct Entry {
        let id: Int
        let name: String
        let addrs: [HostAddress]
        let prefs: HostPrefs
        let relay: RelayConfig?
        let curtainOnConnect: Bool?
    }

    private var byPinKey: [String: Entry] = [:]
    private var lastID = 0

    public init() {}

    /// Forget Saved Key for `host:port`, which presented another key than `fingerprint`, the key its dial pinned:
    /// each saved Mac under that key is removed from the directory (`HostDirectoryBackend.remove`, a tombstone on every
    /// device), and its name, addresses and settings wait at each of its addresses and at `host:port`. Returns what
    /// was removed, and the addresses whose pins the caller forgets where they still hold that key
    /// (`ForgottenHostKey.pinsToForget`). No saved Mac under the key: nothing removed, `host:port` alone.
    @discardableResult
    public mutating func forgetKey(_ fingerprint: String, host: String, port: UInt16,
                                   in backend: any HostDirectoryBackend,
                                   at time: Date = Date()) throws -> ForgottenHostKey {
        let fp = HostRecordV1.canonicalFingerprint(fingerprint)
        let trimmed = host.trimmingCharacters(in: .whitespaces)
        let mismatched = HostAddress(kind: .inferred(forHost: trimmed), host: trimmed, port: port)
        var result = ForgottenHostKey(fingerprint: fp, addresses: [mismatched])
        guard !fp.isEmpty else { return result }
        for record in backend.hosts where record.fp == fp {
            try backend.remove(fingerprint: record.fp, at: time)
            result.removed.append(record)
            for address in record.addrs where !result.addresses.contains(where: { $0.pinKey == address.pinKey }) {
                result.addresses.append(address)
            }
            lastID += 1
            let entry = Entry(id: lastID, name: record.name, addrs: record.addrs, prefs: record.prefs,
                              relay: record.relay, curtainOnConnect: record.curtainOnConnect)
            for key in Set(record.addrs.map(\.pinKey) + [mismatched.pinKey]) { byPinKey[key] = entry }
        }
        return result
    }

    /// A session proved `fingerprint` at `address`. A Mac forgotten there (`forgetKey`) is saved again under that
    /// key, with its name, display choices, relay overrides and curtain choice, at `address` and each of its other
    /// addresses that no other saved Mac holds, in their saved order. It stops waiting at all of them. Returns the
    /// record saved, or nil to save the Mac as usual:
    /// - nothing waits at `address`;
    /// - another saved Mac holds `address` (that one's "Key Changed" comes first; what waits stays);
    /// - a saved Mac already has this key (another device saved it again, or it's another Mac): it keeps its own;
    /// - `restoringRemoved` false and the key's record is a tombstone (`HostDirectoryBackend.save`).
    @discardableResult
    public mutating func restore(at address: HostAddress, fingerprint: String, in backend: any HostDirectoryBackend,
                                 restoringRemoved: Bool = true, at time: Date = Date()) throws -> HostRecordV1? {
        let fp = HostRecordV1.canonicalFingerprint(fingerprint)
        guard !fp.isEmpty, let entry = byPinKey[address.pinKey] else { return nil }
        let others = backend.hosts.filter { $0.fp != fp }
        func heldByAnother(_ a: HostAddress) -> Bool {
            others.contains { $0.addrs.contains { $0.pinKey == a.pinKey } }
        }
        guard !heldByAnother(address) else { return nil }
        byPinKey = byPinKey.filter { $0.value.id != entry.id }
        guard backend.record(fingerprint: fp) == nil else { return nil }
        var addrs: [HostAddress] = []
        var placed = false
        for a in entry.addrs {
            if a.pinKey == address.pinKey {
                // The address as this session reached it, where it was in the list.
                if !placed { addrs.append(address) }
                placed = true
            } else if !heldByAnother(a), !addrs.contains(where: { $0.pinKey == a.pinKey }) {
                addrs.append(a)
            }
        }
        if !placed { addrs.insert(address, at: 0) }
        let record = HostRecordV1(fp: fp, name: entry.name, addrs: addrs, prefs: entry.prefs, editedAt: time,
                                  relay: entry.relay, curtainOnConnect: entry.curtainOnConnect)
        try backend.save(record, restoringRemoved: restoringRemoved)
        return backend.record(fingerprint: fp)
    }
}
