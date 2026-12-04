// darko-display (MIT). Teardown: a session's `bye` (the only thing that revokes its TURN credentials before their
// 4 h TTL) reaches the Worker before the signaling socket closes, whoever ends it — the session itself, its
// release, or `RelayHost.stop()`; and the ICE packet path's callbacks are set and cleared under its lock.
//
// Sends go through a `RecordingSocket` that holds each frame back 20 ms, so the outbox is always backed up
// (credentials and candidates ahead of the `bye`) when the socket is asked to close.
@testable import DarkoRelay
import Foundation
import GlassActTransport
import Testing

@Suite(.serialized) struct RelayByeDeliveryTests {
    static let base = URL(string: "wss://relay.test")!
    static let loopback = ICESession.Options(includeLoopback: true, ipv4Only: true)

    /// A bare host client in `room`: online, `viewers` allowed, never answering `incoming` (its sessions stay
    /// negotiating).
    static func onlineHost(in room: FakeRelayRoom, allowing viewers: [String]) async throws
        -> (client: SignalingClient, room: String) {
        let signer = EphemeralRelaySigner()
        let id = RelayRoom.id(hostFingerprint: signer.fingerprint)
        let client = SignalingClient(baseURL: base, room: id, role: .host, signer: signer, connector: room.connector)
        await client.start()
        #expect(await eventually { await room.hostOnline })
        client.post(.allow(v: 1, fps: viewers))
        #expect(await eventually { await room.allowList == viewers })
        return (client, id)
    }

    @Test func aClientThatNeverStartedFinishesCleanly() async throws {
        let connects = Locked(0)
        let room = FakeRelayRoom()
        let client = SignalingClient(baseURL: Self.base, room: String(repeating: "2", count: 64), role: .viewer,
                                     signer: EphemeralRelaySigner(), connector: { url in
                                         connects.mutate { $0 += 1 }
                                         return try await room.connector(url)
                                     })
        let ended = Locked(false)
        let reader = Task {
            for await _ in client.events {}
            ended.set(true)
        }
        client.finish()
        #expect(await eventually(3) { ended.get() }, "nothing to flush: the client just ends")
        reader.cancel()
        await client.start()
        #expect(connects.get() == 0, "a finished client never opens a socket")
        #expect(await !client.isConnected)
    }

    @Test func finishFlushesTheOutboxBeforeClosing() async throws {
        let room = FakeRelayRoom()
        let wire = WireRecorder(sendDelay: .milliseconds(20))
        let signer = EphemeralRelaySigner()
        let client = SignalingClient(baseURL: Self.base, room: RelayRoom.id(hostFingerprint: signer.fingerprint),
                                     role: .host, signer: signer, connector: wire.connector(room.connector))
        await client.start()
        #expect(await eventually { await client.isConnected })
        let frames: [SignalingMessage] = (1...5).map { .allow(v: Int64($0), fps: []) } + [.bye(sid: "s")]
        for frame in frames { client.post(frame) }
        client.finish()
        #expect(await eventually { wire.allClosed })
        let socket = try #require(wire.sockets.first)
        let sent = socket.log.compactMap { entry -> SignalingMessage? in
            guard case .sent(let text) = entry else { return nil }
            return try? SignalingMessage.decode(text)
        }
        #expect(Array(sent.suffix(frames.count)) == frames, "every queued frame went out, in order")
        #expect(socket.log.last == .closed, "then the socket closed")
        #expect(await eventually { await room.allowVersion == 5 })
    }

    /// The viewer's session ends and is released (`deinit`) while its own outbox is still backed up: its `bye` must
    /// still go out ahead of the socket's close.
    @Test func aReleasedViewerSessionSendsByeBeforeItsSocketCloses() async throws {
        let room = FakeRelayRoom()
        let viewerSigner = EphemeralRelaySigner()
        let host = try await Self.onlineHost(in: room, allowing: [viewerSigner.fingerprint])
        let wire = WireRecorder(sendDelay: .milliseconds(20))

        weak var released: ICESession?
        let sid: String
        do {
            let session = ICESession.viewer(baseURL: Self.base, room: host.room, signer: viewerSigner,
                                            deviceName: "iPad", options: Self.loopback,
                                            connector: wire.connector(room.connector))
            released = session
            let attempt = Task { try await session.connect() }
            #expect(await eventually { session.phase == .negotiating })
            sid = try #require(session.sid)
            session.close()
            await #expect(throws: ICESession.Failure.cancelled) { try await attempt.value }
            #expect(session.sentBye)
        }
        #expect(await eventually { released == nil }, "the ended session is released (deinit)")
        #expect(await eventually { wire.allClosed }, "and its socket closes")
        #expect(wire.sentBeforeClose(.bye(sid: sid)), "bye went out before the close: \(wire.sockets.map(\.log))")
        #expect(await eventually { await room.byes == [sid] }, "the Worker heard it (TURN credentials revoked)")
        await host.client.stop()
    }

