// darko-display (MIT). Real Pion ICE agents (DarkoICE) on loopback host candidates, signaled through an in-memory
// relay room, carrying real Glass Act QUIC: the Host side through `RelayHost` → `QUICServer.attach(path:
// admission: .remotePinnedOnly)`, the Viewer side through `ICESession.viewer` → `QUICTransport.connect(path:)`.
@testable import DarkoRelay
import Foundation
import GlassActTransport
import Testing

/// A Host (QUICServer + RelayHost) and a Viewer identity around one fake relay room.
@MainActor
final class RelayQUICHarness {
    let room: FakeRelayRoom
    let host: (identity: SecIdentity, fingerprint: String)
    let viewer: (identity: SecIdentity, fingerprint: String)
    let server: QUICServer
    let serverQueue = DispatchQueue(label: "test.relay.server")
    let relayHost: RelayHost
    let hostTransport = Locked<QUICTransport?>(nil)
    let hostReady = Locked(false)
    let attachedPaths = Locked<[ICEPacketTransport]>([])
    let options: ICESession.Options

    init(room: FakeRelayRoom, options: ICESession.Options) throws {
        self.room = room
        self.options = options
        host = try makeIdentity("host")
        viewer = try makeIdentity("viewer")
        let approved = viewer.fingerprint
        server = try QUICServer(port: 0, identity: host.identity, queue: serverQueue,
                                authorizePeer: { _ in false },
                                authorizeRemotePeer: { $0.fingerprint == approved && !$0.isAgent })
        let hostTransport = self.hostTransport, hostReady = self.hostReady
        server.onTransport = { transport in
            hostTransport.set(transport)
            transport.onState = { if $0 == .ready { hostReady.set(true) } }
            transport.start()
        }
        let server = self.server, attachedPaths = self.attachedPaths
        relayHost = RelayHost(
            configuration: .init(baseURL: URL(string: "wss://relay.test")!, deviceName: "Test Mac",
                                 sessionOptions: options,
                                 reconnect: .init(enabled: true, initialDelay: 0.05, maxDelay: 0.2, jitter: 0),
                                 connector: room.connector),
            signer: try SecIdentityRelaySigner(identity: host.identity)) { path in
                attachedPaths.mutate { $0.append(path) }
                server.attach(path: path, admission: .remotePinnedOnly)
            }
    }

    /// The Host's room socket is up and its allowlist (the viewer) is stored.
    func start() async -> Bool {
        relayHost.start(allowedViewers: [viewer.fingerprint])
        let fp = viewer.fingerprint
        return await eventually {
            guard relayHost.isOnline else { return false }
            return await room.allowList == [fp]
        }
    }

    struct Dial {
        let session: ICESession
        let path: ICEPacketTransport
        let client: QUICTransport
        let control: Locked<[Data]>
        let datagrams: Locked<Int>
        let ready: Locked<Bool>
        let finished: Locked<Bool>
    }

    /// The Viewer: ICE over the relay, then QUIC over the ICE path.
    func dial() async throws -> Dial {
        let session = ICESession.viewer(baseURL: URL(string: "wss://relay.test")!, room: relayHost.room,
                                        signer: try SecIdentityRelaySigner(identity: viewer.identity),
                                        deviceName: "Test iPhone", options: options, connector: room.connector)
        let path = try await session.connect()
        let client = QUICTransport.connect(path: path, fingerprint: host.fingerprint, identity: viewer.identity,
                                           queue: DispatchQueue(label: "test.relay.client"))
        let control = Locked<[Data]>([]), datagrams = Locked(0), ready = Locked(false), finished = Locked(false)
        client.onControl = { data in control.mutate { $0.append(data) } }
        client.onDatagram = { _ in datagrams.mutate { $0 += 1 } }
        client.onState = { state in
            switch state {
            case .ready: ready.set(true)
            case .failed, .cancelled: finished.set(true)
            case .connecting: break
            }
        }
        client.start()
        return Dial(session: session, path: path, client: client, control: control, datagrams: datagrams,
                    ready: ready, finished: finished)
    }

    func teardown() {
        relayHost.stop()
        server.cancel()
    }
}

@Suite(.serialized) struct ICEQUICLoopbackTests {
    static let loopback = ICESession.Options(includeLoopback: true, ipv4Only: true)

