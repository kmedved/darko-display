// darko-display (MIT). The path race: which path wins, when, and what becomes of the losers.
import DarkoDirect
@testable import DarkoRelay
import DarkoSync
import DarkoTestSupport
import Foundation
import GlassActTransport
import Network
import Testing

@Suite struct ConnectionPathSelectorTests {
    static let lan = HostAddress(kind: .lan, host: "192.168.1.20")
    static let lan2 = HostAddress(kind: .lan, host: "studio-mac.local")
    static let tailscale = HostAddress(kind: .tailscale, host: "100.101.1.2")
    static let magic = HostAddress(kind: .magicDNS, host: "mac.tail0.ts.net")

    /// One race and its expected end. Times are ms.
    struct Race: CustomTestStringConvertible {
        enum Nearby {
            case off
            case missing
            /// Found this long after the search for it begins.
            case found(after: Int)
        }

        var testDescription: String
        /// In dial order: what each says, and when. A dead one says nothing until its timeout.
        var addresses: [(HostAddress, ConnectionPathSelector.Answer, Int)]
        var awaiting: AddressProbeRule.Awaited?
        var nearby = Nearby.off
        /// When the pre-warmed relay connects; nil: no relay.
        var relay: Int?
        var winner: String
        var at: Int
    }

    static func dead(_ address: HostAddress) -> (HostAddress, ConnectionPathSelector.Answer, Int) {
        (address, .silent, 2500)
    }

