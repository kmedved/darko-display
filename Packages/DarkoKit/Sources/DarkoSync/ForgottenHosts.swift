// darko-display (MIT). Forget Saved Key after a saved Mac's key changed (its identity reset, say). The key-changed
// alert's Forget Saved Key used to forget one address's pin and nothing else: Your Macs kept the Mac under its old
// key, its other addresses stayed pinned to it, and the next Connect from its row (or a typed Connect that matched
// it) seeded the old key back and met the same alert, over and over. Now the forget reaches the directory: every
// saved Mac under that key is removed (a tombstone, on every device), the caller forgets each of its addresses' pins
// that still holds that key, and its name, addresses and settings wait here, in memory only, until a session proves a
// key at one of those addresses. The Mac is then saved again under the proven key, with its name, addresses and
// settings back. Nothing here keeps the old key or trusts a key by itself: the session that proves the new one is
// the user's own Connect, trusted on first use as for any new Mac. Shared by the Mac Viewer's and the iPhone and iPad
// app's `HostDirectoryModel`, so both behave alike.
import Foundation

/// What a forgotten saved Mac carried besides its key (`ForgottenHosts`): never a secret, never the key itself.
public struct ForgottenHostMetadata: Equatable, Sendable {
    public var name: String
    public var addrs: [HostAddress]
    public var prefs: HostPrefs
    public var relay: RelayConfig?
    public var curtainOnConnect: Bool?

    public init(name: String, addrs: [HostAddress], prefs: HostPrefs = .empty, relay: RelayConfig? = nil,
                curtainOnConnect: Bool? = nil) {
        self.name = name
        self.addrs = addrs
        self.prefs = prefs
        self.relay = relay
        self.curtainOnConnect = curtainOnConnect
    }

    public init(record: HostRecordV1) {
        self.init(name: record.name, addrs: record.addrs, prefs: record.prefs, relay: record.relay,
                  curtainOnConnect: record.curtainOnConnect)
    }
}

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
    private struct Entry {
        let id: Int
        let metadata: ForgottenHostMetadata
    }

    private var byPinKey: [String: Entry] = [:]
    private var lastID = 0

    public init() {}

    /// Nothing is waiting.
    public var isEmpty: Bool { byPinKey.isEmpty }

    /// What waits for a session at `address` (nil: nothing).
    public func metadata(at address: HostAddress) -> ForgottenHostMetadata? { byPinKey[address.pinKey]?.metadata }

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
            let entry = Entry(id: lastID, metadata: ForgottenHostMetadata(record: record))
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
        let saved = entry.metadata
        var addrs: [HostAddress] = []
        var placed = false
        for a in saved.addrs {
            if a.pinKey == address.pinKey {
                // The address as this session reached it, where it was in the list.
                if !placed { addrs.append(address) }
                placed = true
            } else if !heldByAnother(a), !addrs.contains(where: { $0.pinKey == a.pinKey }) {
                addrs.append(a)
            }
        }
        if !placed { addrs.insert(address, at: 0) }
        let record = HostRecordV1(fp: fp, name: saved.name, addrs: addrs, prefs: saved.prefs, editedAt: time,
                                  relay: saved.relay, curtainOnConnect: saved.curtainOnConnect)
        try backend.save(record, restoringRemoved: restoringRemoved)
        return backend.record(fingerprint: fp)
    }
}
