// darko-display (MIT). `NWPacketTransport` on loopback: real Glass Act QUIC over it (the Host side through
// `QUICServer.attach(path:admission:)` around an `NWListener`'s accepted connection, the Viewer side through
// `QUICTransport.connect(path:)` around `NWPacketTransport.dial`), its send/receive/cancel contract, and its pure
// kind and link-state rules (M3 blueprint §2.5, §3.2, §6.1).
@testable import DarkoDirect
import Foundation
import GlassActTransport
import Network
import Testing

/// A Host (`QUICServer` fed by a loopback `NWListener`) and a Viewer identity.
final class NWQUICHarness: @unchecked Sendable {
    let host: (identity: SecIdentity, fingerprint: String)
    let viewer: (identity: SecIdentity, fingerprint: String)
    let serverQueue = DispatchQueue(label: "test.nw.server", qos: .userInteractive)
    let server: QUICServer
    let listener: LoopbackListener
    let hostPaths = Locked<[NWPacketTransport]>([])
    let hostTransport = Locked<QUICTransport?>(nil)
    let hostReady = Locked(false)
    let hostFinished = Locked<Date?>(nil)
    let hostControl = Locked<[Data]>([])
    let hostDatagramBytes = Locked(0)
    /// `authorizePeer` (the local policy, which can prompt) and `authorizeRemotePeer` calls.
    let localChecks = Locked(0)
    let remoteChecks = Locked(0)

    init(admission: PacketAdmission, approveRemote: Bool = true) async throws {
        host = try makeIdentity("host")
        viewer = try makeIdentity("viewer")
        let approved = viewer.fingerprint
        let localChecks = self.localChecks, remoteChecks = self.remoteChecks
        let server = try QUICServer(
            port: 0, identity: host.identity, queue: serverQueue,
            authorizePeer: { peer in
                localChecks.mutate { $0 += 1 }
                return peer.fingerprint == approved
            },
            authorizeRemotePeer: { peer in
                remoteChecks.mutate { $0 += 1 }
                return approveRemote && peer.fingerprint == approved && !peer.isAgent
            })
        self.server = server
        let hostTransport = self.hostTransport, hostReady = self.hostReady, hostFinished = self.hostFinished
        let hostControl = self.hostControl, hostDatagramBytes = self.hostDatagramBytes
        server.onTransport = { transport in
            hostTransport.set(transport)
            transport.onControl = { data in hostControl.mutate { $0.append(data) } }
            transport.onDatagram = { data in hostDatagramBytes.mutate { $0 += data.count } }
            transport.onState = { state in
                switch state {
                case .ready: hostReady.set(true)
                case .failed, .cancelled: hostFinished.mutate { $0 = $0 ?? Date() }
                case .connecting: break
                }
            }
            transport.start()
        }
        let hostPaths = self.hostPaths
        listener = try await LoopbackListener.start { connection in
            let path = NWPacketTransport(accepted: connection, kind: .udp)
            hostPaths.mutate { $0.append(path) }
            server.attach(path: path, admission: admission)
        }
    }

    struct Dial {
        let path: NWPacketTransport
        let client: QUICTransport
        let control: Locked<[Data]>
        let datagramBytes: Locked<Int>
        let ready: Locked<Bool>
        let finished: Locked<Bool>
    }

    /// The Viewer: a USB-kind dial pinned to lo0, then QUIC over it.
    func dial() async throws -> Dial {
        let path = try await dialLoopback(listener, kind: .usb)
        let client = QUICTransport.connect(path: path, fingerprint: host.fingerprint, identity: viewer.identity,
                                           queue: DispatchQueue(label: "test.nw.client", qos: .userInteractive))
        let control = Locked<[Data]>([]), datagramBytes = Locked(0), ready = Locked(false), finished = Locked(false)
        client.onControl = { data in control.mutate { $0.append(data) } }
        client.onDatagram = { data in datagramBytes.mutate { $0 += data.count } }
        client.onState = { state in
            switch state {
            case .ready: ready.set(true)
            case .failed, .cancelled: finished.set(true)
            case .connecting: break
            }
        }
        client.start()
        return Dial(path: path, client: client, control: control, datagramBytes: datagramBytes, ready: ready,
                    finished: finished)
    }

    func teardown() {
        server.cancel()
        listener.cancel()
    }
}

@Suite(.serialized) struct NWPacketTransportTests {
    // MARK: Real QUIC

