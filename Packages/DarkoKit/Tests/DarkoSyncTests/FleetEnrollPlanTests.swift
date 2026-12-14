import DarkoCore
import DarkoSync
import Foundation
import Testing

/// DEC-05 / DEC-06: `hosts enroll` never saves a key over another one unless `--expect-old-key` names it; the same
/// key enrolled again keeps its per-Mac settings; `hosts remove` acts only on one unambiguous match.
@Suite("Fleet enroll plan")
struct FleetEnrollPlanTests {
    static let fpC = "c0ffee00c0ffee00c0ffee00c0ffee00c0ffee00c0ffee00c0ffee00c0ffee00"
    static let lan = HostAddress(kind: .lan, host: "studio.local", port: 4433)
    static let later = t0.addingTimeInterval(60)

    static func plan(_ fp: String = fpC, name: String = "Mini", addresses: [HostAddress] = [lan],
                     expect: String? = nil, records: [HostRecordV1] = [studio()],
                     pins: [String: [String]] = [:]) -> FleetEnrollPlan {
        FleetEnrollPlan(fingerprint: fp, name: name, addresses: addresses, expectOldKey: expect, records: records,
                        pins: { pins[$0.pinKey] ?? [] }, now: later)
    }

    @Test func aNewMacAtNewAddressesIsSaved() {
        let mini = HostAddress(kind: .lan, host: "mini.local", port: 4433)
        let plan = Self.plan(addresses: [mini])
        #expect(!plan.refused && plan.isNew && plan.tombstones.isEmpty && plan.repins.isEmpty)
        #expect(plan.seeds == [mini])
        #expect(plan.record.fp == Self.fpC && plan.record.name == "Mini" && plan.record.addrs == [mini])
        #expect(plan.expectedOldKeyFound == nil)
    }

    @Test func anotherKeyAtAnAddressOrNameIsRefused() {
        let byAddress = Self.plan()
        #expect(byAddress.refused)
        #expect(byAddress.conflicts == [.init(basis: .directoryAddress, subject: "studio.local:4433", oldFingerprint: fpA)])

        let byPin = Self.plan(addresses: [HostAddress(kind: .lan, host: "10.0.0.9", port: 4433)], records: [],
                              pins: ["10.0.0.9:4433": [fpB]])
        #expect(byPin.conflicts == [.init(basis: .pinnedAddress, subject: "10.0.0.9:4433", oldFingerprint: fpB)])

        let byName = Self.plan(name: " studio ", addresses: [HostAddress(kind: .lan, host: "mini.local")])
        #expect(byName.conflicts.map(\.basis) == [.name])

        // The wrong old key resolves nothing; two different old keys can't be resolved by one.
        #expect(Self.plan(expect: fpB).refused)
        let two = Self.plan(records: [studio()], pins: ["studio.local:4433": [fpB]])
        #expect(Set(two.conflicts.map(\.oldFingerprint)) == [fpA, fpB])
        #expect(Self.plan(expect: fpA, records: [studio()], pins: ["studio.local:4433": [fpB]]).refused)
    }

    @Test func anotherSpellingOfASavedIPv6AddressIsTheSameAddress() {
        var saved = studio()
        saved.addrs = [HostAddress(kind: .lan, host: "2001:DB8:0:0:0:0:0:89", port: 4433)]
        let typed = HostAddress(kind: .lan, host: "2001:db8::89", port: 4433)
        let plan = Self.plan(addresses: [typed], records: [saved])
        #expect(plan.conflicts.map(\.basis) == [.directoryAddress] && plan.conflicts.map(\.oldFingerprint) == [fpA])
        #expect(typed.endpointKey == "2001:db8::89:4433" && saved.addrs[0].endpointKey == typed.endpointKey)
        #expect(HostAddress(kind: .lan, host: "[fe80::1%en0]", port: 1).endpointKey == "fe80::1%en0:1")
        #expect(HostAddress(kind: .lan, host: "Studio.local.", port: 4433).endpointKey == "studio.local:4433")
        // The same key at another spelling of an address it has: one address, the one given.
        var mine = saved
        mine.fp = Self.fpC
        #expect(Self.plan(addresses: [typed], records: [mine]).record.addrs == [typed])
    }

