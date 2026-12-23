// darko-display (MIT). The saved Macs as both Viewers keep them: the list over whichever backend a build has, what a
// session that proved a Mac's key adds to it, and every edit. Each app's `HostDirectoryModel` is a subclass with its
// own sync, connects and words.
import DarkoCore
import Foundation
import Observation

/// The address each saved Mac (by key) last connected at from this device, as its `pinKey`. Never synced.
public struct WorkingAddresses {
    private let key: String
    private let defaults: UserDefaults

    public init(key: String, defaults: UserDefaults = .standard) {
        self.key = key
        self.defaults = defaults
    }

    public subscript(fingerprint: String) -> String? {
        known[HostRecordV1.canonicalFingerprint(fingerprint)] as? String
    }

    public func remember(_ address: HostAddress, fingerprint: String) {
        guard self[fingerprint] != address.pinKey else { return }
        set(address.pinKey, fingerprint: fingerprint)
    }

    public func forget(_ fingerprint: String) {
        guard self[fingerprint] != nil else { return }
        set(nil, fingerprint: fingerprint)
    }

    private var known: [String: Any] { defaults.dictionary(forKey: key) ?? [:] }

    private func set(_ pinKey: String?, fingerprint: String) {
        var known = known
        known[HostRecordV1.canonicalFingerprint(fingerprint)] = pinKey
        defaults.set(known, forKey: key)
    }
}

@MainActor
@Observable
open class SavedMacs {
    /// Where an address a session just proved goes in a saved Mac's list.
    public enum NewAddress: Sendable {
        /// Before the others; one saved in another spelling or kind is replaced.
        case first
        /// After the others; one already saved in any spelling stays as it is.
        case last
    }

    public private(set) var hosts: [HostRecordV1] = []
    /// Why the directory, or the last change to it, couldn't be read or saved.
    public var problem: String?
    @ObservationIgnored public let backend: (any HostDirectoryBackend)?
    @ObservationIgnored private let newAddress: NewAddress
    /// Saved Macs a Forget Saved Key removed, waiting for a session that proves their new key.
    @ObservationIgnored private var forgotten = ForgottenHosts()

    public init(backend: (any HostDirectoryBackend)?, newAddress: NewAddress, problem: String? = nil) {
        self.backend = backend
        self.newAddress = newAddress
        self.problem = problem
        hosts = backend?.hosts ?? []
        backend?.onChange = { [weak self] in self?.reload() }
    }

    // MARK: The app's part

    /// The directory changed.
    open func reload() { hosts = backend?.hosts ?? [] }

    /// The person may change the directory now. When not, says why in `problem`.
    open func mayEdit() -> Bool { true }

    /// No saved Mac has this key any more: what this device keeps by it (a saved Mac password) goes too.
    open func keyRetired(_ fingerprint: String) {}

    // MARK: Reading

    public func record(fingerprint: String) -> HostRecordV1? {
        let fp = HostRecordV1.canonicalFingerprint(fingerprint)
        return hosts.first { $0.fp == fp }
    }

    /// Counts and the sync's state (Copy Diagnostics (for AI)…).
    public var diagnostics: RedactedDiagnostics.Directory { RedactedDiagnostics.Directory(backend: backend) }

    /// The saved Macs with `address` (by `pinKey`) under another key.
    private func holders(of address: HostAddress, otherThan fingerprint: String) -> [HostRecordV1] {
        (backend?.hosts ?? []).filter { record in
            record.fp != fingerprint && record.addrs.contains { $0.pinKey == address.pinKey }
        }
    }

    // MARK: A proved key

    /// A session proved `fingerprint` at `address` (nil: over a nearby link, which has none): the Mac is saved under
    /// that key, `name` for one not saved yet, with this address. A Mac whose old key Forget Saved Key removed comes
    /// back under this key as it was (`ForgottenHosts`). `restoringRemoved` false: a removed Mac stays removed.
    ///
    /// When other saved Macs hold the address under another key, nothing is saved and they are returned: that is a
    /// "Key Changed" for the person to look at, so two saved Macs never claim one address.
    public func recordVerified(fingerprint: String, name: String, address: HostAddress?, prefs: HostPrefs? = nil,
                               restoringRemoved: Bool) -> (conflicts: [HostRecordV1], restored: HostRecordV1?) {
        guard let backend else { return ([], nil) }
        let fp = HostRecordV1.canonicalFingerprint(fingerprint)
        let conflicts = address.map { holders(of: $0, otherThan: fp) } ?? []
        guard conflicts.isEmpty else { return (conflicts, nil) }
        var restored: HostRecordV1?
        do {
            if let address {
                restored = try forgotten.restore(at: address, fingerprint: fp, in: backend,
                                                 restoringRemoved: restoringRemoved)
            }
            let existing = backend.record(fingerprint: fp)
            var record = existing ?? HostRecordV1(fp: fp, name: name, editedAt: Date())
            if let address { add(address, to: &record) }
            if let prefs { record.prefs = prefs }
            guard record != existing else { return ([], restored) }
            record.editedAt = HostRecordV1.quantized(Date())
            try backend.save(record, restoringRemoved: restoringRemoved)
            problem = nil
        } catch {
            problem = "Couldn’t save “\(name)”: \(error.localizedDescription)"
        }
        return ([], restored)
    }