    @Test func quicOverNWPathReachesReadyBothSides() async throws {
        let h = try await NWQUICHarness(admission: .local)
        defer { h.teardown() }
        let dial = try await h.dial()
        defer { dial.client.cancel() }
        #expect(await eventually { dial.ready.get() && h.hostReady.get() }, "QUIC over NW: \(dial.client.lastFailReason)")
        let host = try #require(h.hostTransport.get())
        let hostPath = try #require(h.hostPaths.get().first)

        #expect(dial.path.maxPacket == 1232)
        #expect(dial.client.maxDatagramSize == 1200, "1232 − QUIC short header and AEAD tag − DATAGRAM frame")
        #expect(host.peerCertificate?.fingerprint == h.viewer.fingerprint)
        #expect(!host.pathInfo.isRemotePath, "admitted under the local policy")
        // A `.usb` dial over lo0 (not wired, not link-local) resolves to plain UDP, and QUIC hears of it.
        #expect(dial.path.pathInfo.kind == .udp)
        #expect(await eventually { dial.client.pathInfo.kind == .udp })

        // 200 control messages, 1 B to 3 KB (multi-packet). The control stream is a byte stream (`onControl` hands
        // over chunks as they arrive), so every byte must arrive once and in order.
        let messages = (0..<200).map { i in Data([UInt8(i & 0xFF)] + [UInt8](repeating: 0x5A, count: (i * 157) % 3000)) }
        let expected = messages.reduce(Data(), +)
        // The Host opens the control stream (its first write); the Viewer adopts it on that data.
        host.sendControl(Data("hello viewer".utf8))
        #expect(await eventually { dial.control.get().reduce(Data(), +) == Data("hello viewer".utf8) })
        for message in messages { dial.client.sendControl(message) }
        #expect(await eventually(20) { h.hostControl.get().reduce(0) { $0 + $1.count } >= expected.count })
        #expect(h.hostControl.get().reduce(Data(), +) == expected, "nothing lost or reordered on the control stream")

        // 5 MB of datagrams Host → Viewer (the pixel direction), paced like a busy stream.
        let size = host.maxDatagramSize
        let total = 5 * 1024 * 1024
        var offered = 0
        let started = Date()
        while offered < total {
            for _ in 0..<16 {
                host.sendDatagram(Data(repeating: 0xAB, count: size))
                offered += size
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        _ = await eventually(5) { dial.datagramBytes.get() >= offered * 9 / 10 }
        let received = dial.datagramBytes.get()
        let elapsed = Date().timeIntervalSince(started)
        print("NWPacketTransport: \(received) of \(offered) datagram bytes in \(String(format: "%.2f", elapsed)) s "
              + "(\(String(format: "%.1f", Double(received) / Double(offered) * 100)) %)")
        #expect(received >= offered / 2, "most datagrams cross loopback")
        host.sendControl(Data("after the burst".utf8))
        #expect(await eventually { dial.control.get().reduce(Data(), +).range(of: Data("after the burst".utf8)) != nil })

        for (side, stats) in [("viewer", dial.path.stats), ("host", hostPath.stats)] {
            #expect(stats.largestSent <= 1232, "\(side) sent \(stats.largestSent)")
            #expect(stats.largestReceived <= 1232, "\(side) received \(stats.largestReceived)")
            #expect(stats.refusedSends == 0 && stats.oversizeDrops == 0, "\(side): \(stats)")
            #expect(stats.received > 0 && stats.drains > 0 && stats.drains <= stats.received, "\(side): \(stats)")
        }
    }

    @Test func remotePinnedOnlyRefusesUnknownKeyWithoutPrompt() async throws {
        let h = try await NWQUICHarness(admission: .remotePinnedOnly, approveRemote: false)
        defer { h.teardown() }
        let dial = try await h.dial()
        defer { dial.client.cancel() }
        #expect(await eventually { dial.finished.get() }, "refused")
        #expect(!dial.ready.get())
        #expect(h.hostTransport.get() == nil)
        #expect(h.localChecks.get() == 0, "the local policy (the approval prompt) is never asked")
        #expect(h.remoteChecks.get() >= 1, "the remote policy refused it")
    }

    @Test func cancelIsIdempotentAndLingersClose() async throws {
        // Bare: nothing fires after cancel(), and the connection itself goes only after the linger.
        let accepted = Locked<NWPacketTransport?>(nil)
        let packets = Locked(0), drains = Locked(0), failures = Locked(0)
        let queue = DispatchQueue(label: "test.nw.cancel")
        let listener = try await LoopbackListener.start { connection in
            let path = NWPacketTransport(accepted: connection, kind: .udp)
            path.onPacket = { _, _, _ in packets.mutate { $0 += 1 } }
            path.onDrainComplete = { _ in drains.mutate { $0 += 1 } }
            path.onFailure = { _ in failures.mutate { $0 += 1 } }
            accepted.set(path)
            path.start(on: queue)
        }
        defer { listener.cancel() }
        let sender = try await rawSender(to: listener)
        defer { sender.cancel() }
        await sender.sendDatagram(Data(repeating: 1, count: 100))
        #expect(await eventually { packets.get() == 1 && drains.get() == 1 })
        let path = try #require(accepted.get())

        path.cancel()
        path.cancel()
        #expect(path.isCancelled)
        #expect(path.onPacket == nil && path.onDrainComplete == nil && path.onPathChange == nil && path.onFailure == nil)
        path.onPacket = { _, _, _ in packets.mutate { $0 += 100 } } // set after cancel: ignored
        #expect(path.onPacket == nil)
        if case .cancelled = path.connection.state { Issue.record("cancelled before the linger") }
        for _ in 0..<5 { await sender.sendDatagram(Data(repeating: 2, count: 100)) }
        #expect(await eventually(2) {
            if case .cancelled = path.connection.state { return true }
            return false
        }, "NWConnection.cancel() after closeLingerS")
        try await Task.sleep(for: .milliseconds(100))
        #expect(packets.get() == 1 && drains.get() == 1 && failures.get() == 0, "nothing fires after cancel()")

        // QUIC: the Viewer's close reaches the Host (CONNECTION_CLOSE leaves before the connection is cancelled).
        let h = try await NWQUICHarness(admission: .local)
        defer { h.teardown() }
        let dial = try await h.dial()
        #expect(await eventually { dial.ready.get() && h.hostReady.get() })
        let closedAt = Date()
        dial.client.cancel()
        #expect(await eventually(2) { dial.path.isCancelled })
        #expect(await eventually(2) { h.hostFinished.get() != nil })
        let latency = (h.hostFinished.get() ?? .distantFuture).timeIntervalSince(closedAt)
        print("NWPacketTransport: the Host saw CONNECTION_CLOSE after \(Int(latency * 1000)) ms")
        #expect(latency < 0.2, "the Host sees the close within 200 ms, not at its idle timeout")
    }

