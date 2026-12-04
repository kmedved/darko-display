// darko-display (MIT). A saved Mac's Connect (UI blueprint §13): every address it was saved with, each pinned to the
// record's one key (never trust on first use), tried in turn. The address that last worked on this device goes first,
// then the LAN, Tailscale and MagicDNS ones; a dial that never reaches the Mac moves to the next address, wrapping, so
// a Mac saved at home is still reachable away from it over Tailscale. M2: the path selector (direct addresses raced
// with the Zero-VPN relay) marks the address it reached (`select`).
import DarkoSync

struct DirectoryDial: Equatable {
    /// The record's key, canonical: every address is dialed pinned to it.
    let fingerprint: String
    let name: String
    /// In dial order, one per `pinKey`.
    let addresses: [HostAddress]
    private(set) var index = 0

    /// Nil without a key or an address.
    init?(fingerprint: String, name: String, addresses: [HostAddress]) {
        let fp = HostRecordV1.canonicalFingerprint(fingerprint)
        var seen = Set<String>()
        let unique = addresses.filter { seen.insert($0.pinKey).inserted }
        guard !fp.isEmpty, !unique.isEmpty else { return nil }
        self.fingerprint = fp
        self.name = name
        self.addresses = unique
    }

    var current: HostAddress { addresses[index] }

    /// The next address (wrapping).
    @discardableResult
    mutating func advance() -> HostAddress {
        index = (index + 1) % addresses.count
        return current
    }

    /// The path selector reached the Mac at `address` (one of these): it is the current one from now on. False when
    /// it isn't one of the dial's addresses.
    @discardableResult
    mutating func select(_ address: HostAddress) -> Bool {
        guard let i = addresses.firstIndex(where: { $0.pinKey == address.pinKey }) else { return false }
        index = i
        return true
    }

    /// The dial about to be made is this one's: its current address, pinned to its key.
    func isDialing(host: String, port: UInt16, fingerprint: String) -> Bool {
        HostAddress(kind: current.kind, host: host, port: port).pinKey == current.pinKey
            && HostRecordV1.canonicalFingerprint(fingerprint) == self.fingerprint
    }

    /// Dial order: the address that last worked here (by `pinKey`), then LAN, Tailscale, MagicDNS, then any other
    /// kind a newer build saved, each kind in the record's own order; one per `pinKey`.
    static func ordered(_ addresses: [HostAddress], lastWorking: String?) -> [HostAddress] {
        let rank: [HostAddress.Kind: Int] = [.lan: 0, .tailscale: 1, .magicDNS: 2]
        let sorted = addresses.enumerated().sorted { a, b in
            let ra = a.element.pinKey == lastWorking ? -1 : rank[a.element.kind] ?? 3
            let rb = b.element.pinKey == lastWorking ? -1 : rank[b.element.kind] ?? 3
            return ra == rb ? a.offset < b.offset : ra < rb
        }.map(\.element)
        var seen = Set<String>()
        return sorted.filter { seen.insert($0.pinKey).inserted }
    }

    /// The address's kind in a settings row.
    static func kindTitle(_ kind: HostAddress.Kind) -> String {
        switch kind {
        case .lan: "LAN"
        case .tailscale: "Tailscale"
        case .magicDNS: "MagicDNS"
        default: kind.rawValue
        }
    }

    /// How the address reaches the Mac, for the connect screen's hint.
    static func route(_ address: HostAddress) -> String {
        switch address.kind {
        case .lan: "on the local network"
        case .tailscale: "over Tailscale"
        case .magicDNS: "over Tailscale (MagicDNS)"
        default: "at \(address.host)"
        }
    }
}
