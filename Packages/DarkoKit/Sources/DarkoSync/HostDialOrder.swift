// darko-display (MIT). The order a saved Mac's addresses are dialed in (Wave 6A-1): an address verified on this
// device's own link first, then the rest as before (the one that last worked here, LAN, Tailscale, MagicDNS).
//
// The address that last worked used to lead outright, so once a session went over Tailscale every later Connect
// tried Tailscale first even with both Macs on the same Wi-Fi (live R7, 2026-12-06: dialed 100.69.33.52 beside
// 192.168.50.89). There, one TCP stream carried 137 Mbit/s over the LAN against 80 over Tailscale, and direct-LAN
// sessions scrolled at +58 % the bitrate with a third the worst-case glass-to-glass (Diag 6). The race still asks
// every address at once, pinned to the Host's key, with Tailscale kept as the fallback behind the LAN's grace.

import Foundation

/// The IP networks this device is on now (its up, non-loopback, non-point-to-point interfaces: a VPN or Tailscale
/// tunnel isn't a link), for telling whether an address is reachable on the local link.
public struct OnLinkNetworks: Sendable, Equatable {
    public struct Network: Sendable, Equatable {
        /// 4 (IPv4) or 16 (IPv6) bytes each.
        public var address: [UInt8]
        public var mask: [UInt8]
        public var interface: String

        public init(address: [UInt8], mask: [UInt8], interface: String) {
            self.address = address
            self.mask = mask
            self.interface = interface
        }
    }

    public var networks: [Network]

    public init(networks: [Network]) {
        self.networks = networks
    }

    /// From `getifaddrs` now.
    public static func current() -> OnLinkNetworks {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return OnLinkNetworks(networks: []) }
        defer { freeifaddrs(head) }
        var networks: [Network] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
                  flags & IFF_POINTOPOINT == 0,
                  let addr = entry.pointee.ifa_addr, let mask = entry.pointee.ifa_netmask else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            switch Int32(addr.pointee.sa_family) {
            case AF_INET:
                let a = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { bytes(of: $0.pointee.sin_addr) }
                let m = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { bytes(of: $0.pointee.sin_addr) }
                networks.append(Network(address: a, mask: m, interface: name))
            case AF_INET6:
                let a = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { bytes(of: $0.pointee.sin6_addr) }
                let m = mask.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { bytes(of: $0.pointee.sin6_addr) }
                networks.append(Network(address: a, mask: m, interface: name))
            default:
                break
            }
        }
        return OnLinkNetworks(networks: networks)
    }

    private static func bytes<T>(of value: T) -> [UInt8] {
        withUnsafeBytes(of: value) { Array($0) }
    }

    /// The interface `host` is on-link through, or nil: an IP literal inside one of the networks, or an IPv6
    /// link-local address ("link"). An mDNS `.local` name proves nothing by itself: a saved one resolves on
    /// whatever link this device is on now, the Host's or not (a café's), so it counts only beside a fresh
    /// sighting (`HostDialOrder.ordered`'s `freshLAN`).
    public func interface(for host: String) -> String? {
        var h = host.trimmingCharacters(in: .whitespaces)
        if h.hasPrefix("["), h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        if let percent = h.firstIndex(of: "%") { h = String(h[..<percent]) }
        var v4 = in_addr()
        if inet_pton(AF_INET, h, &v4) == 1 { return match(Self.bytes(of: v4)) }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, h, &v6) == 1 {
            let b = Self.bytes(of: v6)
            if b[0] == 0xfe && b[1] & 0xc0 == 0x80 { return "link" } // fe80::/10
            return match(b)
        }
        return nil
    }

    public func contains(host: String) -> Bool { interface(for: host) != nil }

    /// An mDNS name (`Studio.local`, `studio.local.`), lowercased without its trailing dot; nil otherwise.
    public static func mDNSName(_ host: String) -> String? {
        var h = host.trimmingCharacters(in: .whitespaces).lowercased()
        if h.hasSuffix(".") { h.removeLast() }
        return h.hasSuffix(".local") ? h : nil
    }

    private func match(_ address: [UInt8]) -> String? {
        for n in networks where n.address.count == address.count && n.mask.count == address.count {
            // A mask of all zeros (a default route's) proves nothing.
            guard n.mask.contains(where: { $0 != 0 }) else { continue }
            if zip(zip(address, n.address), n.mask).allSatisfy({ ($0.0 & $1) == ($0.1 & $1) }) { return n.interface }
        }
        return nil
    }
}

/// A Host the local network lists now (Bonjour `_glassact._udp`: its TXT `host` and `port`, its service name).
/// A listing is no identity: anyone on the network can announce any name.
public struct LANSighting: Sendable, Equatable {
    public var name: String
    public var host: String
    public var port: UInt16

    public init(name: String, host: String, port: UInt16) {
        self.name = name
        self.host = host
        self.port = port
    }
}