    @Test func sendsNeverBlockAndDropPastInFlightCap() async throws {
        // A stalled receiver: the listener never starts what it accepts.
        let stalled = Locked<[NWConnection]>([])
        let listener = try await LoopbackListener.start { connection in stalled.mutate { $0.append(connection) } }
        defer {
            listener.cancel()
            stalled.get().forEach { $0.cancel() }
        }
        let path = try await dialLoopback(listener, kind: .udp)
        defer { path.cancel() }
        let queue = DispatchQueue(label: "test.nw.sender")
        path.start(on: queue)
        #expect(await eventually(5) { path.isReady })

        let bytes = [UInt8](repeating: 0x42, count: 1200)
        let sends = 10_000
        let elapsed: Double = queue.sync {
            let start = DispatchTime.now().uptimeNanoseconds
            bytes.withUnsafeBufferPointer { buffer in
                for _ in 0..<sends { path.send(buffer.baseAddress!, count: buffer.count) }
            }
            return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        }
        let stats = path.stats
        print("NWPacketTransport: \(sends) sends in \(String(format: "%.1f", elapsed * 1000)) ms, "
              + "\(stats.sent) sent, \(stats.sendDrops) dropped")
        #expect(elapsed < 0.05, "sends never block")
        #expect(stats.sent == NWPacketTransport.maxInFlightSends, "completions can't run inside the burst")
        #expect(stats.sendDrops == sends - NWPacketTransport.maxInFlightSends)
        #expect(await eventually(5) { path.stats.inFlight == 0 }, "every send completes")
    }

