import DarkoSync
import Foundation
import Testing

@Suite("CoverHostCatalog")
struct CoverHostCatalogTests {
    private static let t0 = Date(timeIntervalSince1970: 1_765_224_858)

    private func record(name: String, fpByte: UInt8, hosts: [(String, UInt16)] = []) -> HostRecordV1 {
        let fp = String(repeating: String(format: "%02x", fpByte), count: 32)
        let addrs = hosts.map { HostAddress(kind: .inferred(forHost: $0.0), host: $0.0, port: $0.1) }
        return HostRecordV1(fp: fp, name: name, addrs: addrs, editedAt: Self.t0)
    }

    @Test("Device symbols distinguish Mac mini, Mac Studio, MacBooks and desktops")
    func deviceSymbols() {
        #expect(MacDeviceSymbol.symbol(name: "Mac mini") == "macmini")
        #expect(MacDeviceSymbol.symbol(name: "Mac Studio") == "macstudio")
        #expect(MacDeviceSymbol.symbol(name: "MacBook Air") == "laptopcomputer")
        #expect(MacDeviceSymbol.symbol(name: "MacBook Pro (M5)") == "laptopcomputer")
        #expect(MacDeviceSymbol.symbol(name: "MacBook Pro 16-inch",
                                       addresses: [HostAddress(kind: .magicDNS, host: "macpro16.taild8f5ba.ts.net")])
                == "laptopcomputer")
        #expect(MacDeviceSymbol.symbol(name: "Desk Mac") == "desktopcomputer")
        #expect(MacDeviceSymbol.symbol(name: "Desk Mac", isLaptopHint: true) == "laptopcomputer")
    }

    @Test("Unique Bonjour match badges the saved Mac Nearby and removes the duplicate row")
    func uniqueNearbyMergesIntoSavedRow() {
        let mini = record(name: "Mac mini", fpByte: 0x11,
                          hosts: [("konstantins-mac-mini.local", 4433), ("konstantins-mac-mini.taild8f5ba.ts.net", 4433)])
        let studio = record(name: "Mac Studio", fpByte: 0x22, hosts: [("Mac-Studio.local", 4433)])
        let nearby = [
            CoverNearbyEntry(name: "Konstantin’s Mac mini", host: "KONSTANTINS-MAC-MINI.LOCAL.", port: 4433,
                             isLaptop: false),
            CoverNearbyEntry(name: "Guest MacBook", host: "guest-book.local", port: 4433, isLaptop: true),
        ]

        let catalog = CoverHostCatalog.build(saved: [mini, studio], nearby: nearby)
        #expect(catalog.saved.count == 2)
        #expect(catalog.saved[0].badge == .nearby)
        #expect(catalog.saved[0].symbol == "macmini")
        #expect(catalog.saved[0].matchedNearby?.name == "Konstantin’s Mac mini")
        #expect(catalog.saved[1].badge == nil)
        #expect(catalog.saved[1].symbol == "macstudio")
        #expect(catalog.otherNearby.map(\.name) == ["Guest MacBook"])
    }

    @Test("Different port on the same hostname stays unmerged in otherNearby")
    func differentPortDoesNotMerge() {
        let mini = record(name: "Mac mini", fpByte: 0x11, hosts: [("konstantins-mac-mini.local", 4433)])
        let otherPort = CoverNearbyEntry(name: "Mac mini alt", host: "konstantins-mac-mini.local", port: 4434,
                                         isLaptop: false)
        let catalog = CoverHostCatalog.build(saved: [mini], nearby: [otherPort])
        #expect(catalog.saved[0].badge == nil)
        #expect(catalog.otherNearby == [otherPort])
    }

    @Test("Duplicate saved names get flagged and ambiguous endpoints keep Nearby visible")
    func duplicateNamesAndAmbiguousEndpoint() {
        let airLive = record(name: "MacBook Air", fpByte: 0x33, hosts: [("konstantins-macbook-air.local", 4433)])
        let airStale = record(name: "  macbook air ", fpByte: 0x44, hosts: [("konstantins-macbook-air.local", 4433)])
        let nearbyAir = CoverNearbyEntry(name: "Konstantin’s MacBook Air", host: "konstantins-macbook-air.local",
                                         port: 4433, isLaptop: true)

        let catalog = CoverHostCatalog.build(saved: [airLive, airStale], nearby: [nearbyAir])
        #expect(catalog.saved.allSatisfy { $0.hasDuplicateName })
        #expect(catalog.saved.allSatisfy { $0.badge == nil })
        #expect(catalog.otherNearby == [nearbyAir])
    }

    @Test("Badge precedence prefers Connected > Wired > Nearby > Direct and splits switchTargets")
    func badgePrecedenceAndConnectedSplit() {
        let studio = record(name: "Mac Studio", fpByte: 0x10, hosts: [("Mac-Studio.local", 4433)])
        let air = record(name: "MacBook Air", fpByte: 0x20, hosts: [("air.local", 4433)])
        let pro = record(name: "MacBook Pro", fpByte: 0x30, hosts: [("pro.local", 4433)])
        let mini = record(name: "Mac mini", fpByte: 0x40, hosts: [("mini.local", 4433)])

        let catalog = CoverHostCatalog.build(
            saved: [studio, air, pro, mini],
            nearby: [CoverNearbyEntry(name: "Pro", host: "pro.local", port: 4433, isLaptop: true)],
            wiredFingerprints: [studio.fp, air.fp],
            directFingerprints: [mini.fp],
            connectedFingerprint: studio.fp
        )

        #expect(catalog.current?.record.fp == studio.fp)
        #expect(catalog.current?.badge == .connected)
        #expect(catalog.switchTargets.map(\.record.name) == ["MacBook Air", "MacBook Pro", "Mac mini"])
        #expect(catalog.saved[1].badge == .wired)
        #expect(catalog.saved[2].badge == .nearby)
        #expect(catalog.saved[3].badge == .direct)
    }
}
