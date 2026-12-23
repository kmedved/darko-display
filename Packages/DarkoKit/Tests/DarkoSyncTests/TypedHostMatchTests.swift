@testable import DarkoSync
import Foundation
import Testing

/// A typed Connect that is plainly one saved Mac runs that Mac's LAN-first race pinned to its key, the
/// typed address kept as the fallback; anything less plain is dialed as typed.
@Suite struct TypedHostMatchTests {
    static let home = HostDialOrderTests.home
    static let studioFP = String(repeating: "ab", count: 32)
    static let airFP = String(repeating: "cd", count: 32)
    static let lan = HostAddress(kind: .lan, host: "192.168.50.89")
    static let tailscale = HostAddress(kind: .tailscale, host: "100.69.33.52")
    static let mdns = HostAddress(kind: .lan, host: "Studio.local")
    static let studio = HostRecordV1(fp: studioFP, name: "Studio", addrs: [tailscale, lan],
                                     editedAt: Date(timeIntervalSince1970: 1_800_000_000))
    static let air = HostRecordV1(fp: airFP, name: "Air", addrs: [HostAddress(kind: .lan, host: "192.168.50.140")],
                                  editedAt: Date(timeIntervalSince1970: 1_800_000_000))

    private func find(_ host: String, port: UInt16 = 4433, key: String = "", pin: String? = nil,
                      among records: [HostRecordV1] = [studio, air]) -> TypedHostMatch? {
        if case .match(let match) = resolve(host, port: port, key: key, pin: pin, among: records) { return match }
        return nil
    }

    private func resolve(_ host: String, port: UInt16 = 4433, key: String = "", pin: String? = nil,
                         among records: [HostRecordV1] = [studio, air]) -> TypedHostResolution {
        TypedHostMatch.resolve(host: host, port: port, typedKey: key, localPin: pin, among: records)
    }

    // MARK: - Matching

