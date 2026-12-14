// darko-display (MIT). The fleet command line's directory decisions (DEC-05 / DEC-06), pure so they're tested here:
// what `Darko Viewer --fleet hosts enroll` would save, or which saved key it would contradict; which saved Mac
// `hosts remove` means; and an address as typed. The command line computes the plan once to describe it (dry run)
// and again under the directory's owner lock against the file as it is then, before anything is written.
import Foundation

/// `hosts enroll`: saving `fingerprint` under `name` at `addresses`.
///
/// Any address that the directory or this device's pins hold under another key, and any other saved Mac of the same
/// name, is a conflict: the plan refuses (`key_mismatch`) unless `expectOldKey` names that one old key, which is then
/// a key rotation: the old key's saved Mac is removed (a tombstone) and those addresses' pins move to the new key.
/// The same key enrolled again keeps its record (relay, curtain and display preferences), takes the new name, and
/// puts the given addresses first, ahead of the ones it had.
public struct FleetEnrollPlan: Equatable, Sendable {
    public struct Conflict: Equatable, Sendable {
        public enum Basis: String, Sendable {
            /// A saved Mac lists the address under another key.
            case directoryAddress
            /// This device pins the address to another key.
            case pinnedAddress
            /// Another saved Mac has the name.
            case name
        }

        public var basis: Basis
        /// The address (`pinKey`) or the name.
        public var subject: String
        public var oldFingerprint: String

        public init(basis: Basis, subject: String, oldFingerprint: String) {
            self.basis = basis
            self.subject = subject
            self.oldFingerprint = oldFingerprint
        }
    }

    /// What `save` gets.
    public var record: HostRecordV1
    /// No saved Mac had this key (a removed one counts as none).
    public var isNew: Bool
    /// What contradicts the new key. Empty when there was none, or `expectOldKey` resolved them all.
    public var conflicts: [Conflict]
    /// Old keys whose saved Macs are removed (a key rotation).
    public var tombstones: [String]
    /// Addresses pinned to the old key, re-pinned to the new one.
    public var repins: [HostAddress]
    /// Addresses with no pin on this device yet, pinned to the new key.
    public var seeds: [HostAddress]
    /// `expectOldKey` named a key the plan actually replaced (nil: none was given).
    public var expectedOldKeyFound: Bool?

    public var refused: Bool { !conflicts.isEmpty }

    /// - Parameter pins: every key this device pins for an address (two when spellings disagree).
    public init(fingerprint: String, name: String, addresses: [HostAddress], expectOldKey: String?,
                records: [HostRecordV1], pins: (HostAddress) -> [String], now: Date) {
        let fp = HostRecordV1.canonicalFingerprint(fingerprint)
        let expected = expectOldKey.map(HostRecordV1.canonicalFingerprint)
        let active = records.filter { !$0.removed }
        var found: [Conflict] = []
        var pinned: [String: [String]] = [:]
        for address in addresses {
            let endpoint = address.endpointKey
            for other in active where other.fp != fp && other.addrs.contains(where: { $0.endpointKey == endpoint }) {
                found.append(Conflict(basis: .directoryAddress, subject: address.pinKey, oldFingerprint: other.fp))
            }
            let keys = pins(address).map(HostRecordV1.canonicalFingerprint)
            pinned[address.pinKey] = keys
            for key in Set(keys).sorted() where key != fp {
                found.append(Conflict(basis: .pinnedAddress, subject: address.pinKey, oldFingerprint: key))
            }
        }
        let wanted = Self.nameKey(name)
        for other in active where other.fp != fp && Self.nameKey(other.name) == wanted {
            found.append(Conflict(basis: .name, subject: name, oldFingerprint: other.fp))
        }
        let oldKeys = Set(found.map(\.oldFingerprint))
        let resolved = oldKeys.isEmpty || (expected.map { oldKeys == [$0] } ?? false)
        conflicts = resolved ? [] : found
        tombstones = resolved && !oldKeys.isEmpty ? active.filter { oldKeys.contains($0.fp) }.map(\.fp) : []
        repins = resolved ? addresses.filter { (pinned[$0.pinKey] ?? []).contains { $0 != fp } } : []
        seeds = addresses.filter { (pinned[$0.pinKey] ?? []).isEmpty }
        expectedOldKeyFound = expected.map { oldKeys.contains($0) }

        let existing = records.first { $0.fp == fp }
        isNew = existing == nil || existing?.removed == true
        if var kept = existing {
            kept.name = name
            kept.addrs = addresses + kept.addrs.filter { old in
                !addresses.contains { $0.endpointKey == old.endpointKey }
            }
            kept.removed = false
            kept.editedAt = HostRecordV1.quantized(now)
            record = kept
        } else {
            record = HostRecordV1(fp: fp, name: name, addrs: addresses, editedAt: now)
        }
    }

