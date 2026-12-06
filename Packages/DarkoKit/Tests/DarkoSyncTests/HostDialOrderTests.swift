import DarkoSync
import Foundation
import Testing

/// The dial order (Wave 6A-1): a LAN address verified on this device's link beats a sticky Tailscale "last worked"
/// address; everything else keeps its old order, and nothing is dropped.
@Suite struct HostDialOrderTests {
    /// This device on 192.168.50.0/24 (en0) and a ULA 2001:db8:50::/64; a Tailscale tunnel isn't listed (point-to-point).
    static let home = OnLinkNetworks(networks: [
        .init(address: [192, 168, 50, 139], mask: [255, 255, 255, 0], interface: "en0"),
        .init(address: [0x20, 0x01, 0x0d, 0xb8, 0, 0x50] + [UInt8](repeating: 0, count: 9) + [7],
              mask: [UInt8](repeating: 0xff, count: 8) + [UInt8](repeating: 0, count: 8), interface: "en0"),
    ])
    static let lan = HostAddress(kind: .lan, host: "192.168.50.89")
    static let lan2 = HostAddress(kind: .lan, host: "Studio.local")
    static let offLinkLAN = HostAddress(kind: .lan, host: "203.0.113.9") // a public/VPN address the record calls LAN
    static let tailscale = HostAddress(kind: .tailscale, host: "100.69.33.52")
    static let magic = HostAddress(kind: .magicDNS, host: "studio.tail1234.ts.net")

    private func order(_ a: [HostAddress], lastWorking: HostAddress?, fresh: [HostAddress] = [],
                       networks: OnLinkNetworks = home) -> [String] {
        HostDialOrder.ordered(a, lastWorking: lastWorking?.pinKey, networks: networks, freshLAN: fresh).map(\.host)
    }

