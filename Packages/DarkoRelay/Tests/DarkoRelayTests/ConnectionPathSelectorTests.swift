// darko-display (MIT). The Viewer's path race: direct addresses in order with budgets, ICE pre-warmed in parallel,
// one winner, losers cancelled, unused ICE sessions ended with `bye`.
@testable import DarkoRelay
import DarkoSync
import Foundation
import Testing

@Suite struct ConnectionPathSelectorTests {
    static let lan = HostAddress(kind: .lan, host: "192.168.1.20")
    static let tailscale = HostAddress(kind: .tailscale, host: "100.101.1.2")
    static let magic = HostAddress(kind: .magicDNS, host: "mac.tail0.ts.net")

    /// Fast budgets so the race runs in milliseconds.
    static func plan(_ addresses: [HostAddress], budget: Duration = .milliseconds(300)) -> [ConnectionPathSelector.DirectStep] {
        addresses.map { .init(address: $0, budget: budget) }
    }

    /// What the mock racers saw.
    final class Log: @unchecked Sendable {
        let dialed = Locked<[String]>([])
        let cancelledDials = Locked<[String]>([])
        let discardedRelays = Locked<[String]>([])
        let discardedDirect = Locked<[String]>([])
    }

    /// Mocks: each address answers (or not) after a delay; the relay connects (or not) after a delay.
    static func racers(_ log: Log, direct: [String: (ok: Bool, after: Duration)],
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
            prewarmRelay: prewarm,
            discardRelay: { value in log.discardedRelays.mutate { $0.append(value) } })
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
}