    /// Names compare trimmed and case-insensitively.
    static func nameKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// `hosts remove <fingerprint-or-name>`: the one saved Mac it means.
public enum FleetHostMatch: Equatable, Sendable {
    case found(HostRecordV1)
    case none
    /// More than one saved Mac has that name.
    case ambiguous([HostRecordV1])

    /// `fingerprint`: the query read as a key (nil when it isn't one), matched first; else by name.
    public static func resolve(_ query: String, fingerprint: String?, in records: [HostRecordV1]) -> FleetHostMatch {
        let active = records.filter { !$0.removed }
        if let fingerprint {
            let fp = HostRecordV1.canonicalFingerprint(fingerprint)
            return active.first { $0.fp == fp }.map(FleetHostMatch.found) ?? .none
        }
        let named = active.filter { FleetEnrollPlan.nameKey($0.name) == FleetEnrollPlan.nameKey(query) }
        switch named.count {
        case 0: return .none
        case 1: return .found(named[0])
        default: return .ambiguous(named)
        }
    }
}

extension HostAddress {
    /// `pinKey` with an IPv6 literal (bracketed or not) in its canonical text (RFC 5952, as `inet_ntop` writes it,
    /// `%scope` kept), as `KnownHosts.canonicalHost` keys a pin: `2001:DB8:0:0::89` and `2001:db8::89` are one
    /// endpoint, so another spelling never slips past a saved Mac's address. Anything else is `pinKey`.
    public var endpointKey: String {
        var host = Substring(host.trimmingCharacters(in: .whitespaces).lowercased())
        if host.hasPrefix("["), host.hasSuffix("]") { host = host.dropFirst().dropLast() }
        guard host.contains(":") else { return pinKey }
        var address = host
        var scope: Substring = ""
        if let percent = host.firstIndex(of: "%") {
            address = host[..<percent]
            scope = host[percent...]
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, String(address), &v6) == 1 else { return pinKey }
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &v6, &text, socklen_t(text.count)) != nil else { return pinKey }
        return text.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } + scope + ":\(port)"
    }

    /// An address as typed on the command line: `host`, `host:port`, `[v6]:port` or a bare IPv6 literal; the port
    /// defaults to 4433, the kind is inferred (`Kind.inferred`). Nil for anything else (a URL, spaces, port 0).
    public init?(fleetInput input: String, defaultPort: UInt16 = 4433) {
        let text = input.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, !text.contains("://"), !text.contains(where: { $0.isWhitespace || $0 == "/" }) else {
            return nil
        }
        var host = text
        var port = defaultPort
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return nil }
            host = String(text[text.index(after: text.startIndex)..<close])
            let rest = text[text.index(after: close)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":"), let p = UInt16(rest.dropFirst()), p > 0 else { return nil }
                port = p
            }
        } else if text.filter({ $0 == ":" }).count == 1, let colon = text.firstIndex(of: ":") {
            host = String(text[..<colon])
            guard let p = UInt16(text[text.index(after: colon)...]), p > 0 else { return nil }
            port = p
        }
        guard !host.isEmpty, !host.contains("["), !host.contains("]") else { return nil }
        self.init(kind: .inferred(forHost: host), host: host, port: port)
    }
}