    @Test func theExpectedOldKeyRotatesTheMac() {
        let plan = Self.plan(name: "Studio", expect: fpA, pins: ["studio.local:4433": [fpA]])
        #expect(!plan.refused && plan.isNew)
        #expect(plan.tombstones == [fpA])
        #expect(plan.repins == [Self.lan] && plan.seeds.isEmpty)
        #expect(plan.expectedOldKeyFound == true)
        #expect(Self.plan(expect: fpB, records: []).expectedOldKeyFound == false)
    }

    @Test func theSameKeyKeepsItsSettings() {
        var saved = studio()
        saved.curtainOnConnect = true
        saved.relay = RelayConfig(enabled: false)
        let tailscale = HostAddress(kind: .tailscale, host: "100.64.1.2", port: 4433)
        let fresh = HostAddress(kind: .lan, host: "10.0.0.5", port: 4500)
        let plan = Self.plan(fpA, name: "Studio Pro", addresses: [fresh, tailscale], records: [saved],
                             pins: ["100.64.1.2:4433": [fpA]])
        #expect(!plan.refused && !plan.isNew)
        #expect(plan.record.name == "Studio Pro" && plan.record.curtainOnConnect == true)
        #expect(plan.record.relay == RelayConfig(enabled: false) && plan.record.prefs == saved.prefs)
        #expect(plan.record.addrs.map(\.pinKey) == ["10.0.0.5:4500", "100.64.1.2:4433", "studio.local:4433",
                                                    "studio.tailnet.ts.net:4433"])
        #expect(plan.seeds == [fresh] && plan.repins.isEmpty)
        // A removed Mac enrolled again comes back.
        #expect(Self.plan(fpA, name: "Studio", records: [studio(removed: true)]).isNew)
        #expect(Self.plan(fpA, name: "Studio", records: [studio(removed: true)]).record.removed == false)
    }

    @Test func removeActsOnOneUnambiguousMatch() {
        let other = HostRecordV1(fp: fpB, name: "STUDIO", editedAt: t0)
        #expect(FleetHostMatch.resolve("x", fingerprint: fpA, in: [studio()]) == .found(studio()))
        #expect(FleetHostMatch.resolve("x", fingerprint: fpA, in: [studio(removed: true)]) == FleetHostMatch.none)
        #expect(FleetHostMatch.resolve("studio", fingerprint: nil, in: [studio()]) == .found(studio()))
        #expect(FleetHostMatch.resolve("Studio", fingerprint: nil, in: [studio(), other]) == .ambiguous([studio(), other]))
        #expect(FleetHostMatch.resolve("Mini", fingerprint: nil, in: [studio()]) == FleetHostMatch.none)
    }

    @Test func addressesParseAsTyped() {
        #expect(HostAddress(fleetInput: "studio.local") == HostAddress(kind: .lan, host: "studio.local", port: 4433))
        #expect(HostAddress(fleetInput: "100.64.1.2:4500") == HostAddress(kind: .tailscale, host: "100.64.1.2", port: 4500))
        #expect(HostAddress(fleetInput: "studio.tailnet.ts.net")?.kind == .magicDNS)
        #expect(HostAddress(fleetInput: "[fd7a:115c:a1e0::1]:4433")
            == HostAddress(kind: .tailscale, host: "fd7a:115c:a1e0::1", port: 4433))
        #expect(HostAddress(fleetInput: "fe80::1")?.host == "fe80::1")
        for bad in ["", "https://studio.local", "studio local", "studio.local:0", "studio.local:http", "[fe80::1",
                    "[fe80::1]x"] {
            #expect(HostAddress(fleetInput: bad) == nil, "\(bad)")
        }
    }
}