    @Test func oversizeDatagramDropped() async throws {
        let accepted = Locked<NWPacketTransport?>(nil)
        let counts = Locked<[Int]>([])
        let queue = DispatchQueue(label: "test.nw.oversize")
        let listener = try await LoopbackListener.start { connection in
            let path = NWPacketTransport(accepted: connection, kind: .udp)
            path.onPacket = { _, count, _ in counts.mutate { $0.append(count) } }
            accepted.set(path)
            path.start(on: queue)
        }
        defer {
            listener.cancel()
            accepted.get()?.cancel()
        }
        let sender = try await rawSender(to: listener)
        defer { sender.cancel() }
        await sender.sendDatagram(Data(repeating: 0xEE, count: NWPacketTransport.slotBytes + 1))
        await sender.sendDatagram(Data(repeating: 0x11, count: NWPacketTransport.slotBytes))
        await sender.sendDatagram(Data(repeating: 0x22, count: 100))
        #expect(await eventually { counts.get().count == 2 })
        #expect(counts.get() == [NWPacketTransport.slotBytes, 100], "the 2049-byte datagram never reaches QUIC")
        let stats = try #require(accepted.get()).stats
        #expect(stats.oversizeDrops == 1)
        #expect(stats.largestReceived == NWPacketTransport.slotBytes)

        // Sending: empty and over-maxPacket datagrams are refused, never sent.
        let path = try #require(accepted.get())
        let big = [UInt8](repeating: 0, count: 1233)
        big.withUnsafeBufferPointer { buffer in
            queue.sync {
                path.send(buffer.baseAddress!, count: 1233)
                path.send(buffer.baseAddress!, count: 0)
            }
        }
        #expect(path.stats.refusedSends == 2)
    }

    @Test func drainsBatchUnderBurst() async throws {
        let accepted = Locked<NWPacketTransport?>(nil)
        let packets = Locked(0), drains = Locked(0), packetsAtDrain = Locked<[Int]>([])
        let queue = DispatchQueue(label: "test.nw.drain")
        let listener = try await LoopbackListener.start { connection in
            let path = NWPacketTransport(accepted: connection, kind: .udp)
            path.onPacket = { _, _, _ in packets.mutate { $0 += 1 } }
            path.onDrainComplete = { _ in
                drains.mutate { $0 += 1 }
                packetsAtDrain.mutate { $0.append(packets.get()) }
            }
            accepted.set(path)
            path.start(on: queue)
        }
        defer {
            listener.cancel()
            accepted.get()?.cancel()
        }
        let sender = try await rawSender(to: listener)
        defer { sender.cancel() }
        let burst = 2000
        let datagram = Data(repeating: 0x33, count: 1000)
        for _ in 0..<burst {
            sender.send(content: datagram, completion: .idempotent)
        }
        await sender.sendDatagram(datagram)
        // Loopback drops what overflows the socket buffer: wait until the count settles.
        var last = -1
        while packets.get() != last {
            last = packets.get()
            try await Task.sleep(for: .milliseconds(150))
        }
        let p = packets.get(), d = drains.get()
        print("NWPacketTransport: \(p) packets in \(d) drains (\(String(format: "%.1f", Double(p) / Double(max(d, 1)))) per drain)")
        #expect(p > 0)
        #expect(d >= 1 && d <= p, "one drain per burst at most per packet")
        let marks = packetsAtDrain.get()
        #expect(zip(marks, marks.dropFirst()).allSatisfy { $0 < $1 }, "every drain follows at least one new packet")
    }

    // MARK: Pure rules

    @Test func resolvedKindTable() {
        typealias T = NWPacketTransport
        // USB: wired and link-local, else "Direct · LAN".
        #expect(T.resolvedKind(requested: .usb, interfaceType: .wiredEthernet, remoteLinkLocal: true, remoteScope: "en2") == .usb)
        #expect(T.resolvedKind(requested: .usb, interfaceType: .wiredEthernet, remoteLinkLocal: false, remoteScope: nil) == .udp)
        #expect(T.resolvedKind(requested: .usb, interfaceType: .wifi, remoteLinkLocal: true, remoteScope: "en0") == .udp)
        #expect(T.resolvedKind(requested: .usb, interfaceType: .loopback, remoteLinkLocal: false, remoteScope: nil) == .udp)
        #expect(T.resolvedKind(requested: .usb, interfaceType: nil, remoteLinkLocal: true, remoteScope: "anpi0") == .udp)
        // Peer-to-peer: the remote scope must be awdl*/llw*.
        #expect(T.resolvedKind(requested: .peerToPeer, interfaceType: .wifi, remoteLinkLocal: true, remoteScope: "awdl0") == .peerToPeer)
        #expect(T.resolvedKind(requested: .peerToPeer, interfaceType: .wifi, remoteLinkLocal: true, remoteScope: "llw0") == .peerToPeer)
        #expect(T.resolvedKind(requested: .peerToPeer, interfaceType: .wifi, remoteLinkLocal: true, remoteScope: "en0") == .udp)
        #expect(T.resolvedKind(requested: .peerToPeer, interfaceType: .wifi, remoteLinkLocal: false, remoteScope: nil) == .udp)
        // Others stand.
        #expect(T.resolvedKind(requested: .udp, interfaceType: .wiredEthernet, remoteLinkLocal: true, remoteScope: "en2") == .udp)
        #expect(T.resolvedKind(requested: .ice, interfaceType: nil, remoteLinkLocal: false, remoteScope: nil) == .ice)
    }