    /// A host session dropped without ever being closed still owes its `bye`; its release sends it.
    @Test func releasingAnUnclosedHostSessionSendsItsBye() async throws {
        let posted = Locked<[SignalingMessage]>([])
        weak var released: ICESession?
        do {
            let session = ICESession(incoming: "abc", viewerFingerprint: String(repeating: "a", count: 64),
                                     viewerDevice: "iPad", iceServers: [], options: Self.loopback,
                                     post: { message in posted.mutate { $0.append(message) } })
            released = session
        }
        #expect(released == nil)
        #expect(posted.get() == [.bye(sid: "abc")])
    }

    /// `RelayHost.stop()` closes every session and then finishes its socket at once: each session's `bye` must be
    /// in the outbox ahead of the finish.
    @Test @MainActor func stoppingTheHostSendsEverySessionsByeBeforeClosing() async throws {
        let room = FakeRelayRoom()
        let wire = WireRecorder(sendDelay: .milliseconds(20))
        let viewers = [EphemeralRelaySigner(), EphemeralRelaySigner()]
        let relayHost = RelayHost(
            configuration: .init(baseURL: Self.base, deviceName: "Test Mac", sessionOptions: Self.loopback,
                                 reconnect: .never, connector: wire.connector(room.connector)),
            signer: EphemeralRelaySigner()) { $0.cancel() }
        relayHost.start(allowedViewers: viewers.map(\.fingerprint))
        let allowed = relayHost.allowedViewers
        #expect(await eventually { await room.allowList == allowed })

        // Bare viewers: each join gives the Host a negotiating session that nobody answers, so both stay live.
        var clients: [SignalingClient] = []
        for signer in viewers {
            let client = SignalingClient(baseURL: Self.base, room: relayHost.room, role: .viewer, signer: signer,
                                         connector: room.connector)
            await client.start()
            clients.append(client)
        }
        #expect(await eventually {
            guard relayHost.liveSessionCount == 2 else { return false }
            return await room.welcomed.count == 2
        })
        let sids = await room.welcomed

        relayHost.stop()
        #expect(relayHost.liveSessionCount == 0 && !relayHost.isOnline)
        #expect(await eventually { wire.allClosed }, "the Host's socket closes")
        for sid in sids {
            #expect(wire.sentBeforeClose(.bye(sid: sid)), "bye \(sid) went out before the close: \(wire.sockets.map(\.log))")
        }
        #expect(await eventually { await Set(room.byes) == Set(sids) }, "the Worker heard every bye")
        for client in clients { await client.stop() }
    }
}

/// Holds a transport and cancels it on release, as an owner (QUIC) does.
private final class CancelsOnRelease {
    let transport: ICEPacketTransport
    init(_ transport: ICEPacketTransport) { self.transport = transport }
    deinit { transport.cancel() }
}

@Suite struct ICEPacketCallbackTests {
    @Test func callbacksAreSetReadAndClearedUnderTheLock() throws {
        let t = try ICEPacketTransport(options: .init(role: .controlled, includeLoopback: true))
        t.onPacket = { _, _, _ in }
        t.onDrainComplete = { _ in }
        t.onPathChange = { _ in }
        t.onFailure = { _ in }
        #expect(t.onPacket != nil && t.onDrainComplete != nil && t.onPathChange != nil && t.onFailure != nil)

        // Swapped on some threads while read on others (data-race free under TSan with the lock).
        let queue = DispatchQueue(label: "test.ice.packets")
        t.start(on: queue)
        DispatchQueue.concurrentPerform(iterations: 2000) { i in
            switch i % 4 {
            case 0: t.onFailure = { _ in }
            case 1: _ = t.onFailure
            case 2: t.onPathChange = i % 8 == 2 ? nil : { _ in }
            default: _ = t.onPathChange
            }
        }

        t.cancel()
        queue.sync {} // cancel() releases them on the packet queue
        #expect(t.onPacket == nil && t.onDrainComplete == nil && t.onPathChange == nil && t.onFailure == nil)
        #expect(t.waitUntilClosed(timeout: 5))
    }

    /// Replacing a callback releases the old closure outside the lock: here it holds the last reference to an owner
    /// whose deinit cancels the transport (which takes the lock again).
    @Test func aReplacedCallbackIsReleasedOutsideTheLock() throws {
        let t = try ICEPacketTransport(options: .init(role: .controlling, includeLoopback: true))
        do {
            let owner = CancelsOnRelease(t)
            t.onPacket = { _, _, _ in _ = owner }
        }
        #expect(!t.isCancelled)
        t.onPacket = nil
        #expect(t.isCancelled, "the owner's deinit ran and cancelled the transport, without deadlocking")
        #expect(t.onPacket == nil)
        #expect(t.waitUntilClosed(timeout: 5))
    }
}