public enum HostDialOrder {
    /// At most this many sightings join one Connect when none matches the record (`lanSightings`).
    public static let unmatchedSightingLimit = 8

    /// The sightings that may be `record`'s Mac, as LAN addresses for `ordered`'s `freshLAN`: those whose TXT `host`
    /// is one of the record's own host names; failing any, those whose service name is the record's name (the rule
    /// USB dials use, `DirectLinkMatching.usbMatch`). Failing both, when none of the record's addresses is on this
    /// device's link (a Mac first saved over Tailscale is named after that IP, `HostRecordV1.defaultName`, so neither
    /// rule can ever match it), every sighting not plainly another saved Mac's (`otherRecords`: their host names and
    /// names), at most `limit`. A match is a guess, not trust: the race asks every address pinned to the record's key
    /// — a sighting of another Mac fails its handshake (nothing is sent to it) — and only the race's winner is ever
    /// dialed (`ConnectPlan`).
    public static func lanSightings(for record: HostRecordV1, among sightings: [LANSighting],
                                    networks: OnLinkNetworks, otherRecords: [HostRecordV1] = [],
                                    limit: Int = unmatchedSightingLimit) -> [HostAddress] {
        func normalized(_ host: String) -> String {
            var h = host.trimmingCharacters(in: .whitespaces).lowercased()
            while h.hasSuffix(".") { h.removeLast() }
            return h
        }
        let listed = sightings.filter { !normalized($0.host).isEmpty }
        let hosts = Set(record.addrs.map { normalized($0.host) }.filter { !$0.isEmpty })
        var matched = listed.filter { hosts.contains(normalized($0.host)) }
        if matched.isEmpty, !record.name.isEmpty {
            matched = listed.filter { $0.name == record.name }
        }
        if matched.isEmpty, !record.addrs.contains(where: { $0.kind == .lan && networks.contains(host: $0.host) }) {
            let others = otherRecords.filter { $0.fp != record.fp }
            let otherHosts = Set(others.flatMap { $0.addrs.map { normalized($0.host) } })
            let otherNames = Set(others.map(\.name))
            matched = listed.filter { !otherHosts.contains(normalized($0.host)) && !otherNames.contains($0.name) }
        }
        return matched.prefix(max(0, limit)).map { HostAddress(kind: .lan, host: $0.host, port: $0.port) }
    }

    /// The dial order: first the LAN addresses verified on this device's link now (`onLink`) and the Host's fresh
    /// local-network sightings (`freshLAN`, Bonjour: merged even when the record has only Tailscale), the one that
    /// last worked here (by `pinKey`) first among them; then every other address as before — the one that last
    /// worked here, then LAN (an off-link one: a public or VPN address the record calls LAN), Tailscale, MagicDNS,
    /// any other kind — each in the record's own order. One per `pinKey`; nothing dropped.
    public static func ordered(_ addresses: [HostAddress], lastWorking: String?, onLink: (HostAddress) -> Bool,
                               freshLAN: [HostAddress] = []) -> [HostAddress] {
        let rank: [HostAddress.Kind: Int] = [.lan: 0, .tailscale: 1, .magicDNS: 2]
        var local: [HostAddress] = []
        var remote: [HostAddress] = []
        for a in addresses {
            if a.kind == .lan && onLink(a) { local.append(a) } else { remote.append(a) }
        }
        local += freshLAN
        func lastWorkingFirst(_ list: [HostAddress]) -> [HostAddress] {
            guard let lastWorking, let i = list.firstIndex(where: { $0.pinKey == lastWorking }) else { return list }
            var l = list
            l.insert(l.remove(at: i), at: 0)
            return l
        }
        let remoteSorted = remote.enumerated().sorted { a, b in
            let ra = a.element.pinKey == lastWorking ? -1 : rank[a.element.kind] ?? 3
            let rb = b.element.pinKey == lastWorking ? -1 : rank[b.element.kind] ?? 3
            return ra == rb ? a.offset < b.offset : ra < rb
        }.map(\.element)
        var seen = Set<String>()
        return (lastWorkingFirst(local) + remoteSorted).filter { seen.insert($0.pinKey).inserted }
    }

    /// `ordered` with addresses checked against this device's networks now. A saved `.local` name is on-link
    /// only while `freshLAN` holds a sighting of the same name: by its suffix alone, a Mac saved at home led a
    /// remembered Tailscale address at a café, and its mDNS lookup held the race's Happy Eyeballs grace.
    public static func ordered(_ addresses: [HostAddress], lastWorking: String?, networks: OnLinkNetworks,
                               freshLAN: [HostAddress] = []) -> [HostAddress] {
        let sighted = Set(freshLAN.compactMap { OnLinkNetworks.mDNSName($0.host) })
        return ordered(addresses, lastWorking: lastWorking, onLink: { a in
            if let name = OnLinkNetworks.mDNSName(a.host) { return sighted.contains(name) }
            return networks.contains(host: a.host)
        }, freshLAN: freshLAN)
    }
}

