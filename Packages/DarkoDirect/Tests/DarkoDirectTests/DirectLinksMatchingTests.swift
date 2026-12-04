// darko-display (MIT). `DirectLinks`' matching rules over plain listings (M3 blueprint §2.4, §3.4), no live browse.
@testable import DarkoDirect
import DarkoSync
import Foundation
import GlassActTransport
import Network
import Testing

struct DirectLinksMatchingTests {
    static let fp = String(repeating: "ab", count: 32)
    static let otherFP = String(repeating: "cd", count: 32)
    static let record = HostRecordV1(fp: fp, name: "Studio Mac",
                                     addrs: [HostAddress(kind: .lan, host: "Studio-Mac.local"),
                                             HostAddress(kind: .tailscale, host: "100.64.0.7")],
                                     editedAt: Date(timeIntervalSince1970: 1_700_000_000))

    static let en2 = LinkInterface(name: "en2", type: .wiredEthernet)
    static let anpi0 = LinkInterface(name: "anpi0", type: .wiredEthernet)
    static let en0 = LinkInterface(name: "en0", type: .wifi)
    static let awdl0 = LinkInterface(name: "awdl0", type: .wifi)
    static let llw0 = LinkInterface(name: "llw0", type: .wifi)

    static func glassAct(_ service: String, host: String?, _ interfaces: [LinkInterface]) -> LinkListing {
        var txt = ["port": "4433"]
        if let host { txt["host"] = host }
        return LinkListing(service: service, txt: txt, interfaces: interfaces)
    }

    // MARK: USB