    static let races: [Race] = [
        Race(testDescription: "the LAN address answers",
             addresses: [(lan, .hostKey, 20), (tailscale, .hostKey, 10)], relay: 800, winner: "192.168.1.20", at: 20),
        Race(testDescription: "a slow LAN address answers within the grace",
             addresses: [(lan, .hostKey, 150), (tailscale, .hostKey, 30)], winner: "192.168.1.20", at: 150),
        Race(testDescription: "the LAN address is dead",
             addresses: [dead(lan), (tailscale, .hostKey, 30)], relay: 100, winner: "100.101.1.2", at: 230),
        Race(testDescription: "the LAN address refuses",
             addresses: [(lan, .silent, 20), (tailscale, .hostKey, 30)], winner: "100.101.1.2", at: 30),
        Race(testDescription: "a remembered Tailscale address waits for nothing behind it",
             addresses: [(tailscale, .hostKey, 30), dead(lan)], winner: "100.101.1.2", at: 30),
        Race(testDescription: "two dead LAN addresses, Direct Wireless out of range",
             addresses: [dead(lan), dead(lan2), (tailscale, .hostKey, 30)], nearby: .missing, relay: 800,
             winner: "100.101.1.2", at: 1300),
        Race(testDescription: "Direct Wireless beats a Tailscale address that answered first",
             addresses: [dead(lan), (tailscale, .hostKey, 30)], nearby: .found(after: 400), relay: 900,
             winner: "Direct Wireless", at: 700),
        Race(testDescription: "Direct Wireless keeps the relay that had connected",
             addresses: [dead(lan), (tailscale, .hostKey, 30)], nearby: .found(after: 400), relay: 100,
             winner: "Direct Wireless, relay kept", at: 700),
        Race(testDescription: "every LAN address refuses: Direct Wireless is looked for at once",
             addresses: [(lan, .silent, 10), dead(tailscale)], nearby: .found(after: 100), winner: "Direct Wireless",
             at: 110),
        Race(testDescription: "a LAN answer beats Direct Wireless found first",
             addresses: [dead(lan), (lan2, .hostKey, 350)], nearby: .found(after: 100), winner: "studio-mac.local",
             at: 550),
        Race(testDescription: "no LAN address to wait for (cellular)",
             addresses: [(tailscale, .hostKey, 30)], nearby: .missing, winner: "100.101.1.2", at: 1000),
        Race(testDescription: "only Direct Wireless is there, and slow",
             addresses: [dead(lan)], nearby: .found(after: 2800), winner: "Direct Wireless", at: 3100),
        Race(testDescription: "everything is dead but the relay",
             addresses: [dead(lan), dead(lan2), dead(tailscale), dead(magic)], nearby: .missing, relay: 800,
             winner: "relay", at: 1400),
        Race(testDescription: "a direct address proves the key during the relay's grace",
             addresses: [(lan, .hostKey, 600)], relay: 100, winner: "192.168.1.20", at: 600),
        Race(testDescription: "a proven direct address still gives a preferred address 200 ms",
             addresses: [dead(lan), (tailscale, .hostKey, 650)], relay: 100, winner: "100.101.1.2", at: 850),
        Race(testDescription: "a late address cannot use the time set aside for Direct Wireless",
             addresses: [(lan, .hostKey, 900)], nearby: .missing, relay: 100, winner: "relay", at: 1300),
        Race(testDescription: "every address refuses: the relay as soon as it connects",
             addresses: [(lan, .silent, 10), (tailscale, .silent, 20)], relay: 300, winner: "relay", at: 300),
        Race(testDescription: "a relay slower than every timeout", addresses: [dead(lan)], relay: 2700, winner: "relay",
             at: 2700),
        Race(testDescription: "no address at all", addresses: [], relay: 50, winner: "relay", at: 50),
        Race(testDescription: "nothing", addresses: [dead(lan), dead(tailscale)], winner: "nothing", at: 2500),
        Race(testDescription: "another key never wins",
             addresses: [(lan, .otherKey, 10), (tailscale, .hostKey, 60)], winner: "100.101.1.2", at: 60),
        Race(testDescription: "another key loses to the relay",
             addresses: [(lan, .otherKey, 10)], relay: 200, winner: "relay", at: 200),
        Race(testDescription: "another key is reported when nothing else answers",
             addresses: [dead(lan), (tailscale, .otherKey, 10)], winner: "another key at 100.101.1.2", at: 2500),
        Race(testDescription: "a typed saved endpoint's other key ends the race",
             addresses: [(lan, .hostKey, 20), (tailscale, .otherKey, 100)], awaiting: .withinGrace(1),
             winner: "another key at 100.101.1.2", at: 100),
        Race(testDescription: "a race another key ends keeps no relay",
             addresses: [(lan, .hostKey, 20), (tailscale, .otherKey, 100)], awaiting: .withinGrace(1), relay: 50,
             winner: "another key at 100.101.1.2", at: 100),
        Race(testDescription: "a typed saved endpoint is waited for only within the grace",
             addresses: [(lan, .hostKey, 20), dead(tailscale)], awaiting: .withinGrace(1), winner: "192.168.1.20",
             at: 220),
        Race(testDescription: "a typed name proves itself before another address wins",
             addresses: [(lan, .hostKey, 20), (magic, .hostKey, 500)], awaiting: .proof(1), winner: "192.168.1.20",
             at: 500),
        Race(testDescription: "a typed name that proves nothing wins nothing",
             addresses: [(lan, .hostKey, 20), dead(magic)], awaiting: .proof(1), winner: "nothing", at: 2500),
    ]

    @Test(arguments: races) func race(_ race: Race) async throws {
        let lo0 = try #require(await loopbackInterface())
        let link = LinkCandidate(kind: .peerToPeer, endpoint: .hostPort(host: "::1", port: 1), interface: lo0,
                                 name: "Studio Mac", listedSince: .now)
        let byes = Locked(0)
        var findNearby: (@Sendable () async -> LinkCandidate?)?
        switch race.nearby {
        case .off: break
        case .missing:
            findNearby = {
                try? await Task.sleep(for: ConnectionPathSelector.nearbyBudget)
                return nil
            }
        case .found(let after):
            findNearby = { (try? await Task.sleep(for: .milliseconds(after))) == nil ? nil : link }
        }
        var prewarmRelay: (@Sendable () async -> String?)?
        if let after = race.relay {
            prewarmRelay = { // connects even when cancelled late, as a real one can
                try? await Task.sleep(for: .milliseconds(after))
                return "ice"
            }
        }
        let start = ContinuousClock.now
        let winner = await ConnectionPathSelector.select(
            addresses: race.addresses.map(\.0), awaiting: race.awaiting,
            ask: { address in
                let (_, answer, after) = race.addresses.first { $0.0 == address }!
                return (try? await Task.sleep(for: .milliseconds(after))) == nil ? .silent : answer
            },
            findNearby: findNearby, prewarmRelay: prewarmRelay,
            discardRelay: { _ in byes.mutate { $0 += 1 } })
        let elapsed = ContinuousClock.now - start

        let (name, keptRelay) = switch winner {
        case .direct(let address): (address.host, false)
        case .link(_, standby: nil): ("Direct Wireless", false)
        case .link: ("Direct Wireless, relay kept", true)
        case .relay: ("relay", true)
        case .unanswered(otherKey: nil): ("nothing", false)
        case .unanswered(let address?): ("another key at \(address.host)", false)
        }
        #expect(name == race.winner)
        #expect(elapsed >= .milliseconds(race.at) && elapsed < .milliseconds(race.at + 400), "after \(elapsed)")
        #expect(byes.get() == (race.relay != nil && !keptRelay ? 1 : 0), "an unused relay ends with one bye")
    }