    @Test func anOnLinkLANAddressBeatsAStickyTailscaleOne() {
        let all = [Self.tailscale, Self.magic, Self.lan]
        #expect(order(all, lastWorking: Self.tailscale) == ["192.168.50.89", "100.69.33.52", "studio.tail1234.ts.net"],
                "the LAN first; Tailscale stays the fallback right behind it")
        #expect(order(all, lastWorking: nil) == ["192.168.50.89", "100.69.33.52", "studio.tail1234.ts.net"])
    }

    @Test func awayFromHomeTheLastWorkingAddressStillLeads() {
        let away = OnLinkNetworks(networks: [.init(address: [10, 0, 0, 5], mask: [255, 255, 255, 0], interface: "en0")])
        let all = [Self.lan, Self.tailscale, Self.magic]
        #expect(order(all, lastWorking: Self.tailscale, networks: away)
                    == ["100.69.33.52", "192.168.50.89", "studio.tail1234.ts.net"])
        #expect(order(all, lastWorking: nil, networks: away) == ["192.168.50.89", "100.69.33.52", "studio.tail1234.ts.net"],
                "with nothing remembered, the old kind order")
    }

    @Test func theLastWorkingAddressBreaksTiesWithinItsLocality() {
        let all = [Self.lan, Self.lan2, Self.offLinkLAN, Self.tailscale]
        let sighting = HostAddress(kind: .lan, host: "studio.local.") // Bonjour sees it now
        #expect(order(all, lastWorking: Self.lan2, fresh: [sighting])
                    == ["Studio.local", "192.168.50.89", "203.0.113.9", "100.69.33.52"],
                "on-link: the remembered one first; then the off-link LAN address ahead of Tailscale, as before")
        #expect(order(all, lastWorking: Self.offLinkLAN, fresh: [sighting])
                    == ["192.168.50.89", "Studio.local", "203.0.113.9", "100.69.33.52"],
                "an off-link address that last worked leads only the remote group")
    }

    /// A saved `.local` name, by its suffix alone, isn't on this link: away from home it led a remembered
    /// Tailscale address, and its mDNS lookup held the race's 200 ms Happy Eyeballs grace.
    @Test func awayFromHomeASavedLocalNameDoesntLeadTheLastWorkingAddress() {
        let away = OnLinkNetworks(networks: [.init(address: [10, 0, 0, 5], mask: [255, 255, 255, 0], interface: "en0")])
        let all = [Self.lan2, Self.tailscale]
        #expect(order(all, lastWorking: Self.tailscale, networks: away) == ["100.69.33.52", "Studio.local"])
        #expect(order(all, lastWorking: Self.tailscale) == ["100.69.33.52", "Studio.local"],
                "at home too, until Bonjour sees it: the saved IP literal is what proves the link")
        #expect(order(all, lastWorking: Self.tailscale, fresh: [HostAddress(kind: .lan, host: "STUDIO.local")])
                    == ["Studio.local", "100.69.33.52"], "a fresh sighting of it leads (one entry: the same pin key)")
        #expect(order(all, lastWorking: Self.tailscale, fresh: [HostAddress(kind: .lan, host: "Other.local")])
                    == ["Other.local", "100.69.33.52", "Studio.local"], "another name's sighting proves nothing for it")
    }

    @Test func everyAddressIsKeptOnceInTheRecordsOrder() {
        let dup = HostAddress(kind: .lan, host: "192.168.50.89 ") // the same pin key
        let other = HostAddress(kind: HostAddress.Kind(rawValue: "future"), host: "host.example")
        let all = [Self.magic, other, Self.tailscale, Self.lan, dup, Self.offLinkLAN]
        let ordered = order(all, lastWorking: nil)
        #expect(ordered == ["192.168.50.89", "203.0.113.9", "100.69.33.52", "studio.tail1234.ts.net", "host.example"])
        #expect(Set(ordered).count == ordered.count)
    }

    @Test func aFreshLANSightingJoinsAHostSavedWithOnlyTailscale() {
        let seen = HostAddress(kind: .lan, host: "Studio.local")
        #expect(order([Self.tailscale], lastWorking: Self.tailscale, fresh: [seen]) == ["Studio.local", "100.69.33.52"])
        #expect(order([Self.tailscale, Self.lan], lastWorking: nil, fresh: [seen, Self.lan])
                    == ["192.168.50.89", "Studio.local", "100.69.33.52"], "a sighting of a saved address isn't repeated")
    }

    private func record(name: String, _ addrs: [HostAddress]) -> HostRecordV1 {
        HostRecordV1(fp: String(repeating: "ab", count: 32), name: name, addrs: addrs,
                     editedAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    /// A Mac saved with only Tailscale: back home, its Bonjour listing (by name) joins the dial ahead of the
    /// remembered Tailscale address; another Mac's listing joins nothing.
    @Test func aTailscaleOnlyMacJoinsItsOwnSightingOnly() {
        let saved = record(name: "Mac Studio", [Self.tailscale])
        let mine = LANSighting(name: "Mac Studio", host: "Mac-Studio.local", port: 4433)
        let other = LANSighting(name: "Alex’s MacBook Air", host: "Alexs-MacBook-Air.local", port: 4433)
        let fresh = HostDialOrder.lanSightings(for: saved, among: [other, mine])
        #expect(fresh == [HostAddress(kind: .lan, host: "Mac-Studio.local", port: 4433)])
        #expect(order(saved.addrs, lastWorking: Self.tailscale, fresh: fresh) == ["Mac-Studio.local", "100.69.33.52"])
        let none = HostDialOrder.lanSightings(for: saved, among: [other])
        #expect(none.isEmpty, "another Mac's listing joins nothing")
        #expect(order(saved.addrs, lastWorking: Self.tailscale, fresh: none) == ["100.69.33.52"], "as before")
        #expect(HostDialOrder.lanSightings(for: saved, among: []).isEmpty, "nothing listed (away from home)")
    }

    /// A listing whose TXT host is one of the record's own host names decides before a name match (a renamed Mac,
    /// or two Macs that share a name), and makes a saved `.local` name on-link.
    @Test func aSavedHostNameMatchesBeforeTheName() {
        let saved = record(name: "Studio", [Self.lan2, Self.tailscale])
        let byHost = LANSighting(name: "Renamed", host: "studio.local.", port: 4433)
        let byName = LANSighting(name: "Studio", host: "Another-Mac.local", port: 4433)
        let fresh = HostDialOrder.lanSightings(for: saved, among: [byName, byHost])
        #expect(fresh.map(\.host) == ["studio.local."])
        #expect(order(saved.addrs, lastWorking: Self.tailscale, fresh: fresh) == ["Studio.local", "100.69.33.52"])
    }

    @Test func whatCountsAsOnLink() {
        let n = Self.home
        #expect(n.interface(for: "192.168.50.89") == "en0")
        #expect(!n.contains(host: "192.168.51.89"))
        #expect(!n.contains(host: "100.69.33.52"), "a tunnel's address isn't on the link")
        #expect(!n.contains(host: "Studio.local") && !n.contains(host: "studio.local."),
                "an mDNS name proves nothing by itself (it's asked on whatever link this device is on)")
        #expect(OnLinkNetworks.mDNSName(" Studio.LOCAL. ") == "studio.local")
        #expect(OnLinkNetworks.mDNSName("studio.tail1234.ts.net") == nil && OnLinkNetworks.mDNSName("local") == nil)
        #expect(n.contains(host: "fe80::1%en0") && n.contains(host: "[fe80::1c:2]"), "IPv6 link-local")
        #expect(n.interface(for: "2001:db8:50::89") == "en0")
        #expect(!n.contains(host: "2001:db8:51::89"))
        #expect(!n.contains(host: "studio.tail1234.ts.net"), "a DNS name proves nothing")
        let defaultRoute = OnLinkNetworks(networks: [.init(address: [0, 0, 0, 0], mask: [0, 0, 0, 0], interface: "en0")])
        #expect(!defaultRoute.contains(host: "8.8.8.8"), "a zero mask proves nothing")
        #expect(!OnLinkNetworks(networks: []).contains(host: "192.168.50.89"))
    }
}
