// darko-display (MIT). A typed Connect that is plainly one of Your Macs runs that Mac's own LAN-first race
// (`ConnectPlan`, `HostDialOrder`), every address pinned to its key, with the typed address among them and kept as the
// fallback: a typed Tailscale address must not keep the session off a LAN both Macs share.
import Foundation

extension HostAddress {
    /// The port a Host listens on unless told otherwise (`HostAddress`'s default, the connect window's).
    public static let defaultPort: UInt16 = 4433
}

extension HostAddress.Kind {
    /// The kind an address is saved under when nothing else says: Tailscale for its CGNAT range (100.64.0.0/10) and
    /// its ULA prefix (fd7a:115c:a1e0::/48), MagicDNS for `*.ts.net`, LAN otherwise.
    public static func inferred(forHost host: String) -> HostAddress.Kind {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]. "))
        if h.hasSuffix(".ts.net") { return .magicDNS }
        if h.hasPrefix("fd7a:115c:a1e0:") { return .tailscale }
        let octets = h.split(separator: ".").compactMap { UInt8($0) }
        if octets.count == 4, octets[0] == 100, (64 ... 127).contains(octets[1]) { return .tailscale }
        return .lan
    }
}

/// The one saved Mac a typed endpoint plainly is, and how that was told.
public struct TypedHostMatch: Sendable, Equatable {
    public enum Basis: Sendable, Equatable {
        /// The typed endpoint, host and port, is one of the record's saved addresses: every dial of it is pinned to the
        /// Mac's key, never trust on first use; another key there is surfaced (`target`).
        case address
        /// The typed host only carries the Mac's name: a bare name, an mDNS `.local` or a MagicDNS `*.ts.net` name
        /// whose first label is the record's name or one of its saved host names' (in whatever domain:
        /// `studio.other.ts.net` for a Mac saved as `studio.home.ts.net`), on a port the record listens on. A guess: no
        /// other address is dialed until the typed endpoint itself proves it holds the Mac's key
        /// (`AddressProbeRule.Awaited.proof`).
        case name
    }

    public var record: HostRecordV1
    public var basis: Basis
    /// What was typed, as an address: the saved address itself when it is one (`Basis.address`), else the host as
    /// typed (its kind from the host, `HostAddress.Kind.inferred`).
    public var typed: HostAddress

    /// The key every address of this Connect is asked with, and dialed pinned to: the saved Mac's.
    public var pin: String { record.fp }

    /// What a typed `host:port` is among Your Macs (live records only):
    /// - one of their saved endpoints, host and port (case, brackets and a trailing dot aside): that Mac
    ///   (`Basis.address`). A key typed under Advanced (`typedKey`) or pinned on this device for `host:port`
    ///   (`localPin`) picks among Macs sharing the endpoint; one that is none of theirs leaves it as typed, dialed
    ///   with that key. Two or more Macs and no key to pick: `ambiguousSavedEndpoint`, never trust on first use;
    /// - a saved host on another port: as typed (the port is the user's explicit choice of endpoint);
    /// - else the name of exactly one Mac on one of its ports (`Basis.name`), with no other key typed or pinned;
    /// - else as typed.
    public static func resolve(host: String, port: UInt16, typedKey: String = "", localPin: String? = nil,
                               among records: [HostRecordV1]) -> TypedHostResolution {
        let typedHost = hostKey(host)
        guard !typedHost.isEmpty else { return .asTyped }
        let live = records.filter { !$0.removed }
        let key = typedKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let keys = [key.isEmpty ? nil : key, localPin].compactMap { $0 }.map(HostRecordV1.canonicalFingerprint)
        func agrees(_ record: HostRecordV1) -> Bool { keys.allSatisfy { $0 == record.fp } }

        // Exact: a saved endpoint, host and port.
        var exact: [(record: HostRecordV1, address: HostAddress)] = []
        for record in live {
            if let saved = record.addrs.first(where: { hostKey($0.host) == typedHost && $0.port == port }) {
                exact.append((record, saved))
            }
        }
        if !exact.isEmpty {
            let picked = exact.filter { agrees($0.record) }
            if picked.count == 1, let only = picked.first {
                return .match(TypedHostMatch(record: only.record, basis: .address, typed: only.address))
            }
            // A key typed or pinned here that none of them has: this device's own pin, as typed.
            if picked.isEmpty { return .asTyped }
            return .ambiguousSavedEndpoint(picked.map(\.record))
        }
        // A saved host on another port: another endpoint, chosen explicitly.
        if live.contains(where: { $0.addrs.contains { hostKey($0.host) == typedHost } }) { return .asTyped }

        // A name: only a guess, raced for proof.
        guard let typedName = machineName(host) else { return .asTyped }
        let named = live.filter { record in
            record.addrs.contains { $0.port == port } && names(of: record).contains(typedName)
        }
        guard named.count == 1, let record = named.first, agrees(record) else { return .asTyped }
        let trimmed = host.trimmingCharacters(in: .whitespaces)
        return .match(TypedHostMatch(record: record, basis: .name,
                                     typed: HostAddress(kind: .inferred(forHost: trimmed), host: trimmed, port: port)))
    }

    /// What its Connect may dial besides what was typed: the Mac's addresses, no relay or Direct Wireless. A custom port
    /// (not `HostAddress.defaultPort`) is the user's explicit choice of endpoint: only those on that port.
    public var authority: DialAuthority {
        .addresses(port: typed.port == HostAddress.defaultPort ? nil : typed.port)
    }

