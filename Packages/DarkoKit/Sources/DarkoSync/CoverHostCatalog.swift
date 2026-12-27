// darko-display (MIT). Pure presentation catalog for the iPhone Duo cover host list (and shared Mac device symbols):
// matches live Bonjour / USB / Direct Wireless sightings to saved Macs by normalized endpoint (`HostAddress.pinKey`),
// keeps unmatched or ambiguous endpoints reachable for key recovery, flags duplicate saved names for key
// disambiguation, and splits the currently connected Mac from switch targets.
import Foundation

/// Hardware-shaped SF Symbol inferred from a Mac's name, saved hostnames and optional Bonjour laptop flag.
public enum MacDeviceSymbol {
    public static func symbol(name: String, addresses: [HostAddress] = [], isLaptopHint: Bool? = nil) -> String {
        let lowerName = name.lowercased()
        let haystacks = [lowerName] + addresses.map { $0.host.lowercased() }
        if haystacks.contains(where: { $0.contains("studio") }) { return "macstudio" }
        if haystacks.contains(where: { $0.contains("mini") }) { return "macmini" }
        if isLaptopHint == true { return "laptopcomputer" }
        if haystacks.contains(where: { $0.contains("macbook") }) { return "laptopcomputer" }
        if hasToken("air", in: lowerName) { return "laptopcomputer" }
        return "desktopcomputer"
    }

    private static func hasToken(_ token: String, in text: String) -> Bool {
        text.split { !$0.isLetter && !$0.isNumber }.contains { $0 == token }
    }
}

/// One live Bonjour Mac as handed to `CoverHostCatalog`, without importing `GlassActSession`.
public struct CoverNearbyEntry: Equatable, Hashable, Sendable, Identifiable {
    public var id: String { pinKey }
    public let name: String
    public let host: String
    public let port: UInt16
    public let isLaptop: Bool
    public let isWired: Bool

    public init(name: String, host: String, port: UInt16, isLaptop: Bool, isWired: Bool = false) {
        self.name = name
        self.host = host
        self.port = port
        self.isLaptop = isLaptop
        self.isWired = isWired
    }

    /// Normalized `host:port` matching `HostAddress.pinKey`.
    public var pinKey: String {
        HostAddress(kind: .lan, host: host, port: port).pinKey
    }

    public var symbol: String {
        MacDeviceSymbol.symbol(name: name, addresses: [HostAddress(kind: .lan, host: host, port: port)],
                               isLaptopHint: isLaptop)
    }
}

/// Pure view model for the cover host list (standalone launch and in-session switch sheet).
public struct CoverHostCatalog: Equatable, Sendable {
    public enum Badge: Equatable, Sendable {
        case connected
        case wired
        case nearby
        case direct
    }

    public struct SavedRow: Equatable, Sendable, Identifiable {
        public var id: String { record.recordName }
        public let record: HostRecordV1
        public let symbol: String
        public let badge: Badge?
        public let hasDuplicateName: Bool
        public let matchedNearby: CoverNearbyEntry?
        public let isConnected: Bool
    }

    public let saved: [SavedRow]
    public let current: SavedRow?
    public let switchTargets: [SavedRow]
    public let otherNearby: [CoverNearbyEntry]

    public static func build(saved: [HostRecordV1],
                             nearby: [CoverNearbyEntry],
                             wiredFingerprints: Set<String> = [],
                             directFingerprints: Set<String> = [],
                             connectedFingerprint: String? = nil) -> CoverHostCatalog {
        let liveSaved = saved.filter { !$0.removed }
        let normalizedConnected = connectedFingerprint
            .map(HostRecordV1.canonicalFingerprint)
            .flatMap { $0.isEmpty ? nil : $0 }
        let normalizedWired = Set(wiredFingerprints.map(HostRecordV1.canonicalFingerprint))
        let normalizedDirect = Set(directFingerprints.map(HostRecordV1.canonicalFingerprint))

        // Count normalized display names so colliding names always show a key disambiguator.
        var nameCounts: [String: Int] = [:]
        for record in liveSaved {
            nameCounts[normalizedName(record.name), default: 0] += 1
        }

        // Index saved Macs by normalized endpoint (`pinKey`) for safe, unique Bonjour deduplication.
        var savedIndicesByPinKey: [String: [Int]] = [:]
        for (index, record) in liveSaved.enumerated() {
            var seenForRecord = Set<String>()
            for address in record.addrs {
                let key = address.pinKey
                if seenForRecord.insert(key).inserted {
                    savedIndicesByPinKey[key, default: []].append(index)
                }
            }
        }

        var matchedBySavedIndex: [Int: CoverNearbyEntry] = [:]
        var unmergedNearby: [CoverNearbyEntry] = []

        for entry in nearby {
            let matches = savedIndicesByPinKey[entry.pinKey] ?? []
            // Merge into a saved row only when the endpoint uniquely identifies one saved Mac; keep unknown Macs and
            // ambiguous endpoints (two saved keys sharing an address) visible in Other Macs Nearby.
            if matches.count == 1, let savedIndex = matches.first {
                if let existing = matchedBySavedIndex[savedIndex] {
                    if entry.isWired && !existing.isWired {
                        matchedBySavedIndex[savedIndex] = entry
                    }
                } else {
                    matchedBySavedIndex[savedIndex] = entry
                }
            } else {
                unmergedNearby.append(entry)
            }
        }

        let rows: [SavedRow] = liveSaved.enumerated().map { index, record in
            let fp = HostRecordV1.canonicalFingerprint(record.fp)
            let nearbyMatch = matchedBySavedIndex[index]
            let isConnected = normalizedConnected == fp
            let isWired = normalizedWired.contains(fp) || (nearbyMatch?.isWired == true)
            let badge: Badge?
            if isConnected {
                badge = .connected
            } else if isWired {
                badge = .wired
            } else if nearbyMatch != nil {
                badge = .nearby
            } else if normalizedDirect.contains(fp) {
                badge = .direct
            } else {
                badge = nil
            }
            let symbol = MacDeviceSymbol.symbol(name: record.name, addresses: record.addrs,
                                                isLaptopHint: nearbyMatch?.isLaptop)
            let duplicate = (nameCounts[normalizedName(record.name)] ?? 0) > 1
            return SavedRow(record: record, symbol: symbol, badge: badge, hasDuplicateName: duplicate,
                            matchedNearby: nearbyMatch, isConnected: isConnected)
        }

        let current = rows.first(where: \.isConnected)
        let switchTargets = rows.filter { !$0.isConnected }
        return CoverHostCatalog(saved: rows, current: current, switchTargets: switchTargets,
                                otherNearby: unmergedNearby)
    }

    private static func normalizedName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
