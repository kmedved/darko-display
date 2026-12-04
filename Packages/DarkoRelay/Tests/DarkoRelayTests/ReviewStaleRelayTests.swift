// darko-display (MIT). A pre-warmed relay path that the Viewer holds while the direct steps run out their budgets is
// dropped by the Host after QUICServer.classifyTimeoutS (10 s). The selector must not hand that path out: past
// `maxPrewarmAge` it ends it (`bye`) and pre-warms a fresh one, which the session then comes up over.
//
// The production selector (`ConnectionPathSelector.plan` + `select`) with the production relay racer
// (`viewerRacers(...).prewarmRelay`) against the real `RelayHost` → `QUICServer.attach(path:)`. No direct address
// answers and no nearby link is listed (each is cut at its budget), so the relay wins; then the app's next step: a
// pinned QUIC session over the winning path.
import DarkoDirect
@testable import DarkoRelay
import DarkoSync
import Foundation
import GlassActTransport
import Testing

@Suite(.serialized) struct ReviewStaleRelayTests {
    static let wifi = NetworkSnapshot(status: .satisfied, interfaces: [.wifi, .other])

    struct Result {
        var budgets: Duration
        var selectedAfter: Duration
        /// Every session the room welcomed, in order, and every `bye` it received.
        var welcomed: [String]
        var byes: [String]
        var sid: String
        /// How long the winner had been connected when the selector returned it.
        var winnerAge: Duration?
        var viewerConnected: Bool
        var viewerPathCancelled: Bool
        var viewerSignalingAttached: Bool
        /// The paths the Host attached, in order: whether each is cancelled now.
        var hostPathsCancelled: [Bool]
        var quicReady: Bool
        var quicReason: String
        var hostSawSession: Bool
    }

    @MainActor
    static func run(addresses: [HostAddress], nearby: Bool) async throws -> Result? {
        let room = FakeRelayRoom()
        let h = try RelayQUICHarness(room: room, options: ICEQUICLoopbackTests.loopback)
        defer { h.teardown() }
        guard await h.start() else { return nil }
        let relay = RelayDialConfiguration(baseURL: URL(string: "wss://relay.test")!, room: h.relayHost.room,
                                           signer: try SecIdentityRelaySigner(identity: h.viewer.identity),
                                           deviceName: "Test iPhone", options: ICEQUICLoopbackTests.loopback,
                                           connector: room.connector)
        let production = ConnectionPathSelector.viewerRacers(hostFingerprint: h.host.fingerprint,
                                                             deviceName: "Test iPhone", relay: relay)
        let steps = ConnectionPathSelector.plan(addresses: addresses, network: wifi, usb: false, nearby: nearby)
        let budgets = steps.reduce(Duration.zero) { sum, step in
            switch step {
            case .address(let a): sum + a.budget
            case .link(let l): sum + l.budget
            }
        }
        let racers = ConnectionPathSelector.Racers<HostAddress, ICESession>(
            dialDirect: { _, budget in
                try? await Task.sleep(for: budget + .seconds(5)) // never answers: the selector cuts it at its budget
                return nil
            },
            findLink: { step in
                try? await Task.sleep(for: step.budget) // DirectLinks.waitForCandidate: nothing listed, whole budget
                return nil
            },
            prewarmRelay: production.prewarmRelay,
            discardRelay: production.discardRelay)
        let t0 = ContinuousClock.now
        let outcome = await ConnectionPathSelector.select(plan: steps, racers: racers)
        let selectedAfter = ContinuousClock.now - t0
        guard case .relay(let session) = outcome, let path = session.transport, let sid = session.sid else {
            Issue.record("expected the relay to win, got \(outcome)")
            return nil
        }
        defer { session.close() }
        var result = Result(budgets: budgets, selectedAfter: selectedAfter, welcomed: await room.welcomed,
                            byes: await room.byes, sid: sid,
                            winnerAge: session.connectedAt.map { t0 + selectedAfter - $0 },
                            viewerConnected: session.phase == .connected, viewerPathCancelled: path.isCancelled,
                            viewerSignalingAttached: session.isSignalingAttached, hostPathsCancelled: [],
                            quicReady: false, quicReason: "", hostSawSession: false)
        // ConnectionPathSelector.controller(overRelay:) takes the path when it is non-nil and not cancelled, then
        // runs the pinned QUIC session over it:
        let ready = Locked(false), finished = Locked(false)
        let client = QUICTransport.connect(path: path, fingerprint: h.host.fingerprint, identity: h.viewer.identity,
                                           queue: DispatchQueue(label: "test.stale.client"))
        client.onState = { state in
            switch state {
            case .ready: ready.set(true)
            case .failed, .cancelled: finished.set(true)
            case .connecting: break
            }
        }
        client.start()
        _ = await eventually(14) { ready.get() || finished.get() }
        result.quicReady = ready.get()
        result.quicReason = client.lastFailReason
        result.hostSawSession = h.hostTransport.get() != nil
        result.hostPathsCancelled = h.attachedPaths.get().map(\.isCancelled)
        client.cancel()
        return result
    }