    /// How the probe waits for the typed address, at `index` in the race (`AddressProbeRule.Awaited`): a saved
    /// endpoint within the Happy Eyeballs grace (its answer with another key is then surfaced), a name for its proof.
    public func awaited(at index: Int) -> AddressProbeRule.Awaited {
        basis == .address ? .withinGrace(index) : .proof(index)
    }

    /// What the Connect dials once its race (`ConnectPlan(typed:…)`) is over, or at once (`.unanswered`) when there was
    /// nothing to race: an address that answered with the Mac's key, pinned; else a saved endpoint pinned to that key,
    /// so that when it presents another one (`typedPresentedAnotherKey`) the Viewer stops at the mismatch and says so
    /// rather than trusting it on first use; else, for a name, what was typed, by this device's own pin rules (it is
    /// another Mac, or it never proved it is this one).
    public func target(_ outcome: ConnectPlan.Outcome, typedPresentedAnotherKey: Bool) -> TypedConnectTarget {
        if !typedPresentedAnotherKey, case .answered(let address) = outcome { return .pinned(address) }
        return basis == .address ? .pinned(typed) : .asTyped
    }

    // MARK: Names

    /// Trimmed, lower-case, without brackets or a trailing dot; an IPv6 literal in its canonical form
    /// (`canonicalIPv6`): a spelling that missed its saved endpoint would be dialed on trust on first use.
    static func hostKey(_ host: String) -> String {
        var h = host.trimmingCharacters(in: .whitespaces).lowercased()
        if h.hasPrefix("["), h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        while h.hasSuffix(".") { h.removeLast() }
        return canonicalIPv6(h) ?? h
    }

    /// An IPv6 literal's canonical text (RFC 5952, as `inet_ntop` writes it: `2001:DB8:0:0:0:0:0:89` is
    /// `2001:db8::89`), its `%scope` kept as written; nil for anything else.
    static func canonicalIPv6(_ host: String) -> String? {
        var address = Substring(host)
        var scope: Substring = ""
        if let percent = host.firstIndex(of: "%") {
            address = host[..<percent]
            scope = host[percent...]
        }
        var v6 = in6_addr()
        guard address.contains(":"), inet_pton(AF_INET6, String(address), &v6) == 1 else { return nil }
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &v6, &text, socklen_t(text.count)) != nil else { return nil }
        let canonical = text.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        return canonical + scope
    }

    /// The machine name a host name carries: the first label of a bare name (`studio`), an mDNS name
    /// (`studio.local`) or a MagicDNS one (`studio.tail1234.ts.net`). Nil for an IP literal, or any other DNS name
    /// (`studio.example.com` names whatever its zone says).
    static func machineName(_ host: String) -> String? {
        let h = hostKey(host)
        guard !h.isEmpty, !isIPLiteral(h) else { return nil }
        let labels = h.split(separator: ".", omittingEmptySubsequences: false)
        guard let first = labels.first, !first.isEmpty else { return nil }
        guard labels.count == 1 || h.hasSuffix(".local") || h.hasSuffix(".ts.net") else { return nil }
        return String(first)
    }

    /// A record's names: what it's saved as, and its saved host names' machine names.
    static func names(of record: HostRecordV1) -> Set<String> {
        var names = Set(record.addrs.compactMap { machineName($0.host) })
        let saved = record.name.trimmingCharacters(in: .whitespaces).lowercased()
        if !saved.isEmpty, !isIPLiteral(saved) { names.insert(saved) }
        return names
    }

    static func isIPLiteral(_ host: String) -> Bool {
        var h = host
        if let percent = h.firstIndex(of: "%") { h = String(h[..<percent]) }
        var v4 = in_addr()
        var v6 = in6_addr()
        return inet_pton(AF_INET, h, &v4) == 1 || inet_pton(AF_INET6, h, &v6) == 1
    }
}

/// What a typed Connect is among Your Macs (`TypedHostMatch.resolve`).
public enum TypedHostResolution: Sendable, Equatable {
    /// Plainly one saved Mac: its race (`ConnectPlan(typed:…)`).
    case match(TypedHostMatch)
    /// Dialed as typed, by this device's own pin rules: no saved endpoint, or one this device holds another key for
    /// (typed or pinned here), which that dial pins.
    case asTyped
    /// A saved endpoint of two or more Macs, and no key typed or pinned here to tell which: dialed as typed, it would
    /// trust whatever answers there on first use, so it isn't dialed (connect from the Mac's row, or type its key).
    case ambiguousSavedEndpoint([HostRecordV1])
}

/// Where a typed Connect that matched a saved Mac goes.
public enum TypedConnectTarget: Sendable, Equatable {
    /// Dial this address pinned to the saved Mac's key.
    case pinned(HostAddress)
    /// Dial what was typed, as the Viewer would have without the match.
    case asTyped
}

extension ConnectPlan {
    /// A typed Connect's race: the matched Mac's own, with the typed address among its addresses where its kind puts it
    /// (a typed Tailscale address behind the Mac's LAN address on this link), each asked once, all pinned to the Mac's
    /// key (`TypedHostMatch.pin`), only those it may dial (`TypedHostMatch.authority`). The typed address is the fallback.
    public init(typed match: TypedHostMatch, lastWorking: String?, networks: OnLinkNetworks,
                sightings: [HostAddress]) {
        let allows = match.authority.allows
        race = HostDialOrder.ordered(match.record.addrs.filter(allows) + [match.typed], lastWorking: lastWorking,
                                     networks: networks, freshLAN: sightings.filter(allows))
        fallback = match.typed
    }
}