    @Test @MainActor func quicRunsOverICEAndSurvivesTheSignalingSocketDropping() async throws {
        let h = try RelayQUICHarness(room: FakeRelayRoom(), options: Self.loopback)
        defer { h.teardown() }
        #expect(await h.start())
        let dial = try await h.dial()
        defer { dial.client.cancel() }
        #expect(dial.path.maxPacket == 1200)
        #expect(dial.path.pathInfo.kind == .ice && dial.path.pathInfo.isRemotePath)
        #expect(dial.path.pathInfo.route == .direct, "host candidates on loopback")
        #expect(dial.session.phase == .connected)
        #expect(await eventually { dial.ready.get() && h.hostReady.get() }, "QUIC over ICE: \(dial.client.lastFailReason)")
        guard let host = h.hostTransport.get() else { return }

        // The Host admitted it under the remote policy, over the ICE path.
        #expect(host.pathInfo.isRemotePath)
        #expect(host.pathInfo.kind == .ice)
        #expect(h.attachedPaths.get().count == 1)
        #expect(h.attachedPaths.get().first?.maxPacket == 1200)
        #expect(host.peerCertificate?.fingerprint == h.viewer.fingerprint)
        #expect(dial.client.maxDatagramSize == 1168, "1200 − QUIC short header and AEAD tag − DATAGRAM frame")

        // Control and datagrams both ways.
        let hostControl = Locked<[Data]>([]), hostDatagrams = Locked(0)
        h.serverQueue.sync {
            host.onControl = { data in hostControl.mutate { $0.append(data) } }
            host.onDatagram = { _ in hostDatagrams.mutate { $0 += 1 } }
        }
        host.sendControl(Data("hello viewer".utf8))
        dial.client.sendControl(Data("hello host".utf8))
        for _ in 0..<20 { host.sendDatagram(Data(repeating: 0xAB, count: 1100)) }
        for _ in 0..<20 { dial.client.sendDatagram(Data(repeating: 0xCD, count: 1168)) }
        #expect(await eventually { dial.control.get().contains(Data("hello viewer".utf8))
                && hostControl.get().contains(Data("hello host".utf8)) })
        #expect(await eventually { dial.datagrams.get() >= 18 && hostDatagrams.get() >= 18 })

        // Carbon #1: the signaling sockets drop (Cloudflare recycling them). Media must not notice.
        let byesBefore = await h.room.byes
        await h.room.dropAll()
        #expect(await eventually { !dial.session.isSignalingAttached })
        #expect(await eventually { h.relayHost.isOnline }, "the Host reclaims its room")
        try await Task.sleep(for: .seconds(1.5))
        #expect(!dial.path.isCancelled && !dial.finished.get())
        #expect(dial.session.phase == .connected)
        #expect(h.attachedPaths.get().allSatisfy { !$0.isCancelled })
        #expect(await h.room.byes == byesBefore, "a socket drop never revokes TURN")
        let before = dial.datagrams.get()
        host.sendControl(Data("still here".utf8))
        for _ in 0..<20 { host.sendDatagram(Data(repeating: 0xEF, count: 900)) }
        #expect(await eventually { dial.control.get().contains(Data("still here".utf8)) && dial.datagrams.get() >= before + 18 },
                "QUIC still flows after the signaling drop")
        #expect(h.relayHost.liveSessionCount == 1, "the connected session outlives its socket")

        // The session's end tears the path down (and nothing can be signaled for it any more).
        dial.client.cancel()
        #expect(await eventually { dial.path.isCancelled && dial.session.phase == .ended })
        #expect(dial.path.waitUntilClosed(timeout: 5))
        #expect(await eventually { h.relayHost.liveSessionCount == 0 }, "the Host's path ends with its QUIC session")
    }

    @Test @MainActor func endingAConnectedSessionSendsBye() async throws {
        let h = try RelayQUICHarness(room: FakeRelayRoom(), options: Self.loopback)
        defer { h.teardown() }
        #expect(await h.start())
        let dial = try await h.dial()
        #expect(await eventually { dial.ready.get() && h.hostReady.get() })
        let sid = try #require(dial.session.sid)
        #expect(await h.room.byes.isEmpty)
        dial.client.cancel() // the user disconnects: QUIC tears down its path → bye
        #expect(await eventually { await h.room.byes.contains(sid) }, "bye revokes the session's TURN credentials")
        #expect(dial.session.sentBye)
        #expect(await eventually { h.relayHost.liveSessionCount == 0 })
    }

    @Test @MainActor func unapprovedViewerNeverGetsASession() async throws {
        let room = FakeRelayRoom()
        let h = try RelayQUICHarness(room: room, options: Self.loopback)
        defer { h.teardown() }
        #expect(await h.start())
        let stranger = ICESession.viewer(baseURL: URL(string: "wss://relay.test")!, room: h.relayHost.room,
                                         signer: EphemeralRelaySigner(), deviceName: "Stranger",
                                         options: Self.loopback, connector: room.connector)
        await #expect(throws: ICESession.Failure.refused("not-allowed")) { try await stranger.connect() }
        #expect(await room.welcomed.isEmpty)
        // Approving publishes a strictly newer allowlist.
        let v = await room.allowVersion
        h.relayHost.setAllowedViewers([h.viewer.fingerprint, EphemeralRelaySigner().fingerprint])
        #expect(await eventually { await room.allowVersion > v })
    }

    /// `darko_ice_send` refuses an empty datagram or one over `maxPacket` (-2); QUIC never offers one.
    @Test func oversizeDatagramsAreRefused() throws {
        let t = try ICEPacketTransport(options: .init(role: .controlling, includeLoopback: true))
        defer { t.cancel() }
        let bytes = [UInt8](repeating: 0x42, count: 1201)
        bytes.withUnsafeBufferPointer { t.send($0.baseAddress!, count: 1201) }
        #expect(t.refusedSends == 1)
        bytes.withUnsafeBufferPointer { t.send($0.baseAddress!, count: 0) }
        #expect(t.refusedSends == 2)
        bytes.withUnsafeBufferPointer { t.send($0.baseAddress!, count: 1200) }
        #expect(t.refusedSends == 2, "exactly maxPacket is queued")
        let (ufrag, pwd) = try t.localCredentials()
        #expect(!ufrag.isEmpty && !pwd.isEmpty)
        #expect(t.pathInfo == PacketPathInfo(kind: .ice, isRemotePath: true))
    }

    /// Cancelling closes the agent off-queue and releases its Go context; nothing fires afterwards.
    @Test func cancelClosesTheAgent() throws {
        let t = try ICEPacketTransport(options: .init(role: .controlled, includeLoopback: true))
        let fired = Locked(0)
        t.onFailure = { _ in fired.mutate { $0 += 1 } }
        t.start(on: DispatchQueue(label: "test.ice.packets"))
        try t.gather()
        t.cancel()
        t.cancel() // idempotent
        #expect(t.isCancelled)
        #expect(t.waitUntilClosed(timeout: 5))
        #expect(fired.get() == 0)
        #expect(throws: ICETransportError.self) { try t.gather() }
    }
}
