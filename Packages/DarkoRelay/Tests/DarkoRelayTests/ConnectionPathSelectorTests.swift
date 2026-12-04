// darko-display (MIT). The Viewer's path race: USB, LAN, Direct Wireless and Tailscale steps in order with budgets,
// ICE pre-warmed in parallel, one winner, losers cancelled, unused ICE sessions ended with `bye`.
import DarkoDirect
@testable import DarkoRelay
import DarkoSync
import Foundation
import GlassActTransport
import Network
import Testing

@Suite struct ConnectionPathSelectorTests {
    static let lan = HostAddress(kind: .lan, host: "192.168.1.20")
    static let tailscale = HostAddress(kind: .tailscale, host: "100.101.1.2")
    static let magic = HostAddress(kind: .magicDNS, host: "mac.tail0.ts.net")

    /// Fast budgets so the race runs in milliseconds.
    static func plan(_ addresses: [HostAddress], budget: Duration = .milliseconds(300)) -> [ConnectionPathSelector.DirectStep] {
        addresses.map { .init(address: $0, budget: budget) }
    }

    /// Fast link steps (`.usb`, `.peerToPeer`).
    static func link(_ kind: PacketPathInfo.Kind, budget: Duration = .milliseconds(300)) -> ConnectionPathSelector.Step {
        .link(.init(kind: kind, budget: budget))
    }

    static func address(_ address: HostAddress, budget: Duration = .milliseconds(300)) -> ConnectionPathSelector.Step {
        .address(.init(address: address, budget: budget))
    }

    /// What the mock racers saw.
    final class Log: @unchecked Sendable {
        let dialed = Locked<[String]>([])
        let cancelledDials = Locked<[String]>([])
        let discardedRelays = Locked<[String]>([])
        let discardedDirect = Locked<[String]>([])
        let linkSearches = Locked<[PacketPathInfo.Kind]>([])
        let cancelledLinks = Locked<[PacketPathInfo.Kind]>([])
    }

    /// Mocks: each address answers (or not) after a delay; each link kind is found (or not) after a delay, as a
    /// candidate on `interface`; the relay connects (or not) after a delay.
    static func racers(_ log: Log, direct: [String: (ok: Bool, after: Duration)],
                       links: [PacketPathInfo.Kind: (found: Bool, after: Duration)] = [:], interface: NWInterface? = nil,
                       relay: (ok: Bool, after: Duration)?) -> ConnectionPathSelector.Racers<String, String> {
        var prewarm: (@Sendable () async -> String?)?
        if let relay {
            prewarm = {
                try? await Task.sleep(for: relay.after)
                return relay.ok ? "ice" : nil // a real pre-warm returns its session even when cancelled late
            }
        }
        return .init(
            dialDirect: { address, _ in
                log.dialed.mutate { $0.append(address.host) }
                guard let plan = direct[address.host] else { return nil }
                do {
                    try await Task.sleep(for: plan.after)
                } catch {
                    log.cancelledDials.mutate { $0.append(address.host) }
                    return nil
                }
                return plan.ok ? address.host : nil
            },
            discardDirect: { value in log.discardedDirect.mutate { $0.append(value) } },
            findLink: { step in
                log.linkSearches.mutate { $0.append(step.kind) }
                guard let plan = links[step.kind] else { return nil }
                do {
                    try await Task.sleep(for: plan.after)
                } catch {
                    log.cancelledLinks.mutate { $0.append(step.kind) }
                    return nil
                }
                guard plan.found, let interface else { return nil }
                return candidate(step.kind, on: interface)
            },
            prewarmRelay: prewarm,
            discardRelay: { value in log.discardedRelays.mutate { $0.append(value) } })
    }

    static func candidate(_ kind: PacketPathInfo.Kind, on interface: NWInterface) -> LinkCandidate {
        LinkCandidate(kind: kind, endpoint: .service(name: "Studio Mac", type: "_glassact._udp", domain: "local.",
                                                     interface: interface),
                      interface: interface, name: "Studio Mac", listedSince: .now)
    }

