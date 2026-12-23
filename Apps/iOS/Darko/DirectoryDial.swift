// darko-display (MIT). A saved Mac's Connect: every address it was saved with, each pinned to the record's one key
// (never trust on first use). The path race asks them all at once and marks the one it reached (`select`).
import DarkoSync

struct DirectoryDial: Equatable {
    /// The record's key, canonical: every address is dialed pinned to it.
    let fingerprint: String
    let name: String
    /// In dial order, one per `pinKey`.
    let addresses: [HostAddress]
    /// The address the race reached, or until then the first.
    private(set) var current: HostAddress
    /// How many of its dials stayed silent (`fallback`).
    private var silentDials = 0

    /// Nil without a key or an address.
    init?(fingerprint: String, name: String, addresses: [HostAddress]) {
        let fp = HostRecordV1.canonicalFingerprint(fingerprint)
        var seen = Set<String>()
        let unique = addresses.filter { seen.insert($0.pinKey).inserted }
        guard !fp.isEmpty, let first = unique.first else { return nil }
        self.fingerprint = fp
        self.name = name
        self.addresses = unique
        current = first
    }

    mutating func select(_ address: HostAddress) { current = address }

    /// The one of `usable` (its addresses) to dial when the race heard nothing: a slow link can miss a probe's time and
    /// still carry a dial, and a Host may not answer sign-in queries. The next one each time a dial stays silent.
    func fallback(among usable: [HostAddress]) -> HostAddress? {
        usable.isEmpty ? nil : usable[silentDials % usable.count]
    }

    /// A dial of one of its addresses ended without a word from the Mac.
    mutating func stayedSilent() { silentDials += 1 }

    /// The dial about to be made is this one's: its current address, pinned to its key.
    func isDialing(host: String, port: UInt16, fingerprint: String) -> Bool {
        HostAddress(kind: current.kind, host: host, port: port).pinKey == current.pinKey
            && HostRecordV1.canonicalFingerprint(fingerprint) == self.fingerprint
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
}