    @Test func linkStateFailsOnlyAfterGrace() {
        typealias S = NWPacketTransport.LinkState
        // Never ready: fails at the ready timeout.
        var s = S(startedAt: 10)
        #expect(s.apply(.check, now: 10) == .recheck(at: 12.5))
        #expect(s.apply(.check, now: 12.49) == .recheck(at: 12.5))
        #expect(s.apply(.check, now: 12.5) == .lost("not ready"))
        #expect(s.apply(.ready, now: 13) == .lost("not ready"), "lost stays lost")

        // Ready, then waiting for ≥ 1 s: lost.
        s = S(startedAt: 0)
        #expect(s.apply(.ready, now: 0.1) == .ok)
        #expect(s.apply(.waiting, now: 5) == .recheck(at: 6))
        #expect(s.apply(.check, now: 5.99) == .recheck(at: 6))
        #expect(s.apply(.check, now: 6) == .lost("link lost"))

        // Waiting, recovered inside the grace: fine; a later spell starts its own clock.
        s = S(startedAt: 0)
        _ = s.apply(.ready, now: 0.1)
        #expect(s.apply(.waiting, now: 5) == .recheck(at: 6))
        #expect(s.apply(.ready, now: 5.9) == .ok)
        #expect(s.apply(.check, now: 6) == .ok)
        #expect(s.apply(.waiting, now: 7) == .recheck(at: 8))
        #expect(s.apply(.ready, now: 7.5) == .ok)

        // Not viable for ≥ 1 s: lost; viable again inside it: fine.
        s = S(startedAt: 0)
        _ = s.apply(.ready, now: 0.1)
        #expect(s.apply(.viable(false), now: 3) == .recheck(at: 4))
        #expect(s.apply(.viable(true), now: 3.5) == .ok)
        #expect(s.apply(.viable(false), now: 4) == .recheck(at: 5))
        #expect(s.apply(.check, now: 5) == .lost("link lost"))

        // Waiting and not viable overlap: the spell runs from the first.
        s = S(startedAt: 0)
        _ = s.apply(.ready, now: 0.1)
        #expect(s.apply(.viable(false), now: 2) == .recheck(at: 3))
        #expect(s.apply(.waiting, now: 2.5) == .recheck(at: 3))
        #expect(s.apply(.viable(true), now: 2.8) == .recheck(at: 3), "still waiting")
        #expect(s.apply(.check, now: 3) == .lost("link lost"))

        // .failed fails at once.
        s = S(startedAt: 0)
        #expect(s.apply(.failed("posix 50"), now: 0.2) == .lost("posix 50"))
    }

    @Test func peerToPeerDialScopesBonjourServiceEndpoint() async throws {
        let iface = try #require(await loopbackInterface())
        let service = NWEndpoint.service(name: "Darko abc123", type: "_darko-p2p._udp", domain: "local.", interface: nil)

        let p2p = LinkCandidate(kind: .peerToPeer, endpoint: service, interface: iface, name: "Studio", listedSince: .now)
        let scoped = NWPacketTransport.dialEndpoint(for: p2p)
        guard case let .service(name: n, type: t, domain: d, interface: bound) = scoped else {
            Issue.record("expected scoped Bonjour service endpoint, got \(scoped)")
            return
        }
        #expect(n == "Darko abc123" && t == "_darko-p2p._udp" && d == "local." && bound == iface)

        let transport = NWPacketTransport.dial(p2p)
        #expect(transport.connection.parameters.includePeerToPeer == true)
        #expect(transport.connection.parameters.requiredInterface == nil)
        transport.cancel()

        // USB leaves the service endpoint unscoped and pins requiredInterface instead.
        let usb = LinkCandidate(kind: .usb, endpoint: service, interface: iface, name: "Studio", listedSince: .now)
        let usbEp = NWPacketTransport.dialEndpoint(for: usb)
        if case let .service(name: _, type: _, domain: _, interface: usbBound) = usbEp {
            #expect(usbBound == nil)
        } else {
            Issue.record("expected service endpoint for usb")
        }
        let usbTransport = NWPacketTransport.dial(usb)
        #expect(usbTransport.connection.parameters.includePeerToPeer == false)
        #expect(usbTransport.connection.parameters.requiredInterface == iface)
        usbTransport.cancel()
    }
}