    @Test func usbMatchesTXTHostAgainstTheRecordsLANHost() throws {
        let listings = [
            Self.glassAct("Other Mac", host: "Other-Mac.local", [Self.en2]),
            Self.glassAct("Renamed Studio", host: "studio-mac.local.", [Self.en0, Self.anpi0, Self.en2]),
        ]
        let match = try #require(DirectLinkMatching.usbMatch(listings, lanHosts: ["Studio-Mac.local"], names: []))
        #expect(match.listing == 1, "TXT host compares without case or a trailing dot; the name doesn't matter")
        #expect(listings[1].interfaces[match.interface] == Self.en2, "en* before anpi*")
        // The Tailscale address is no LAN host.
        #expect(DirectLinkMatching.usbMatch([Self.glassAct("X", host: "100.64.0.7", [Self.en2])],
                                            lanHosts: Self.record.addrs.filter { $0.kind == .lan }.map(\.host),
                                            names: []) == nil)
    }

    @Test func usbFallsBackToTheServiceName() throws {
        let listings = [
            Self.glassAct("Studio Mac", host: "unrelated.local", [Self.anpi0]),
            Self.glassAct("Nearby Pick", host: nil, [Self.en2]),
        ]
        let byRecordName = try #require(DirectLinkMatching.usbMatch(listings, lanHosts: ["Studio-Mac.local"],
                                                                     names: ["Studio Mac"]))
        #expect(byRecordName.listing == 0 && listings[0].interfaces[byRecordName.interface] == Self.anpi0)
        let byNearbyName = try #require(DirectLinkMatching.usbMatch(listings, lanHosts: [], names: ["Nearby Pick"]))
        #expect(byNearbyName.listing == 1)
        #expect(DirectLinkMatching.usbMatch(listings, lanHosts: [], names: ["Somebody Else"]) == nil)
        #expect(DirectLinkMatching.usbMatch(listings, lanHosts: [], names: [""]) == nil, "an empty name matches nothing")
        // A TXT host match wins over an earlier name match.
        let both = [Self.glassAct("Studio Mac", host: nil, [Self.en2]),
                    Self.glassAct("Mac", host: "Studio-Mac.local", [Self.en2])]
        #expect(DirectLinkMatching.usbMatch(both, lanHosts: ["Studio-Mac.local"], names: ["Studio Mac"])?.listing == 1)
    }

    @Test func nonWiredInterfacesAreIgnored() {
        let wifiOnly = [Self.glassAct("Studio Mac", host: "Studio-Mac.local", [Self.en0, Self.awdl0])]
        #expect(DirectLinkMatching.usbMatch(wifiOnly, lanHosts: ["Studio-Mac.local"], names: ["Studio Mac"]) == nil)
        // Wired but neither en* nor anpi*: no USB dial.
        #expect(DirectLinkMatching.usbInterface(in: [LinkInterface(name: "bridge0", type: .wiredEthernet)]) == nil)
        // en* that isn't wired doesn't count.
        #expect(DirectLinkMatching.usbInterface(in: [Self.en0]) == nil)
    }

    @Test func enIsPreferredOverAnpi() {
        #expect(DirectLinkMatching.usbInterface(in: [Self.anpi0, Self.en2]) == 1)
        #expect(DirectLinkMatching.usbInterface(in: [Self.en0, Self.anpi0]) == 1)
        #expect(DirectLinkMatching.usbInterface(in: [Self.en2, Self.anpi0]) == 0)
        // A refused en2 falls to anpi0, then nothing.
        #expect(DirectLinkMatching.usbInterface(in: [Self.en2, Self.anpi0], skipping: { $0 == Self.en2 }) == 1)
        let listing = Self.glassAct("Studio Mac", host: "Studio-Mac.local", [Self.en2, Self.anpi0])
        #expect(DirectLinkMatching.usbMatch([listing], lanHosts: ["Studio-Mac.local"], names: [],
                                            refused: { _, _ in true }) == nil)
    }

    // MARK: Direct Wireless

    static func p2p(_ service: String, _ txt: [String: String], _ interfaces: [LinkInterface]) -> LinkListing {
        LinkListing(service: service, txt: txt, interfaces: interfaces)
    }

    @Test func peerToPeerRowNeedsAPeerToPeerInterfaceAndPinsToIt() {
        let tag = P2PTag.make(fingerprint: Self.fp)
        let txt = ["v": "1", "t": tag]
        #expect(DirectLinkMatching.directRow(for: Self.p2p("Darko a1b2c3", txt, [Self.awdl0]), saved: [Self.record])
                == DirectRow(service: "Darko a1b2c3", name: "Studio Mac", match: .saved(fingerprint: Self.fp)))
        #expect(DirectLinkMatching.directRow(for: Self.p2p("Darko a1b2c3", txt, [Self.awdl0, Self.llw0]),
                                             saved: [Self.record]) != nil)
        // Shared Wi-Fi / client-isolated Wi-Fi reports [en0, awdl0] in one NWBrowser.Result: still matched, and the
        // dial pins strictly to awdl0 (never en0).
        #expect(DirectLinkMatching.directRow(for: Self.p2p("Darko a1b2c3", txt, [Self.en0, Self.awdl0]),
                                             saved: [Self.record])
                == DirectRow(service: "Darko a1b2c3", name: "Studio Mac", match: .saved(fingerprint: Self.fp)))
        // Pure Wi-Fi without any peer-to-peer interface (or empty) never matches.
        #expect(DirectLinkMatching.directRow(for: Self.p2p("Darko a1b2c3", txt, [Self.en0]),
                                             saved: [Self.record]) == nil)
        #expect(DirectLinkMatching.directRow(for: Self.p2p("Darko a1b2c3", txt, []), saved: [Self.record]) == nil)
        // The dial pins the peer-to-peer interface (never en0).
        #expect(DirectLinkMatching.peerToPeerInterface(in: [Self.en0, Self.awdl0]) == 1)
        #expect(DirectLinkMatching.peerToPeerInterface(in: [Self.llw0, Self.awdl0]) == 0)
        let mixedMatch = DirectLinkMatching.peerToPeerMatch(
            [Self.p2p("Darko a1b2c3", txt, [Self.en0, Self.awdl0])], fingerprint: Self.fp)
        #expect(mixedMatch?.listing == 0 && mixedMatch?.interface == 1)
        let pureWifiIgnored = DirectLinkMatching.peerToPeerMatch(
            [Self.p2p("Darko a1b2c3", txt, [Self.en0]), Self.p2p("Darko d4e5f6", txt, [Self.llw0])],
            fingerprint: Self.fp)
        #expect(pureWifiIgnored?.listing == 1 && pureWifiIgnored?.interface == 0)
    }

    @Test func tagMismatchIsHidden() {
        let strangers = P2PTag.make(fingerprint: Self.otherFP)
        let listing = Self.p2p("Darko zzzzzz", ["v": "1", "t": strangers], [Self.awdl0])
        #expect(DirectLinkMatching.directRow(for: listing, saved: [Self.record]) == nil)
        #expect(DirectLinkMatching.peerToPeerMatch([listing], fingerprint: Self.fp) == nil)
        // A removed record no longer matches; a wrong version never does.
        var removed = Self.record
        removed.removed = true
        let mine = Self.p2p("Darko a1b2c3", ["v": "1", "t": P2PTag.make(fingerprint: Self.fp)], [Self.awdl0])
        #expect(DirectLinkMatching.directRow(for: mine, saved: [removed]) == nil)
        #expect(DirectLinkMatching.directRow(for: Self.p2p("Darko a1b2c3", ["v": "2", "t": P2PTag.make(fingerprint: Self.fp)],
                                                           [Self.awdl0]), saved: [Self.record]) == nil)
    }

    @Test func pairingWindowRowShowsItsName() {
        let listing = Self.p2p("Darko q7w8e9", ["v": "1", "t": P2PTag.make(fingerprint: Self.otherFP), "p": "1",
                                                "n": "Kitchen iMac"], [Self.awdl0])
        #expect(DirectLinkMatching.directRow(for: listing, saved: [Self.record])
                == DirectRow(service: "Darko q7w8e9", name: "Kitchen iMac", match: .pairing))
        // A saved Host with its window open shows as saved.
        let saved = Self.p2p("Darko a1b2c3", ["v": "1", "t": P2PTag.make(fingerprint: Self.fp), "p": "1",
                                              "n": "Studio"], [Self.llw0])
        #expect(DirectLinkMatching.directRow(for: saved, saved: [Self.record])?.match == .saved(fingerprint: Self.fp))
        // Without `n`, the service name.
        let unnamed = Self.p2p("Darko r1t2y3", ["v": "1", "p": "1"], [Self.awdl0])
        #expect(DirectLinkMatching.directRow(for: unnamed, saved: [])?.name == "Darko r1t2y3")
        // Rows: saved first, then by name.
        let rows = DirectLinkMatching.directRows([listing, unnamed, saved], saved: [Self.record])
        #expect(rows.map(\.service) == ["Darko a1b2c3", "Darko r1t2y3", "Darko q7w8e9"])
    }

    // MARK: Memory and refusal

    @Test func rememberedHostsAreCappedNewestFirst() {
        var list: [String] = []
        for i in 0..<20 { list = DirectLinkMatching.remember(String(format: "%064x", i), in: list) }
        #expect(list.count == 16)
        #expect(list.first == String(format: "%064x", 19))
        list = DirectLinkMatching.remember(String(format: "%064X", 10), in: list)
        #expect(list.first == String(format: "%064x", 10) && list.count == 16, "canonical, no duplicates")
    }

    @Test @MainActor func liveRememberAndRefuse() async throws {
        let suite = "darko-direct-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let links = DirectLinks(defaults: defaults)
        #expect(!links.isRememberedP2P(fp: Self.fp))
        links.rememberP2P(fp: Self.fp.uppercased())
        #expect(links.isRememberedP2P(fp: Self.fp))
        #expect(DirectLinks(defaults: defaults).rememberedP2P == [Self.fp], "persisted")

        let candidate = LinkCandidate(kind: .usb, endpoint: .service(name: "Studio Mac", type: "_glassact._udp",
                                                                     domain: "local.", interface: nil),
                                      interface: try #require(await loopbackInterface()), name: "Studio Mac",
                                      listedSince: .now)
        #expect(!links.isRefused(candidate))
        links.refuse(candidate)
        #expect(links.isRefused(candidate))
        links.refuse(candidate, for: .zero)
        #expect(!links.isRefused(candidate), "a refusal expires")
    }
}