    private func add(_ address: HostAddress, to record: inout HostRecordV1) {
        switch newAddress {
        case .first:
            guard !record.addrs.contains(address) else { return }
            record.addrs = [address] + record.addrs.filter { $0.pinKey != address.pinKey }
        case .last:
            guard !record.addrs.contains(where: { $0.pinKey == address.pinKey }) else { return }
            record.addrs.append(address)
        }
    }

    /// "Key Changed" confirmed: `address` moves to the Mac with `fingerprint`, which takes `name`. A saved Mac left
    /// with no address is removed on every device.
    public func moveAddress(_ address: HostAddress, toKey fingerprint: String, name: String) {
        guard let backend, mayEdit() else { return }
        change("Couldn’t update your Macs") {
            let now = HostRecordV1.quantized(Date())
            for var other in holders(of: address, otherThan: fingerprint) {
                other.addrs.removeAll { $0.pinKey == address.pinKey }
                if other.addrs.isEmpty {
                    try backend.remove(fingerprint: other.fp, at: now)
                    keyRetired(other.fp)
                } else {
                    other.editedAt = now
                    try backend.save(other)
                }
            }
            var record = backend.record(fingerprint: fingerprint)
                ?? HostRecordV1(fp: fingerprint, name: name, editedAt: now)
            record.name = name
            record.addrs = record.addrs.filter { $0.pinKey != address.pinKey } + [address]
            record.editedAt = now
            try backend.save(record)
        }
    }

    // MARK: Edits

    /// Forget Saved Key for `host:port`, which presented another key than `fingerprint`, the one its dial pinned: every
    /// saved Mac under that key is removed on every device, and waits in memory for a session that proves its new key
    /// (`recordVerified`). The caller forgets the pins (`ForgottenHostKey.pinsToForget`). Nil: nothing was done.
    @discardableResult
    public func forgetKey(_ fingerprint: String, host: String, port: UInt16) -> ForgottenHostKey? {
        guard let backend, mayEdit() else { return nil }
        let result = change("Couldn’t remove the Mac’s old key from Your Macs") {
            try forgotten.forgetKey(fingerprint, host: host, port: port, in: backend)
        }
        if let result, !result.fingerprint.isEmpty { keyRetired(result.fingerprint) }
        return result
    }

    public func remove(_ record: HostRecordV1) {
        guard let backend, mayEdit() else { return }
        change("Couldn’t remove “\(record.name)”") { try backend.remove(fingerprint: record.fp, at: Date()) }
        keyRetired(record.fp)
    }

    public func rename(_ record: HostRecordV1, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { edit(record.fp) { $0.name = trimmed } }
    }

    /// The Zero-VPN relay for one Mac: `enabled` false turns it off for this Mac (nil: on, the default), `url` is its
    /// own signaling server (nil: this device's). No override at all leaves the record without `relay`.
    public func setRelay(for fingerprint: String, enabled: Bool?, url: String?) {
        edit(fingerprint) { record in
            let relay = RelayConfig(url: url, room: record.relay?.room, enabled: enabled)
            record.relay = relay == RelayConfig() ? nil : relay
        }
    }

    /// The Privacy Curtain goes up on this Mac as a device connects to it. Off leaves the record without it.
    public func setCurtainOnConnect(for fingerprint: String, _ on: Bool) {
        edit(fingerprint) { $0.curtainOnConnect = on ? true : nil }
    }

    /// Changes a saved Mac as it is now: what synced in since the person opened a menu stays, and one removed meanwhile
    /// stays removed.
    private func edit(_ fingerprint: String, _ edit: (inout HostRecordV1) -> Void) {
        guard let backend, mayEdit(), let current = backend.record(fingerprint: fingerprint) else { return }
        var record = current
        edit(&record)
        guard record != current else { return }
        record.editedAt = HostRecordV1.quantized(Date())
        change("Couldn’t update “\(current.name)”") { try backend.save(record) }
    }

    @discardableResult
    private func change<T>(_ failure: String, _ body: () throws -> T) -> T? {
        do {
            let result = try body()
            problem = nil
            return result
        } catch {
            problem = "\(failure): \(error.localizedDescription)"
            return nil
        }
    }
}