/// One Connect's addresses (Wave 6): `race`, every address asked at once pinned to the record's key — the saved ones
/// in dial order with the Mac's LAN sightings merged in (`HostDialOrder.ordered`'s `freshLAN`) — and `fallback`, the
/// first saved address in dial order, which a Connect no address answered dials (the relay or a Direct Wireless link
/// won and dials through it, or nothing answered). A sighting is unverified: only its own handshake in the race
/// (`target(.answered)`) makes it a dial target, so only then can the dial pin it (`knownHosts`); a fallback is always
/// a saved address, and a race with a sighting in it is never skipped (`needsRace`).
public struct ConnectPlan: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        /// This address answered the race with the record's key.
        case answered(HostAddress)
        case relay
        case link
        case unanswered
    }

    public var race: [HostAddress]
    public var fallback: HostAddress

    /// Nil when the record has no saved address (nothing to fall back to: a Connect does nothing, as before).
    public init?(saved: [HostAddress], lastWorking: String?, networks: OnLinkNetworks, sightings: [HostAddress]) {
        guard let first = HostDialOrder.ordered(saved, lastWorking: lastWorking, networks: networks).first else {
            return nil
        }
        fallback = first
        race = HostDialOrder.ordered(saved, lastWorking: lastWorking, networks: networks, freshLAN: sightings)
    }

    /// Whether the addresses are raced: more than one address, a relay, or a link to look for. Otherwise the one
    /// address — a saved one — is dialed at once.
    public func needsRace(relay: Bool, link: Bool) -> Bool {
        race.count > 1 || relay || link
    }

    /// Where the dial goes: the address that answered, else the fallback.
    public func target(_ outcome: Outcome) -> HostAddress {
        if case .answered(let address) = outcome { return address }
        return fallback
    }
}

/// Which of a saved Mac's addresses a Connect dials, from the answers so far (in dial order). Pure: the Mac Viewer's
/// probe (`AddressRace`) feeds it the answers as they come (moved here from the app in Wave 10B-2, with `awaiting`).
public enum AddressProbeRule {
    public enum Verdict: Equatable, Sendable {
        /// An address ahead of the first that answered (or the awaited one) may still answer, within its grace.
        case wait
        case dial(Int)
        /// Every address failed (or the one whose proof was awaited never gave it).
        case noneAnswered
    }

    /// A typed Connect's typed address (`TypedHostMatch.awaited(at:)`), by index, waited for besides the addresses
    /// ahead of the first that answered.
    public enum Awaited: Equatable, Sendable {
        /// A saved endpoint: waited for within the Happy Eyeballs grace wherever it stands, so its answer with
        /// another key can still end the probe (`TypedHostMatch.target`'s `typedPresentedAnotherKey`); it never
        /// changes which address is dialed.
        case withinGrace(Int)
        /// A name only: its answer with the record's key is the proof that it is the Mac. Until it comes nothing is
        /// dialed, whatever else answered and however long the grace; without it (it failed, or the deadline came)
        /// nothing answered (Wave 10B-2 review: no silent redirect to the Mac's other addresses).
        case proof(Int)

        /// The awaited address, in dial order.
        public var index: Int {
            switch self {
            case .withinGrace(let index), .proof(let index): index
            }
        }
    }

    /// `answers`: per address, nil while it hasn't answered, else whether it reached the record's key. The first
    /// address that answered is dialed once every address ahead of it has failed, or once `graceOver` (the Happy
    /// Eyeballs grace since the first answer ran out) whatever those still pending do. `awaiting`: `Awaited`.
    public static func verdict(_ answers: [Bool?], graceOver: Bool, awaiting: Awaited? = nil) -> Verdict {
        if case .proof(let index)? = awaiting {
            guard answers.indices.contains(index) else { return .noneAnswered }
            switch answers[index] {
            case nil: return .wait
            case false?: return .noneAnswered
            case true?: break
            }
        }
        guard let first = answers.firstIndex(where: { $0 == true }) else {
            return answers.contains(where: { $0 == nil }) ? .wait : .noneAnswered
        }
        let aheadPending = answers[..<first].contains { $0 == nil }
        var awaitedPending = false
        if case .withinGrace(let index)? = awaiting {
            awaitedPending = answers.indices.contains(index) && answers[index] == nil
        }
        return (aheadPending || awaitedPending) && !graceOver ? .wait : .dial(first)
    }

    /// At the probe's deadline: an address still pending failed.
    public static func verdictAtDeadline(_ answers: [Bool?], awaiting: Awaited? = nil) -> Verdict {
        verdict(answers.map { $0 ?? false }, graceOver: true, awaiting: awaiting)
    }
}