    @Test func aSavedAddressMatchesItsMac() throws {
        let match = try #require(find("100.69.33.52"))
        #expect(match.record == Self.studio && match.basis == .address)
        #expect(match.typed == HostAddress(kind: .tailscale, host: "100.69.33.52", port: 4433))
        #expect(match.pin == Self.studioFP, "every address is asked and dialed pinned to the saved Mac's key")
        #expect(find(" 192.168.50.89 ")?.record == Self.studio, "typed with spaces")
        #expect(find("192.168.50.140")?.record == Self.air)
        let v6 = HostRecordV1(fp: Self.studioFP, name: "Studio", addrs: [HostAddress(kind: .lan, host: "2001:db8:50::89")],
                              editedAt: Self.studio.editedAt)
        #expect(find("[2001:DB8:50::89]", among: [v6])?.basis == .address, "brackets and case aside")
        let savedName = try #require(find("studio.local.", among: [
            HostRecordV1(fp: Self.studioFP, name: "Work", addrs: [Self.mdns], editedAt: Self.studio.editedAt),
        ]), "a saved host name, its trailing dot and case aside")
        #expect(savedName.basis == .address && savedName.typed == Self.mdns, "the saved address itself")
        // A saved endpoint on a custom port is matched on that port.
        let custom = HostAddress(kind: .lan, host: "10.0.0.5", port: 5000)
        let onItsPort = HostRecordV1(fp: Self.studioFP, name: "Lab", addrs: [custom], editedAt: Self.studio.editedAt)
        #expect(find("10.0.0.5", port: 5000, among: [onItsPort])?.typed == custom)
    }

    @Test func theMacsNameMatchesIt() throws {
        let local = try #require(find("studio.local"), "the record's name as an mDNS name")
        #expect(local.record == Self.studio && local.basis == .name)
        #expect(local.typed == HostAddress(kind: .lan, host: "studio.local"))
        let magic = try #require(find("Studio.tail1234.ts.net."), "as a MagicDNS name")
        #expect(magic.basis == .name && magic.typed.kind == .magicDNS)
        #expect(find("STUDIO")?.basis == .name, "a bare name")
        // Saved under another name, but with a host name that carries the Mac's own.
        let renamed = HostRecordV1(fp: Self.studioFP, name: "Office", addrs: [Self.mdns, Self.lan],
                                   editedAt: Self.studio.editedAt)
        #expect(find("studio.tail1234.ts.net", among: [renamed, Self.air])?.record == renamed)
        #expect(find("office.local", among: [renamed, Self.air])?.record == renamed)
    }

    @Test func aHostThatFitsTwoMacsIsAmbiguous() {
        let otherStudio = HostRecordV1(fp: String(repeating: "ef", count: 32), name: "studio",
                                       addrs: [HostAddress(kind: .lan, host: "10.0.0.7")], editedAt: Self.studio.editedAt)
        #expect(find("studio.local", among: [Self.studio, otherStudio]) == nil, "two Macs by that name")
        let sharedAddress = HostRecordV1(fp: Self.airFP, name: "Air", addrs: [Self.lan], editedAt: Self.studio.editedAt)
        #expect(find("192.168.50.89", among: [Self.studio, sharedAddress]) == nil, "two Macs at that address")
    }

    // MARK: - A saved endpoint is never dialed on trust on first use

    /// A saved endpoint of two Macs, with no key typed or pinned here to tell which, isn't left to the Viewer (which
    /// would trust whatever answers there on first use): it isn't dialed. A key typed or pinned here picks the Mac.
    @Test func aSavedEndpointOfTwoMacsIsntDialedOnTrust() {
        let sharedAddress = HostRecordV1(fp: Self.airFP, name: "Air", addrs: [Self.lan], editedAt: Self.studio.editedAt)
        let both = [Self.studio, sharedAddress]
        #expect(resolve("192.168.50.89", among: both) == .ambiguousSavedEndpoint(both))
        #expect(resolve("192.168.50.89", key: Self.airFP, among: both) == .match(
            TypedHostMatch(record: sharedAddress, basis: .address, typed: Self.lan)), "the key typed picks the Mac")
        #expect(find("192.168.50.89", pin: Self.studioFP, among: both)?.record == Self.studio, "so does the pin here")
        #expect(resolve("192.168.50.89", key: String(repeating: "ef", count: 32), among: both) == .asTyped,
                "a third key, typed: dialed as typed, pinned to it")
    }

    /// An exact saved endpoint of one Mac and only a name of another's: the endpoint's Mac, not ambiguous (left to
    /// the Viewer, a saved endpoint could have been dialed on trust on first use).
    @Test func aSavedEndpointOutranksAnotherMacsName() throws {
        let airByAddress = HostRecordV1(fp: Self.airFP, name: "air", addrs: [HostAddress(kind: .lan, host: "air.local")],
                                         editedAt: Self.studio.editedAt)
        let atAirsName = HostRecordV1(fp: Self.studioFP, name: "Studio",
                                      addrs: [HostAddress(kind: .lan, host: "air.tail1234.ts.net")],
                                      editedAt: Self.studio.editedAt)
        let match = try #require(find("air.local", among: [airByAddress, atAirsName]))
        #expect(match.record == airByAddress && match.basis == .address)
    }

    /// The Mac's only saved address, nothing sighted: nothing to race, and it is still dialed pinned to the Mac's key
    /// at once, not left to the Viewer (which had no pin here for it: trust on first use). A name alone is left as
    /// typed.
    @Test func aSavedEndpointAloneIsDialedPinned() throws {
        let only = HostRecordV1(fp: Self.studioFP, name: "Studio", addrs: [Self.tailscale], editedAt: Self.studio.editedAt)
        let match = try #require(find("100.69.33.52", among: [only]))
        let plan = ConnectPlan(typed: match, lastWorking: nil, networks: Self.home, sightings: [])
        #expect(!plan.needsRace(relay: false, link: false), "nothing to race")
        #expect(match.target(.unanswered, typedPresentedAnotherKey: false) == .pinned(Self.tailscale),
                "dialed pinned to the Mac's key at once")
        let byName = TypedHostMatch(record: only, basis: .name, typed: HostAddress(kind: .lan, host: "studio.local"))
        #expect(byName.target(.unanswered, typedPresentedAnotherKey: false) == .asTyped)
    }

    /// The typed saved endpoint presents another key: still dialed pinned to the Mac's key (the Viewer stops at the
    /// mismatch and says so), never as typed, whatever else answered and whether or not it was the fallback.
    @Test func aSavedEndpointPresentingAnotherKeyIsDialedPinned() throws {
        let match = try #require(find("100.69.33.52"))
        #expect(match.target(.answered(Self.lan), typedPresentedAnotherKey: true) == .pinned(match.typed))
        #expect(match.target(.unanswered, typedPresentedAnotherKey: true) == .pinned(match.typed))
        #expect(match.target(.unanswered, typedPresentedAnotherKey: false) == .pinned(match.typed))
        for outcome in [ConnectPlan.Outcome.answered(Self.lan), .unanswered] {
            for vetoed in [false, true] {
                #expect(match.target(outcome, typedPresentedAnotherKey: vetoed) != .asTyped,
                        "a saved endpoint is never dialed as typed")
            }
        }
    }

    // MARK: - Host and port

    /// A saved host on another port is another endpoint, chosen explicitly: no match, by address or by name.
    @Test func theSameHostOnAnotherPortIsntAMatch() {
        #expect(resolve("100.69.33.52", port: 4434) == .asTyped)
        #expect(resolve("192.168.50.89", port: 5900) == .asTyped)
        #expect(find("studio.local", port: 5900) == nil, "a name on a port the Mac doesn't listen on")
        #expect(find("100.69.33.52", port: 4433) != nil)
        // The Mac listens on 4434 too, but the saved `studio.local` is at 4433: typed at 4434 it isn't the Mac's.
        let twoPorts = HostRecordV1(fp: Self.studioFP, name: "Studio",
                                    addrs: [Self.mdns, HostAddress(kind: .lan, host: "192.168.50.89", port: 4434)],
                                    editedAt: Self.studio.editedAt)
        #expect(find("studio.local", port: 4434, among: [twoPorts]) == nil)
        #expect(find("192.168.50.89", port: 4434, among: [twoPorts])?.basis == .address)
        #expect(find("studio", port: 4434, among: [twoPorts])?.basis == .name, "a bare name on one of its ports")
    }

    /// A MagicDNS name in another tailnet carries the Mac's short name but isn't its saved name: only a name match
    /// (not collapsed into the saved `studio.home.ts.net`), so it must prove the Mac's key before the race redirects.
    @Test func aNameInAnotherDomainIsOnlyAName() throws {
        let saved = HostAddress(kind: .magicDNS, host: "studio.home.ts.net")
        let record = HostRecordV1(fp: Self.studioFP, name: "Studio", addrs: [saved, Self.lan],
                                  editedAt: Self.studio.editedAt)
        let exact = try #require(find("Studio.Home.ts.net.", among: [record]))
        #expect(exact.basis == .address && exact.typed == saved, "the saved name itself: the Mac's endpoint")
        let other = try #require(find("studio.other.ts.net", among: [record]))
        #expect(other.basis == .name, "another tailnet's name: only a name")
        #expect(other.typed == HostAddress(kind: .magicDNS, host: "studio.other.ts.net"))
        #expect(other.awaited(at: 2) == .proof(2), "raced for proof")
        #expect(exact.awaited(at: 0) == .withinGrace(0), "a saved endpoint: the fast race")
    }

    // MARK: - IPv6 spellings, an explicit custom port

    /// Every spelling of a saved IPv6 endpoint is that endpoint (`2001:db8:0:0:0:0:0:89` typed for a saved
    /// `2001:db8::89`). Its `%scope` and port still count.
    @Test func everySpellingOfASavedIPv6EndpointIsIt() throws {
        let saved = HostAddress(kind: .lan, host: "2001:db8::89")
        let linkLocal = HostAddress(kind: .lan, host: "fe80::1%en0")
        let v6 = HostRecordV1(fp: Self.studioFP, name: "Studio", addrs: [saved, linkLocal],
                              editedAt: Self.studio.editedAt)
        for spelling in ["2001:db8:0:0:0:0:0:89", "2001:DB8::0:89", "[2001:0db8:0000::0089]", " 2001:db8::89 "] {
            let match = try #require(find(spelling, among: [v6]), "\(spelling)")
            #expect(match.basis == .address && match.typed == saved, "\(spelling): the saved endpoint itself")
            #expect(match.pin == Self.studioFP)
        }
        #expect(find("FE80:0:0:0:0:0:0:1%en0", among: [v6])?.typed == linkLocal, "its scope kept")
        #expect(find("fe80::1%en1", among: [v6]) == nil, "another interface's fe80::1 isn't it")
        #expect(find("fe80::1", among: [v6]) == nil, "nor one with no scope")
        #expect(find("2001:db8:0:0:0:0:0:89", port: 4434, among: [v6]) == nil, "nor another port")
        let one = HostRecordV1(fp: Self.studioFP, name: "Studio", addrs: [saved], editedAt: Self.studio.editedAt)
        let alone = try #require(find("2001:db8:0::89", among: [one]))
        #expect(alone.target(.unanswered, typedPresentedAnotherKey: false) == .pinned(saved),
                "alone, dialed at once pinned to the Mac's key")
    }

    /// A custom port is the user's explicit choice of endpoint: a Mac's saved Tailscale endpoint on 5000, typed, races
    /// only the Mac's addresses on 5000. Alone on its
    /// port it is dialed at once, pinned to the Mac's key.
    @Test func anExplicitCustomPortIsntRacedAway() throws {
        let tailnet5000 = HostAddress(kind: .tailscale, host: "100.69.33.52", port: 5000)
        let record = HostRecordV1(fp: Self.studioFP, name: "Studio", addrs: [tailnet5000, Self.lan],
                                  editedAt: Self.studio.editedAt)
        let match = try #require(find("100.69.33.52", port: 5000, among: [record]))
        let sighting = HostAddress(kind: .lan, host: "Studio.local") // Bonjour lists it on 4433
        let plan = ConnectPlan(typed: match, lastWorking: Self.lan.pinKey, networks: Self.home, sightings: [sighting])
        #expect(plan.race == [tailnet5000], "only the typed endpoint's port")
        #expect(!plan.needsRace(relay: false, link: false))
        #expect(match.target(.unanswered, typedPresentedAnotherKey: false) == .pinned(tailnet5000),
                "dialed at once, pinned to the Mac's key")
        // The Mac's other addresses on 5000 still race, LAN first.
        let lan5000 = HostAddress(kind: .lan, host: "192.168.50.89", port: 5000)
        let both = HostRecordV1(fp: Self.studioFP, name: "Studio", addrs: [tailnet5000, lan5000, Self.lan],
                                editedAt: Self.studio.editedAt)
        let raced = try #require(find("100.69.33.52", port: 5000, among: [both]))
        #expect(ConnectPlan(typed: raced, lastWorking: nil, networks: Self.home, sightings: [sighting]).race
                    == [lan5000, tailnet5000])
        // The default port races the Mac's addresses on every port, as before.
        let byDefault = try #require(find("192.168.50.89", among: [both]))
        let defaultPlan = ConnectPlan(typed: byDefault, lastWorking: nil, networks: Self.home, sightings: [])
        #expect(Set(defaultPlan.race.map(\.port)) == [4433, 5000])
    }

    @Test func anUnknownHostIsLeftAlone() {
        #expect(find("192.168.50.77") == nil, "not a saved address")
        #expect(find("printer.local") == nil, "not a saved name")
        #expect(find("studio.example.com") == nil, "another zone's name says nothing about the Mac's")
        #expect(find("") == nil && find("   ") == nil)
        #expect(find("100.69.33.52", among: []) == nil, "nothing saved")
        var removed = Self.studio
        removed.removed = true
        #expect(find("100.69.33.52", among: [removed, Self.air]) == nil, "a removed Mac isn't trusted")
    }

    @Test func anotherKeyIsLeftAlone() {
        #expect(find("100.69.33.52", key: Self.airFP) == nil, "a key typed under Advanced that isn't the Mac's")
        #expect(find("100.69.33.52", key: Self.studioFP.uppercased()) != nil, "the Mac's own key, typed")
        #expect(find("100.69.33.52", pin: Self.airFP) == nil, "this device pins the address to another key")
        #expect(find("100.69.33.52", pin: Self.studioFP) != nil)
    }

    // MARK: - The plan

    /// The live case: the Tailscale address typed while the Mac sits on this LAN. Its LAN address goes first, the
    /// typed one right behind as the fallback; every address the Mac's.
    @Test func aTypedTailscaleAddressRacesBehindTheMacsLANAddress() throws {
        let match = try #require(find("100.69.33.52"))
        let plan = ConnectPlan(typed: match, lastWorking: Self.tailscale.pinKey, networks: Self.home, sightings: [])
        #expect(plan.race.map(\.host) == ["192.168.50.89", "100.69.33.52"])
        #expect(plan.fallback == match.typed, "the typed address is the fallback")
        #expect(plan.needsRace(relay: false, link: false))
        #expect(plan.target(.unanswered) == match.typed)
        #expect(Set(plan.race.map(\.pinKey)).isSubset(of: Set((Self.studio.addrs + [match.typed]).map(\.pinKey))),
                "only the Mac's own addresses and what was typed")
    }

    @Test func aTypedNameJoinsTheMacsRace() throws {
        let match = try #require(find("studio.tail1234.ts.net"))
        let sighting = HostAddress(kind: .lan, host: "Studio.local") // Bonjour lists it here now
        let plan = ConnectPlan(typed: match, lastWorking: nil, networks: Self.home, sightings: [sighting])
        #expect(plan.race.map(\.host) == ["192.168.50.89", "Studio.local", "100.69.33.52", "studio.tail1234.ts.net"])
        #expect(plan.fallback == match.typed)
    }

    @Test func aTypedSavedAddressIsAskedOnce() throws {
        let match = try #require(find("192.168.50.89"))
        let plan = ConnectPlan(typed: match, lastWorking: nil, networks: Self.home, sightings: [])
        #expect(plan.race.map(\.host) == ["192.168.50.89", "100.69.33.52"])
        #expect(plan.fallback.pinKey == Self.lan.pinKey)
    }

    /// The Mac's saved addresses keep their places; a typed one joins behind those of its kind and locality.
    @Test func theSavedAddressesLeadTheTypedOneOfTheSameKind() throws {
        let away = OnLinkNetworks(networks: [.init(address: [10, 0, 0, 5], mask: [255, 255, 255, 0], interface: "en0")])
        let match = try #require(find("studio.local"))
        let plan = ConnectPlan(typed: match, lastWorking: nil, networks: away, sightings: [])
        #expect(plan.race.map(\.host) == ["192.168.50.89", "studio.local", "100.69.33.52"],
                "away: the saved LAN address, then the typed mDNS name (unsighted), then Tailscale")
    }

    @Test func whereTheConnectGoes() throws {
        let byAddress = try #require(find("100.69.33.52"))
        let byName = try #require(find("studio.local"))
        for match in [byAddress, byName] {
            #expect(match.target(.answered(Self.lan), typedPresentedAnotherKey: false) == .pinned(Self.lan),
                    "the address that answered with the Mac's key, pinned")
        }
        #expect(byAddress.target(.unanswered, typedPresentedAnotherKey: false) == .pinned(byAddress.typed),
                "a saved address of the Mac's: its fallback, pinned, as the Mac's own Connect")
        #expect(byAddress.target(.answered(Self.lan), typedPresentedAnotherKey: true) == .pinned(byAddress.typed),
                "a saved address with another key: dialed pinned, so the mismatch is shown, never trusted")
        #expect(byName.target(.answered(Self.lan), typedPresentedAnotherKey: true) == .asTyped,
                "a name that presented another key is another Mac: what was typed, as before")
        #expect(byName.target(.unanswered, typedPresentedAnotherKey: true) == .asTyped)
        #expect(byName.target(.unanswered, typedPresentedAnotherKey: false) == .asTyped,
                "a name never proved the Mac: the fallback keeps this device's own pin rules")
    }

    /// `studio.other.ts.net` typed for a Mac saved as `studio.home.ts.net`. The Mac's LAN
    /// address answers with its key at once; the typed name doesn't prove it (it fails, or the deadline comes): no
    /// silent redirect to the LAN address, what was typed is dialed as typed. Once it proves the key, the LAN-first
    /// race stands.
    @Test func aNameIsntRedirectedWithoutProof() throws {
        let saved = HostAddress(kind: .magicDNS, host: "studio.home.ts.net")
        let record = HostRecordV1(fp: Self.studioFP, name: "Studio", addrs: [saved, Self.lan],
                                  editedAt: Self.studio.editedAt)
        let match = try #require(find("studio.other.ts.net", among: [record]))
        let plan = ConnectPlan(typed: match, lastWorking: nil, networks: Self.home, sightings: [])
        #expect(plan.race.map(\.host) == ["192.168.50.89", "studio.home.ts.net", "studio.other.ts.net"])
        let typedIndex = try #require(plan.race.firstIndex { $0.pinKey == match.typed.pinKey })
        let awaited = match.awaited(at: typedIndex)
        func outcome(_ verdict: AddressProbeRule.Verdict) -> ConnectPlan.Outcome {
            if case .dial(let index) = verdict { return .answered(plan.race[index]) }
            return .unanswered
        }
        // The LAN address answered with the key; the typed name hasn't answered: wait, however long the grace.
        #expect(AddressProbeRule.verdict([true, nil, nil], graceOver: true, awaiting: awaited) == .wait)
        // It failed: nothing proven, dialed as typed.
        let failed = AddressProbeRule.verdict([true, nil, false], graceOver: true, awaiting: awaited)
        #expect(failed == .noneAnswered)
        #expect(match.target(outcome(failed), typedPresentedAnotherKey: false) == .asTyped, "no silent redirect")
        let deadline = AddressProbeRule.verdictAtDeadline([true, true, nil], awaiting: awaited)
        #expect(match.target(outcome(deadline), typedPresentedAnotherKey: false) == .asTyped, "nor at the deadline")
        // It proved the key: the Mac's LAN address, first in dial order, pinned.
        let proved = AddressProbeRule.verdict([true, nil, true], graceOver: true, awaiting: awaited)
        #expect(match.target(outcome(proved), typedPresentedAnotherKey: false) == .pinned(Self.lan))
    }

    /// A saved endpoint keeps the fast race: the Mac's LAN address answering is dialed once the typed address's grace
    /// ran out, without its answer.
    @Test func aSavedEndpointKeepsTheFastRace() throws {
        let match = try #require(find("100.69.33.52"))
        let plan = ConnectPlan(typed: match, lastWorking: nil, networks: Self.home, sightings: [])
        let typedIndex = try #require(plan.race.firstIndex { $0.pinKey == match.typed.pinKey })
        let awaited = match.awaited(at: typedIndex)
        #expect(awaited == .withinGrace(1))
        #expect(AddressProbeRule.verdict([true, nil], graceOver: false, awaiting: awaited) == .wait)
        let raced = AddressProbeRule.verdict([true, nil], graceOver: true, awaiting: awaited)
        #expect(raced == .dial(0), "the LAN address, without the typed one's answer")
        #expect(AddressProbeRule.verdictAtDeadline([true, nil], awaiting: awaited) == .dial(0))
    }

    // MARK: - The probe's rule (which answer is dialed)

    @Test func theFirstInDialOrderIsDialedOnceTheOnesAheadFailedOrTheirGraceRanOut() {
        #expect(AddressProbeRule.verdict([nil, true], graceOver: false) == .wait, "the one ahead may still answer")
        #expect(AddressProbeRule.verdict([nil, true], graceOver: true) == .dial(1), "its grace ran out")
        #expect(AddressProbeRule.verdict([false, true], graceOver: false) == .dial(1))
        #expect(AddressProbeRule.verdict([true, nil], graceOver: false) == .dial(0), "nobody ahead of it")
        #expect(AddressProbeRule.verdict([false, nil], graceOver: false) == .wait)
        #expect(AddressProbeRule.verdict([false, false], graceOver: false) == .noneAnswered)
        #expect(AddressProbeRule.verdictAtDeadline([nil, nil]) == .noneAnswered)
        #expect(AddressProbeRule.verdictAtDeadline([nil, true]) == .dial(1))
    }

    /// A typed Connect waits for the typed address within the grace even behind the winner, so its answer with
    /// another key can still end the probe; it never changes which address is dialed.
    @Test func theAwaitedAddressIsWaitedForWithinTheGrace() {
        // The Mac's LAN address answered; the typed Tailscale one, behind it, hasn't yet.
        let typed = AddressProbeRule.Awaited.withinGrace(1)
        #expect(AddressProbeRule.verdict([true, nil], graceOver: false, awaiting: typed) == .wait)
        #expect(AddressProbeRule.verdict([true, nil], graceOver: true, awaiting: typed) == .dial(0), "not past its grace")
        #expect(AddressProbeRule.verdict([true, false], graceOver: false, awaiting: typed) == .dial(0), "it failed")
        #expect(AddressProbeRule.verdict([true, true], graceOver: false, awaiting: typed) == .dial(0),
                "both answered: dial order decides")
        #expect(AddressProbeRule.verdict([nil, true], graceOver: false, awaiting: typed) == .wait, "as before")
        #expect(AddressProbeRule.verdict([true, nil], graceOver: false, awaiting: .withinGrace(7)) == .dial(0),
                "out of range")
        #expect(AddressProbeRule.verdictAtDeadline([true, nil], awaiting: typed) == .dial(0))
    }

    /// A name's proof: nothing is dialed until the typed address answered with the key, however long
    /// the grace; its failure, or the deadline without it, is nothing answered. Once it did, dial order decides.
    @Test func aProofIsWaitedForBeforeAnythingIsDialed() {
        let typed = AddressProbeRule.Awaited.proof(1)
        #expect(typed.index == 1)
        #expect(AddressProbeRule.verdict([true, nil], graceOver: false, awaiting: typed) == .wait)
        #expect(AddressProbeRule.verdict([true, nil], graceOver: true, awaiting: typed) == .wait, "past the grace too")
        #expect(AddressProbeRule.verdict([true, false], graceOver: false, awaiting: typed) == .noneAnswered,
                "it failed: no proof")
        #expect(AddressProbeRule.verdictAtDeadline([true, nil], awaiting: typed) == .noneAnswered, "nor by the deadline")
        #expect(AddressProbeRule.verdict([true, true], graceOver: false, awaiting: typed) == .dial(0),
                "proved: the first in dial order")
        #expect(AddressProbeRule.verdict([nil, true], graceOver: false, awaiting: typed) == .wait,
                "proved, an address ahead still within its grace")
        #expect(AddressProbeRule.verdict([nil, true], graceOver: true, awaiting: typed) == .dial(1))
        #expect(AddressProbeRule.verdict([true], graceOver: true, awaiting: .proof(3)) == .noneAnswered,
                "no such address: never proved")
    }

    @Test func kindsFromTheHost() {
        #expect(HostAddress.Kind.inferred(forHost: "100.69.33.52") == .tailscale)
        #expect(HostAddress.Kind.inferred(forHost: "100.128.0.1") == .lan)
        #expect(HostAddress.Kind.inferred(forHost: "[fd7a:115c:a1e0::1]") == .tailscale)
        #expect(HostAddress.Kind.inferred(forHost: "Studio.tail1234.ts.net.") == .magicDNS)
        #expect(HostAddress.Kind.inferred(forHost: "studio.local") == .lan)
        #expect(HostAddress.Kind.inferred(forHost: "192.168.50.89") == .lan)
    }
}