    static func show(_ label: String, _ r: Result) {
        print("""
        STALE \(label): step budgets \(r.budgets); selector returned .relay after \(r.selectedAfter), \
        connected \(r.winnerAge.map { "\($0)" } ?? "?") before
        STALE   room: welcomed \(r.welcomed) byes \(r.byes); winner \(r.sid)
        STALE   host paths cancelled: \(r.hostPathsCancelled)
        STALE   QUIC over the winning path: ready=\(r.quicReady) reason="\(r.quicReason)" hostSawSession=\(r.hostSawSession)
        """)
    }

    /// Control: one LAN address (1.5 s of budgets). The first relay is still fresh when it wins; nothing is redone.
    @Test @MainActor func shortPlanUsesTheFirstRelay() async throws {
        let r = try #require(try await Self.run(addresses: [HostAddress(kind: .lan, host: "192.168.1.20")],
                                                nearby: false))
        Self.show("1.5 s plan", r)
        #expect(r.welcomed == [r.sid] && r.byes.isEmpty)
        #expect(r.quicReady && r.hostSawSession)
    }

    /// A saved Mac with two LAN addresses, a Tailscale address and a MagicDNS name, reached over Direct Wireless
    /// before (so the plan has the 4 s nearby step): 1.5 + 1.5 + 4 + 3 + 3 = 13 s of budgets before the relay may
    /// win, past the Host's 10 s. The relay pre-warmed at the start is replaced and the session comes up anyway.
    @Test @MainActor func longPlanWinsOverAFreshRelay() async throws {
        let addresses = [HostAddress(kind: .lan, host: "192.168.1.20"), HostAddress(kind: .lan, host: "studio-mac.local"),
                         HostAddress(kind: .tailscale, host: "100.101.1.2"),
                         HostAddress(kind: .magicDNS, host: "mac.tail0.ts.net")]
        let r = try #require(try await Self.run(addresses: addresses, nearby: true))
        Self.show("13 s plan", r)
        #expect(r.budgets == .seconds(13) && r.selectedAfter >= r.budgets)
        // Two sessions: the stale one ended with `bye` (by the Host when it dropped the path, or by the selector
        // discarding it), and the winner is the second, fresh one.
        #expect(r.welcomed.count == 2)
        let stale = try #require(r.welcomed.first)
        #expect(r.byes.contains(stale) && !r.byes.contains(r.sid))
        #expect(r.sid == r.welcomed.last)
        #expect(r.winnerAge.map { $0 < ConnectionPathSelector.maxPrewarmAge } == true)
        #expect(r.viewerConnected && !r.viewerPathCancelled && r.viewerSignalingAttached)
        #expect(r.hostPathsCancelled.first == true, "the Host dropped the stale path")
        // The session the app starts on the winner comes up.
        #expect(r.quicReady, "\(r.quicReason)")
        #expect(r.hostSawSession)
        #expect(r.hostPathsCancelled.last == false)
    }
}