    @Test func planOrdersLANFirstAndSkipsItWithoutWiFiOrEthernet() {
        let addresses = [Self.tailscale, Self.lan, Self.magic, Self.lan]
        let wifi = NetworkSnapshot(status: .satisfied, interfaces: [.wifi, .other])
        #expect(ConnectionPathSelector.directPlan(addresses: addresses, network: wifi) == [
            .init(address: Self.lan, budget: .milliseconds(1500)),
            .init(address: Self.tailscale, budget: .seconds(3)),
            .init(address: Self.magic, budget: .seconds(3)),
        ])
        let cellular = NetworkSnapshot(status: .satisfied, interfaces: [.cellular, .other])
        #expect(ConnectionPathSelector.directPlan(addresses: addresses, network: cellular).map(\.address)
            == [Self.tailscale, Self.magic])
        #expect(ConnectionPathSelector.directPlan(addresses: addresses, network: nil).first?.address == Self.lan,
                "unknown network: LAN is tried")
    }

    @Test func lanWinsImmediatelyOnLAN() async {
        let log = Log()
        let start = ContinuousClock.now
        let outcome = await ConnectionPathSelector.select(
            plan: Self.plan([Self.lan, Self.tailscale]),
            racers: Self.racers(log, direct: [Self.lan.host: (true, .milliseconds(20)),
                                              Self.tailscale.host: (true, .milliseconds(20))],
                                relay: (true, .milliseconds(150))))
        guard case .direct(let address, let value) = outcome else {
            Issue.record("expected LAN, got \(outcome)")
            return
        }
        #expect(address == Self.lan && value == Self.lan.host)
        #expect(log.dialed.get() == [Self.lan.host], "Tailscale is never tried")
        #expect(ContinuousClock.now - start < .milliseconds(140), "committed before ICE finished: the pre-warm was cancelled")
    }

    @Test func tailscaleWinsWhenLANFails() async {
        let log = Log()
        let outcome = await ConnectionPathSelector.select(
            plan: Self.plan([Self.lan, Self.tailscale]),
            racers: Self.racers(log, direct: [Self.lan.host: (false, .milliseconds(30)),
                                              Self.tailscale.host: (true, .milliseconds(60))],
                                relay: (true, .milliseconds(10))))
        guard case .direct(let address, _) = outcome else {
            Issue.record("expected Tailscale, got \(outcome)")
            return
        }
        #expect(address == Self.tailscale)
        #expect(log.dialed.get() == [Self.lan.host, Self.tailscale.host])
        #expect(log.discardedRelays.get() == ["ice"], "ICE connected first but went unused: bye")
    }

    @Test func iceWinsWhenEveryDirectAddressFailsAndTheLoserIsCancelled() async {
        let log = Log()
        let outcome = await ConnectionPathSelector.select(
            plan: Self.plan([Self.lan, Self.tailscale], budget: .milliseconds(100)),
            racers: Self.racers(log, direct: [Self.lan.host: (false, .milliseconds(10)),
                                              Self.tailscale.host: (true, .seconds(30))],
                                relay: (true, .milliseconds(20))))
        guard case .relay(let relay) = outcome else {
            Issue.record("expected ICE, got \(outcome)")
            return
        }
        #expect(relay == "ice")
        #expect(log.cancelledDials.get() == [Self.tailscale.host], "Tailscale was cut off at its budget")
        #expect(log.discardedRelays.get().isEmpty)
    }

    @Test func iceWinsAtOnceWithNoDirectAddress() async {
        let log = Log()
        let outcome = await ConnectionPathSelector.select(plan: [], racers: Self.racers(log, direct: [:],
                                                                                        relay: (true, .milliseconds(10))))
        guard case .relay = outcome else {
            Issue.record("expected ICE, got \(outcome)")
            return
        }
    }

    @Test func nothingAnswersAndNoRelay() async {
        let log = Log()
        let outcome = await ConnectionPathSelector.select(
            plan: Self.plan([Self.lan], budget: .milliseconds(50)),
            racers: Self.racers(log, direct: [Self.lan.host: (true, .seconds(30))], relay: nil))
        guard case .failed = outcome else {
            Issue.record("expected failure, got \(outcome)")
            return
        }
        #expect(log.cancelledDials.get() == [Self.lan.host])
    }

    @Test func failedRelayAndFailedDirectFail() async {
        let log = Log()
        let outcome = await ConnectionPathSelector.select(
            plan: Self.plan([Self.lan]),
            racers: Self.racers(log, direct: [Self.lan.host: (false, .milliseconds(10))], relay: (false, .milliseconds(10))))
        guard case .failed = outcome else {
            Issue.record("expected failure, got \(outcome)")
            return
        }
    }

    /// The production relay racer against a fake Worker: a pre-warmed ICE session that loses to a direct address
    /// ends with `bye`, so its TURN credentials are revoked at once.
    @Test @MainActor func anUnusedPrewarmedICESessionSendsBye() async throws {
        let room = FakeRelayRoom()
        let h = try RelayQUICHarness(room: room, options: ICEQUICLoopbackTests.loopback)
        defer { h.teardown() }
        #expect(await h.start())
        var relay = RelayDialConfiguration(baseURL: URL(string: "wss://relay.test")!, room: h.relayHost.room,
                                           signer: try SecIdentityRelaySigner(identity: h.viewer.identity),
                                           deviceName: "Test iPad", options: ICEQUICLoopbackTests.loopback,
                                           connector: room.connector)
        relay.options.connectTimeout = .seconds(8)
        let production = ConnectionPathSelector.viewerRacers(hostFingerprint: h.host.fingerprint, deviceName: "Test iPad",
                                                             relay: relay)
        // The direct address answers only after ICE has connected (the Host's ICE session too).
        let racers = ConnectionPathSelector.Racers<String, ICESession>(
            dialDirect: { address, _ in
                _ = await eventually(8) {
                    let hostSessions = await MainActor.run { h.relayHost.liveSessionCount }
                    return await room.welcomed.count == 1 && hostSessions == 1
                }
                try? await Task.sleep(for: .milliseconds(300))
                return address.host
            },
            prewarmRelay: production.prewarmRelay,
            discardRelay: production.discardRelay)
        let outcome = await ConnectionPathSelector.select(
            plan: [.init(address: Self.lan, budget: .seconds(10))], racers: racers)
        guard case .direct = outcome else {
            Issue.record("expected the direct address to win, got \(outcome)")
            return
        }
        let sid = try #require(await room.welcomed.first)
        #expect(await eventually { await room.byes.contains(sid) }, "the unused session's TURN credentials are revoked")
        #expect(h.hostTransport.get() == nil, "no QUIC session was ever made on it")
    }

    // MARK: - Milestone 3: nearby links in the order

    static let wifi = NetworkSnapshot(status: .satisfied, interfaces: [.wifi, .other])

    @Test func planOrderIsUSBThenLANThenNearbyThenTailscale() {
        let lan2 = HostAddress(kind: .lan, host: "mac.local")
        let addresses = [Self.tailscale, Self.lan, Self.magic, lan2, Self.lan]
        #expect(ConnectionPathSelector.plan(addresses: addresses, network: Self.wifi, usb: true, nearby: true) == [
            .link(.init(kind: .usb, budget: .milliseconds(500))),
            .address(.init(address: Self.lan, budget: .milliseconds(1500))),
            .address(.init(address: lan2, budget: .milliseconds(1500))),
            .link(.init(kind: .peerToPeer, budget: .seconds(4))),
            .address(.init(address: Self.tailscale, budget: .seconds(3))),
            .address(.init(address: Self.magic, budget: .seconds(3))),
        ])
        // No Wi-Fi or Ethernet: no LAN address, but the cable and Direct Wireless need none.
        let cellular = NetworkSnapshot(status: .satisfied, interfaces: [.cellular])
        #expect(ConnectionPathSelector.plan(addresses: addresses, network: cellular, usb: true, nearby: true) == [
            Self.link(.usb, budget: ConnectionPathSelector.usbListWait),
            Self.link(.peerToPeer, budget: ConnectionPathSelector.nearbyBudget),
            Self.address(Self.tailscale, budget: ConnectionPathSelector.tailscaleBudget),
            Self.address(Self.magic, budget: ConnectionPathSelector.tailscaleBudget),
        ])
        // Without links it is the M2 plan.
        #expect(ConnectionPathSelector.plan(addresses: addresses, network: Self.wifi, usb: false, nearby: false)
            == ConnectionPathSelector.directPlan(addresses: addresses, network: Self.wifi).map { .address($0) })
    }

    @Test @MainActor func noWiredNoUSBStep() throws {
        let suite = "ConnectionPathSelectorTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let links = DirectLinks(defaults: defaults) // not browsing: no wired listing
        let record = HostRecordV1(fp: String(repeating: "ab", count: 32), name: "Studio Mac",
                                  addrs: [Self.lan, Self.tailscale], editedAt: Date())
        let wanted = ConnectionPathSelector.linkSteps(links: links, record: record, nearbyName: "Studio Mac",
                                                      nearby: nil)
        #expect(!wanted.usb, "the Host isn't listed on a wired interface")
        #expect(!wanted.nearby, "never reached over Direct Wireless, and no search asked for")
        let steps = ConnectionPathSelector.plan(addresses: record.addrs, network: Self.wifi, usb: wanted.usb,
                                                nearby: wanted.nearby)
        #expect(!steps.contains { if case .link = $0 { true } else { false } })
        #expect(steps == [Self.address(Self.lan, budget: .milliseconds(1500)),
                          Self.address(Self.tailscale, budget: .seconds(3))])

        links.rememberP2P(fp: record.fp)
        #expect(ConnectionPathSelector.linkSteps(links: links, record: record, nearbyName: nil, nearby: nil).nearby,
                "a Host once reached over Direct Wireless gets the step")
        #expect(!ConnectionPathSelector.linkSteps(links: links, record: record, nearbyName: nil, nearby: false).nearby)
        let none = ConnectionPathSelector.linkSteps(links: nil, record: record, nearbyName: nil, nearby: true)
        #expect(!none.usb && !none.nearby, "no links, no link steps")
    }

    @Test func usbWinsBeforeLANDialed() async throws {
        let lo0 = try #require(await loopbackInterface())
        let log = Log()
        let start = ContinuousClock.now
        let outcome = await ConnectionPathSelector.select(
            plan: [Self.link(.usb), Self.address(Self.lan), Self.link(.peerToPeer), Self.address(Self.tailscale)],
            racers: Self.racers(log, direct: [Self.lan.host: (true, .milliseconds(10)),
                                              Self.tailscale.host: (true, .milliseconds(10))],
                                links: [.usb: (true, .milliseconds(10)), .peerToPeer: (true, .milliseconds(10))],
                                interface: lo0, relay: (true, .milliseconds(150))))
        guard case .link(let candidate, let standby) = outcome else {
            Issue.record("expected USB, got \(outcome)")
            return
        }
        #expect(candidate.kind == .usb && candidate.interface == lo0)
        #expect(log.dialed.get().isEmpty, "no address is dialed before the cable")
        #expect(log.linkSearches.get() == [.usb])
        #expect(ContinuousClock.now - start < .milliseconds(140), "committed before ICE finished")
        #expect(standby == nil, "the relay hadn't connected: no standby")
        #expect(log.discardedRelays.get() == ["ice"], "the pre-warm, cancelled, connected late anyway: bye")
    }

    @Test func usbMissingFallsToLAN() async throws {
        let lo0 = try #require(await loopbackInterface())
        let log = Log()
        let outcome = await ConnectionPathSelector.select(
            plan: [Self.link(.usb), Self.address(Self.lan), Self.address(Self.tailscale)],
            racers: Self.racers(log, direct: [Self.lan.host: (true, .milliseconds(10))],
                                links: [.usb: (false, .milliseconds(20))], interface: lo0, relay: nil))
        guard case .direct(let address, _) = outcome else {
            Issue.record("expected LAN, got \(outcome)")
            return
        }
        #expect(address == Self.lan)
        #expect(log.linkSearches.get() == [.usb])
        #expect(log.dialed.get() == [Self.lan.host])
    }

    @Test func lanWinsBeforeNearbyBrowse() async throws {
        let lo0 = try #require(await loopbackInterface())
        let log = Log()
        let outcome = await ConnectionPathSelector.select(
            plan: [Self.address(Self.lan), Self.link(.peerToPeer), Self.address(Self.tailscale)],
            racers: Self.racers(log, direct: [Self.lan.host: (true, .milliseconds(20))],
                                links: [.peerToPeer: (true, .milliseconds(1))], interface: lo0,
                                relay: (true, .milliseconds(150))))
        guard case .direct(let address, _) = outcome else {
            Issue.record("expected LAN, got \(outcome)")
            return
        }
        #expect(address == Self.lan)
        #expect(log.linkSearches.get().isEmpty, "Direct Wireless is never browsed when LAN answers")
        #expect(log.dialed.get() == [Self.lan.host])
    }

    @Test func nearbyWinsBeforeTailscale() async throws {
        let lo0 = try #require(await loopbackInterface())
        let log = Log()
        let outcome = await ConnectionPathSelector.select(
            plan: [Self.address(Self.lan), Self.link(.peerToPeer), Self.address(Self.tailscale)],
            racers: Self.racers(log, direct: [Self.lan.host: (false, .milliseconds(20)),
                                              Self.tailscale.host: (true, .milliseconds(1))],
                                links: [.peerToPeer: (true, .milliseconds(30))], interface: lo0,
                                relay: (true, .milliseconds(10))))
        guard case .link(let candidate, let standby) = outcome else {
            Issue.record("expected Direct Wireless, got \(outcome)")
            return
        }
        #expect(candidate.kind == .peerToPeer)
        #expect(log.dialed.get() == [Self.lan.host], "Tailscale is never dialed")
        #expect(standby == "ice", "ICE connected first: kept warm until the link's pinned session is up")
        #expect(log.discardedRelays.get().isEmpty)
    }

    /// Astra's handoff fix: a Bonjour listing is not the Host proven (the pinned QUIC handshake over it comes later),
    /// so a relay already connected when the link is found is handed over as its standby, never discarded. The
    /// caller ends it once the link is up, or fails over to it without signaling again. A direct address still
    /// discards it: its pinned answer already proved the Host's key there.
    @Test func linkWinPreservesWarmStandbyRelayInsteadOfDiscarding() async throws {
        let lo0 = try #require(await loopbackInterface())
        for kind in [PacketPathInfo.Kind.usb, .peerToPeer] {
            let log = Log()
            let plan: [ConnectionPathSelector.Step] = kind == .usb
                ? [Self.address(Self.lan), Self.link(.usb)] // a late cable, after a LAN address that fails
                : [Self.address(Self.lan), Self.link(.peerToPeer), Self.address(Self.tailscale)]
            let outcome = await ConnectionPathSelector.select(
                plan: plan,
                racers: Self.racers(log, direct: [Self.lan.host: (false, .milliseconds(40))],
                                    links: [kind: (true, .milliseconds(10))], interface: lo0,
                                    relay: (true, .milliseconds(5))))
            guard case .link(let candidate, let standby) = outcome else {
                Issue.record("\(kind): expected the link, got \(outcome)")
                continue
            }
            #expect(candidate.kind == kind)
            #expect(standby == "ice", "\(kind): the warm relay is handed over")
            #expect(log.discardedRelays.get().isEmpty, "\(kind): discardRelay is never called: no bye before auth")
            #expect(log.dialed.get() == [Self.lan.host], "\(kind): nothing after the link")
        }

        // The control: a direct address still ends the warm relay (`bye`).
        let log = Log()
        let outcome = await ConnectionPathSelector.select(
            plan: [Self.address(Self.lan, budget: .milliseconds(300))],
            racers: Self.racers(log, direct: [Self.lan.host: (true, .milliseconds(40))], relay: (true, .milliseconds(5))))
        guard case .direct(let address, _) = outcome else {
            Issue.record("expected LAN, got \(outcome)")
            return
        }
        #expect(address == Self.lan && log.discardedRelays.get() == ["ice"])
    }

    @Test func relayOnlyAfterAllDirectAndLinkStepsFail() async throws {
        let lo0 = try #require(await loopbackInterface())
        let log = Log()
        let budget = Duration.milliseconds(100)
        let start = ContinuousClock.now
        let outcome = await ConnectionPathSelector.select(
            plan: [Self.link(.usb, budget: budget), Self.address(Self.lan, budget: budget),
                   Self.link(.peerToPeer, budget: budget), Self.address(Self.tailscale, budget: budget)],
            racers: Self.racers(log, direct: [Self.lan.host: (false, .milliseconds(10)),
                                              Self.tailscale.host: (false, .milliseconds(10))],
                                links: [.usb: (false, .milliseconds(10)), .peerToPeer: (true, .seconds(30))],
                                interface: lo0, relay: (true, .milliseconds(5))))
        guard case .relay(let relay) = outcome else {
            Issue.record("expected ICE, got \(outcome)")
            return
        }
        #expect(relay == "ice")
        #expect(log.linkSearches.get() == [.usb, .peerToPeer])
        #expect(log.dialed.get() == [Self.lan.host, Self.tailscale.host], "every step ran before the relay won")
        #expect(log.cancelledLinks.get() == [.peerToPeer], "Direct Wireless was cut off at its budget")
        #expect(ContinuousClock.now - start >= budget, "the relay connected at 5 ms but waited for every step")
        #expect(log.discardedRelays.get().isEmpty)
    }

    @Test func linkStepCutAtBudget() async throws {
        let lo0 = try #require(await loopbackInterface())
        let log = Log()
        let start = ContinuousClock.now
        let outcome = await ConnectionPathSelector.select(
            plan: [Self.link(.peerToPeer, budget: .milliseconds(80)), Self.address(Self.lan)],
            racers: Self.racers(log, direct: [Self.lan.host: (true, .milliseconds(10))],
                                links: [.peerToPeer: (true, .seconds(30))], interface: lo0, relay: nil))
        let elapsed = ContinuousClock.now - start
        guard case .direct(let address, _) = outcome else {
            Issue.record("expected LAN after the cut-off, got \(outcome)")
            return
        }
        #expect(address == Self.lan)
        #expect(log.cancelledLinks.get() == [.peerToPeer], "the search was cancelled at its budget")
        #expect(elapsed >= .milliseconds(80) && elapsed < .seconds(2))
    }

    // MARK: - A held relay goes stale (the Host drops an unused path 10 s after attaching it)

    /// A relay pre-warm that numbers its sessions ("ice-1", "ice-2", …), each connecting after `after`; from session
    /// `failFrom` on, it fails.
    static func numberedPrewarm(_ made: Locked<Int>, after: Duration = .milliseconds(5),
                                failFrom: Int = .max) -> @Sendable () async -> String? {
        {
            let n = made.mutate { $0 += 1; return $0 }
            try? await Task.sleep(for: after)
            return n < failFrom ? "ice-\(n)" : nil
        }
    }

    @Test func aStaleHeldRelayIsDiscardedAndAFreshOneWins() async {
        let log = Log(), made = Locked(0)
        var racers = Self.racers(log, direct: [Self.lan.host: (false, .seconds(30))], relay: nil)
        racers.prewarmRelay = Self.numberedPrewarm(made)
        // ice-1 connects at 5 ms and waits for the 300 ms step: stale. With no age allowed at all, the fresh one
        // still wins: a relay is refreshed once per selection, never in a loop.
        let outcome = await ConnectionPathSelector.select(plan: [Self.address(Self.lan, budget: .milliseconds(300))],
                                                          racers: racers, maxPrewarmAge: .zero)
        guard case .relay(let relay) = outcome else {
            Issue.record("expected ICE, got \(outcome)")
            return
        }
        #expect(relay == "ice-2")
        #expect(log.discardedRelays.get() == ["ice-1"], "the stale one ended with bye")
        #expect(made.get() == 2)
    }

    @Test func aRelayWithinItsAgeWinsAsIs() async {
        let log = Log(), made = Locked(0)
        var racers = Self.racers(log, direct: [Self.lan.host: (false, .seconds(30))], relay: nil)
        racers.prewarmRelay = Self.numberedPrewarm(made)
        let outcome = await ConnectionPathSelector.select(plan: [Self.address(Self.lan, budget: .milliseconds(300))],
                                                          racers: racers, maxPrewarmAge: .seconds(2))
        guard case .relay(let relay) = outcome else {
            Issue.record("expected ICE, got \(outcome)")
            return
        }
        #expect(relay == "ice-1" && made.get() == 1 && log.discardedRelays.get().isEmpty)
        #expect(ConnectionPathSelector.maxPrewarmAge == .seconds(6), "4 s of the Host's 10 s left for the handshake")
    }

    @Test func aFailedRefreshFailsTheSelection() async {
        let log = Log(), made = Locked(0)
        var racers = Self.racers(log, direct: [Self.lan.host: (false, .milliseconds(150))], relay: nil)
        racers.prewarmRelay = Self.numberedPrewarm(made, failFrom: 2)
        let outcome = await ConnectionPathSelector.select(plan: [Self.address(Self.lan, budget: .milliseconds(200))],
                                                          racers: racers, maxPrewarmAge: .milliseconds(50))
        guard case .failed = outcome else {
            Issue.record("expected failure, got \(outcome)")
            return
        }
        #expect(log.discardedRelays.get() == ["ice-1"], "never handed out stale")
        #expect(made.get() == 2)
    }

    @Test func aDirectWinStillDiscardsAStaleRelayOnce() async {
        let log = Log(), made = Locked(0)
        var racers = Self.racers(log, direct: [Self.lan.host: (true, .milliseconds(200))], relay: nil)
        racers.prewarmRelay = Self.numberedPrewarm(made)
        let outcome = await ConnectionPathSelector.select(plan: [Self.address(Self.lan, budget: .milliseconds(500))],
                                                          racers: racers, maxPrewarmAge: .zero)
        guard case .direct(let address, _) = outcome else {
            Issue.record("expected LAN, got \(outcome)")
            return
        }
        #expect(address == Self.lan)
        #expect(log.discardedRelays.get() == ["ice-1"] && made.get() == 1, "no refresh when a direct address wins")
    }

    /// The M2 call shape still compiles and runs: no links, no addresses, no relay → nothing to dial.
    @Test @MainActor func makeControllerKeepsTheM2CallShape() async {
        let record = HostRecordV1(fp: String(repeating: "cd", count: 32), name: "Studio Mac", editedAt: Date())
        let selection = await ConnectionPathSelector.makeController(
            record: record, identity: nil, network: Self.wifi, relay: nil, deviceName: "Test iPad")
        #expect(selection == nil)
        let withLinks = await ConnectionPathSelector.makeController(
            record: record, identity: nil, network: Self.wifi, relay: nil,
            links: DirectLinks(defaults: UserDefaults(suiteName: "ConnectionPathSelectorTests.m2") ?? .standard),
            nearby: false, deviceName: "Test iPad")
        #expect(withLinks == nil)
    }
}