    /// AWDL costs the Wi-Fi jitter, so it stays off when a LAN address answers in time.
    @Test func aLANAnswerStartsNoNearbySearch() async {
        let searches = Locked(0)
        let winner = await ConnectionPathSelector.select(
            addresses: [Self.lan], ask: { _ in .hostKey },
            findNearby: {
                searches.mutate { $0 += 1 }
                return nil
            },
            prewarmRelay: nil, discardRelay: { (_: String) in })
        guard case .direct = winner else { return #expect(Bool(false), "\(winner)") }
        #expect(searches.get() == 0)
    }

    /// A private address may be a VPN's and a name public, so on cellular only what is link-local isn't asked.
    @Test func onCellularOnlyLinkLocalAddressesAreLeftOut() {
        let addresses = ["studio.local", "fe80::1", "10.8.0.5", "192.168.1.20", "studio.example.com", "100.101.1.2"]
            .map { HostAddress(kind: .inferred(forHost: $0), host: $0) }
        let cellular = NetworkSnapshot(status: .satisfied, availableInterfaces: [
            .init(.cellular, name: "pdp_ip0"), .init(.other, name: "utun0"),
        ])
        #expect(ConnectionPathSelector.reachable(addresses, on: cellular) == Array(addresses.dropFirst(2)))
        let wifi = NetworkSnapshot(status: .satisfied, availableInterfaces: [
            .init(.wifi, name: "en0"), .init(.cellular, name: "pdp_ip0"),
        ])
        #expect(ConnectionPathSelector.reachable(addresses, on: wifi) == addresses)
        #expect(ConnectionPathSelector.reachable(addresses, on: nil) == addresses)
    }

    // MARK: The apps' race, over real QUIC and ICE

    /// A pre-warmed ICE session that loses to a direct address ends with `bye`, so its TURN credentials are revoked
    /// at once.
    @Test @MainActor func anUnusedPrewarmedICESessionSendsBye() async throws {
        let room = FakeRelayRoom()
        let h = try RelayQUICHarness(room: room, options: ICEQUICLoopbackTests.loopback)
        defer { h.teardown() }
        #expect(await h.start())
        let relay = try h.relayDial()
        // The direct address answers only after ICE has connected (the Host's ICE session too).
        let winner = await ConnectionPathSelector.select(
            addresses: [Self.lan],
            ask: { _ in
                _ = await eventually(8) {
                    let hostSessions = await MainActor.run { h.relayHost.liveSessionCount }
                    return await room.welcomed.count == 1 && hostSessions == 1
                }
                try? await Task.sleep(for: .milliseconds(300))
                return .hostKey
            },
            findNearby: nil, prewarmRelay: { await ConnectionPathSelector.prewarm(relay) },
            discardRelay: { $0.close() })
        guard case .direct = winner else { return #expect(Bool(false), "\(winner)") }
        let sid = try #require(await room.welcomed.first)
        #expect(await eventually { await room.byes.contains(sid) }, "the unused session's TURN credentials are revoked")
        #expect(h.hostTransport.get() == nil, "no QUIC session was ever made on it")
    }

    /// The production race from the harness's Viewer to the Mac with `fingerprint`.
    @MainActor static func race(_ h: RelayQUICHarness, to address: HostAddress, fingerprint: String,
                                relay: RelayDialConfiguration? = nil, warmRelay: ICESession? = nil,
                                dialedAfter delay: Duration = .zero) async
        -> ConnectionPathSelector.Winner<ICESession> {
        await ConnectionPathSelector.select(addresses: [address], fingerprint: fingerprint, identity: h.viewer.identity,
                                            deviceName: "Test iPad", relay: relay, warmRelay: warmRelay,
                                            dialedAfter: delay)
    }

    @Test @MainActor func anAddressWinsOnlyWithTheHostsKey() async throws {
        let h = try RelayQUICHarness(room: FakeRelayRoom(), options: ICEQUICLoopbackTests.loopback)
        defer { h.teardown() }
        let address = try await h.listen()
        let reached = await Self.race(h, to: address, fingerprint: h.host.fingerprint)
        guard case .direct(address) = reached else { return #expect(Bool(false), "\(reached)") }
        let other = await Self.race(h, to: address, fingerprint: h.viewer.fingerprint)
        guard case .unanswered(otherKey: address) = other else { return #expect(Bool(false), "\(other)") }
        #expect(h.hostTransport.get() == nil, "a probe is no session")
    }

    /// A failed link's relay: it still loses to a direct address, and carries the session when none answers, without
    /// signaling again.
    @Test @MainActor func aWarmRelayLosesToADirectAddressAndWinsWithoutOne() async throws {
        let room = FakeRelayRoom()
        let h = try RelayQUICHarness(room: room, options: ICEQUICLoopbackTests.loopback)
        defer { h.teardown() }
        #expect(await h.start())
        let (relay, address) = (try h.relayDial(), try await h.listen())

        let unused = try #require(await ConnectionPathSelector.prewarm(relay))
        let direct = await Self.race(h, to: address, fingerprint: h.host.fingerprint, relay: relay, warmRelay: unused)
        guard case .direct = direct else { return #expect(Bool(false), "\(direct)") }
        #expect(await eventually { await room.byes == [unused.sid] })

        let warm = try #require(await ConnectionPathSelector.prewarm(relay))
        let relayed = await Self.race(h, to: HostAddress(kind: .lan, host: "127.0.0.1", port: 1),
                                      fingerprint: h.host.fingerprint, relay: relay, warmRelay: warm)
        guard case .relay(let session) = relayed else { return #expect(Bool(false), "\(relayed)") }
        #expect(session === warm && session.usablePath() != nil)
        #expect(await room.welcomed.count == 2, "no third session")
        relayed.discard()
        #expect(await eventually { await room.byes.count == 2 })
    }

    /// A warm relay the Host would have dropped by the time the winner is dialed is replaced, not raced.
    @Test @MainActor func aWarmRelayThatWontLastIsReplaced() async throws {
        let room = FakeRelayRoom()
        let h = try RelayQUICHarness(room: room, options: ICEQUICLoopbackTests.loopback)
        defer { h.teardown() }
        #expect(await h.start())
        let relay = try h.relayDial()
        let dead = HostAddress(kind: .lan, host: "127.0.0.1", port: 1)

        let warm = try #require(await ConnectionPathSelector.prewarm(relay))
        let kept = await Self.race(h, to: dead, fingerprint: h.host.fingerprint, relay: relay, warmRelay: warm,
                                   dialedAfter: .seconds(1))
        guard case .relay(let session) = kept else { return #expect(Bool(false), "\(kept)") }
        #expect(session === warm, "young enough for the Mac Viewer's redial")

        let replaced = await Self.race(h, to: dead, fingerprint: h.host.fingerprint, relay: relay, warmRelay: warm,
                                       dialedAfter: .milliseconds(3100))
        guard case .relay(let fresh) = replaced else { return #expect(Bool(false), "\(replaced)") }
        #expect(fresh !== warm && fresh.usablePath() != nil)
        #expect(await eventually { await room.byes == [warm.sid] })
        fresh.close()
    }
}
