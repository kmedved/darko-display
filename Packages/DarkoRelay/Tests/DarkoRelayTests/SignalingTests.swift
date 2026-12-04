// darko-display (MIT). The relay protocol's frames as Server/SignalingWorker sends and expects them, the
// signaling client's hello / keepalive / reconnect, and the small relay helpers.
@testable import DarkoRelay
import DarkoSync
import Foundation
import GlassActTransport
import Testing

@Suite struct SignalingMessageTests {
    @Test func decodesEveryServerFrame() throws {
        #expect(try SignalingMessage.decode(#"{"t":"challenge","nonce":"bm9uY2U=","exp":1764763230000}"#)
            == .challenge(nonce: "bm9uY2U=", exp: 1_764_763_230_000))
        #expect(try SignalingMessage.decode(#"{"t":"ready","v":0}"#) == .ready(v: 0))
        #expect(try SignalingMessage.decode(#"{"t":"allow-ok","v":12}"#) == .allowOK(v: 12))
        #expect(try SignalingMessage.decode(#"{"t":"error","code":"allow-rollback","v":99}"#)
            == .error(code: "allow-rollback", v: 99))
        #expect(try SignalingMessage.decode(#"{"t":"error","code":"unknown-session","sid":"ab"}"#)
            == .error(code: "unknown-session", sid: "ab"))
        let ice = [ICEServer(urls: ["stun:stun.example:3478", "turn:turn.example:3478?transport=udp"],
                             username: "u", credential: "c")]
        #expect(try SignalingMessage.decode(
            #"{"t":"welcome","sid":"0123456789abcdef01234567","ice":[{"urls":["stun:stun.example:3478","turn:turn.example:3478?transport=udp"],"username":"u","credential":"c"}]}"#)
            == .welcome(sid: "0123456789abcdef01234567", ice: ice))
        #expect(try SignalingMessage.decode(#"{"t":"welcome","sid":"s","ice":[{"urls":"stun:a:3478"}]}"#)
            == .welcome(sid: "s", ice: [ICEServer(urls: ["stun:a:3478"])]), "urls may be one string")
        #expect(try SignalingMessage.decode(
            #"{"t":"incoming","sid":"s","viewerFp":"\#(String(repeating: "a", count: 64))","dev":"iPhone","ice":[]}"#)
            == .incoming(sid: "s", viewerFp: String(repeating: "a", count: 64), dev: "iPhone", ice: []))
        #expect(try SignalingMessage.decode(#"{"t":"sig","sid":"s","kind":"cand","data":"candidate:1 1 udp 1 1.2.3.4 5 typ host"}"#)
            == .sig(sid: "s", kind: .cand, data: .string("candidate:1 1 udp 1 1.2.3.4 5 typ host")))
        #expect(try SignalingMessage.decode(#"{"t":"sig","sid":"s","kind":"eoc"}"#) == .sig(sid: "s", kind: .eoc, data: nil))
        #expect(try SignalingMessage.decode(#"{"t":"sig","sid":"s","kind":"cred","data":{"ufrag":"u","pwd":"p"}}"#)
            == .sig(sid: "s", kind: .cred, data: .object(["ufrag": .string("u"), "pwd": .string("p")])))
        #expect(try SignalingMessage.decode(#"{"t":"peer-gone","sid":"s"}"#) == .peerGone(sid: "s"))
        #expect(try SignalingMessage.decode(#"{"t":"host-offline"}"#) == .hostOffline)
        #expect(try SignalingMessage.decode(#"{"t":"something-new","x":1}"#) == .unknown(type: "something-new"))
    }

    @Test func encodesClientFramesAsTheWorkerReadsThem() throws {
        func object(_ m: SignalingMessage) throws -> [String: Any] {
            try JSONSerialization.jsonObject(with: Data(m.encoded().utf8)) as! [String: Any]
        }
        let hello = try object(.hello(.init(role: .host, nonce: "n/+=", pub: "cHVi", ts: 1_764_763_200_000,
                                            sig: "c2ln", dev: "Mac")))
        #expect(hello["t"] as? String == "hello" && hello["role"] as? String == "host")
        #expect(hello["nonce"] as? String == "n/+=", "the nonce is echoed byte for byte")
        #expect((hello["ts"] as? NSNumber)?.int64Value == 1_764_763_200_000)
        #expect(hello["pub"] as? String == "cHVi" && hello["sig"] as? String == "c2ln" && hello["dev"] as? String == "Mac")
        let allow = try object(.allow(v: 5, fps: ["a", "b"]))
        #expect(allow["t"] as? String == "allow" && allow["v"] as? Int == 5 && allow["fps"] as? [String] == ["a", "b"])
        let sig = try object(.sig(sid: "s", kind: .cred, data: .object(["ufrag": .string("u"), "pwd": .string("p")])))
        #expect(sig["kind"] as? String == "cred" && (sig["data"] as? [String: String]) == ["ufrag": "u", "pwd": "p"])
        let eoc = try object(.sig(sid: "s", kind: .eoc, data: nil))
        #expect(eoc["data"] == nil, "no data key")
        #expect(try object(.bye(sid: "s")) as? [String: String] == ["t": "bye", "sid": "s"])
        // Round trip of everything.
        for m: SignalingMessage in [.challenge(nonce: "n", exp: 1), .ready(v: 3), .allowOK(v: 4), .peerGone(sid: "x"),
                                    .hostOffline, .welcome(sid: "s", ice: [ICEServer(urls: ["stun:a:1"])]),
                                    .incoming(sid: "s", viewerFp: "f", dev: "d", ice: []),
                                    .error(code: "busy"), .bye(sid: "s"), .allow(v: 9, fps: [])] {
            #expect(try SignalingMessage.decode(m.encoded()) == m)
        }
    }

    @Test func iceServersJSONIsWhatDarkoICETakes() throws {
        #expect(ICEServer.json([]) == "")
        let json = ICEServer.json([ICEServer(urls: ["turns:t.example:443?transport=tcp"], username: "u", credential: "c")])
        let parsed = try JSONSerialization.jsonObject(with: Data(json.utf8)) as! [[String: Any]]
        #expect(parsed.first?["urls"] as? [String] == ["turns:t.example:443?transport=tcp"])
        #expect(parsed.first?["username"] as? String == "u" && parsed.first?["credential"] as? String == "c")
    }

    @Test func backoffDoublesFromOneSecondToSixtyWithJitter() {
        let p = SignalingReconnectPolicy.backoff
        #expect(p.delay(attempt: 0, random: 0) == 1)
        #expect(p.delay(attempt: 1, random: 0) == 2)
        #expect(p.delay(attempt: 5, random: 0) == 32)
        #expect(p.delay(attempt: 6, random: 0) == 60)
        #expect(p.delay(attempt: 50, random: 0) == 60)
        #expect(p.delay(attempt: 6, random: 1) == 45, "jitter takes up to a quarter off")
        #expect(!SignalingReconnectPolicy.never.enabled)
    }

    @Test func fatalClosesBackOffFiveTenThirtySixty() {
        let p = SignalingReconnectPolicy.backoff
        #expect((0..<6).map { p.fatalDelay(attempt: $0, random: 0) } == [5, 10, 30, 60, 60, 60])
        #expect(p.fatalDelay(attempt: 2, random: 1) == 22.5, "with the same jitter")
        #expect(SignalingReconnectPolicy.fatalCloseCodes == [1009, 4400, 4403])
        // Capped at maxDelay, like every wait (the tests' fast policies stay fast).
        let fast = SignalingReconnectPolicy(enabled: true, initialDelay: 0.05, maxDelay: 0.2, jitter: 0)
        #expect(fast.fatalDelay(attempt: 0, random: 0) == 0.2)
        #expect(SignalingReconnectPolicy(enabled: true, fatalDelays: []).fatalDelay(attempt: 0, random: 0) == 60)
    }

    @Test func helloDeviceIsCutToSixtyFourUTF8BytesOnACharacterBoundary() throws {
        typealias Hello = SignalingMessage.Hello
        let family = "👨‍👩‍👧‍👦" // one Character, 25 UTF-8 bytes, 11 UTF-16 units
        #expect(Hello.deviceField(String(repeating: family, count: 30)) == family + family)
        #expect(Hello.deviceField(String(repeating: "€", count: 30)) == String(repeating: "€", count: 21))
        #expect(Hello.deviceField(String(repeating: "x", count: 65)) == String(repeating: "x", count: 64))
        #expect(Hello.deviceField("Kevin’s iPhone") == "Kevin’s iPhone")
        #expect(Hello.deviceField("") == "")
        let hello = try Hello.signed(role: .viewer, room: String(repeating: "0", count: 64), nonce: "n",
                                     timestampMS: 1, signer: EphemeralRelaySigner(),
                                     deviceName: String(repeating: family, count: 30))
        #expect(hello.dev.utf8.count <= Hello.maxDeviceBytes && hello.dev == family + family)
    }
}

/// A Worker that ends every socket of one client the same way: the challenge, then (after the hello) `before`, then a
/// close with the next of `codes` (the last repeating).
final class RefusingWorker: Sendable {
    let codes: [Int]
    let before: [SignalingMessage]
    let opened = Locked(0)

    init(codes: [Int], before: [SignalingMessage] = []) {
        self.codes = codes
        self.before = before
    }

    var connector: SignalingConnector {
        { [self] _ in
            let n = opened.mutate { $0 += 1; return $0 }
            let frames = [SignalingMessage.challenge(nonce: "bm9uY2U=", exp: .max)] + before
            return ScriptedSocket(frames: frames.compactMap { try? $0.encoded() },
                                  close: codes[min(n, codes.count) - 1])
        }
    }
}

/// Hands out `frames`, then fails every receive with close `close`; takes whatever is sent.
final class ScriptedSocket: SignalingTransport, @unchecked Sendable {
    private let frames: Locked<[String]>
    private let code: Int

    init(frames: [String], close code: Int) {
        self.frames = Locked(frames)
        self.code = code
    }

    func send(_ text: String) async throws {}

    func receive() async throws -> String {
        if let next = frames.mutate({ $0.isEmpty ? nil : $0.removeFirst() }) { return next }
        throw SignalingTransportError.closed(code: code, reason: "scripted")
    }

    func close() {}
}

@Suite(.serialized) struct SignalingBackoffTests {
    /// The waits a host client takes between sockets against `worker` (jitter off), until it has taken `count`.
    static func waits(against worker: RefusingWorker, count: Int) async -> [Duration] {
        let signer = EphemeralRelaySigner()
        let client = SignalingClient(baseURL: URL(string: "wss://relay.test")!,
                                     room: RelayRoom.id(hostFingerprint: signer.fingerprint), role: .host,
                                     signer: signer, reconnect: SignalingReconnectPolicy(enabled: true, jitter: 0),
                                     connector: worker.connector)
        let waits = Locked<[Duration]>([])
        await client.setReconnectSleep { wait in
            let taken = waits.mutate { $0.append(wait); return $0.count }
            if taken >= count { try? await Task.sleep(for: .seconds(60)) } // parked until stop() cancels it
        }
        await client.start()
        _ = await eventually { waits.get().count >= count }
        await client.stop()
        return Array(waits.get().prefix(count))
    }

    @Test func aHostWhoseAllowIsTooBigBacksOffDespiteReady() async {
        // ready → allow → 1009, every time: `ready` resets the ordinary ladder, not this one.
        let worker = RefusingWorker(codes: [1009], before: [.ready(v: 0)])
        #expect(await Self.waits(against: worker, count: 6) == [5, 10, 30, 60, 60, 60].map { .seconds($0) })
    }

    @Test func aHostNotEnrolledBacksOff() async {
        let worker = RefusingWorker(codes: [4403], before: [.error(code: "not-allowed")])
        #expect(await Self.waits(against: worker, count: 5) == [5, 10, 30, 60, 60].map { .seconds($0) })
        let malformed = RefusingWorker(codes: [4400], before: [.error(code: "bad-request")])
        #expect(await Self.waits(against: malformed, count: 2) == [5, 10].map { .seconds($0) })
    }

    @Test func ordinaryDropsKeepTheOneSecondLadderAndResetTheFatalOne() async {
        // Cloudflare recycling a healthy socket: back after 1 s each time (ready resets the ladder).
        let recycled = RefusingWorker(codes: [1001], before: [.ready(v: 0)])
        #expect(await Self.waits(against: recycled, count: 3) == [1, 1, 1].map { .seconds($0) })
        // Two refusals, a socket that ends some other way, then a refusal again: the fatal ladder starts over.
        let mixed = RefusingWorker(codes: [4403, 4403, 1006, 4403])
        #expect(await Self.waits(against: mixed, count: 4) == [5, 10, 1, 5].map { .seconds($0) })
    }
}

@Suite(.serialized) struct SignalingClientTests {
    @Test func hostHelloIsVerifiedAndAnsweredWithReady() async throws {
        let room = FakeRelayRoom()
        let signer = EphemeralRelaySigner()
        let client = SignalingClient(baseURL: URL(string: "wss://relay.test")!,
                                     room: RelayRoom.id(hostFingerprint: signer.fingerprint), role: .host,
                                     signer: signer, deviceName: "Mac", connector: room.connector)
        await client.start()
        var iterator = client.events.makeAsyncIterator()
        #expect(await iterator.next() == .open)
        #expect(await iterator.next() == .message(.ready(v: 0)))
        client.post(.allow(v: 10, fps: [signer.fingerprint]))
        #expect(await iterator.next() == .message(.allowOK(v: 10)))
        client.post(.allow(v: 10, fps: []))
        #expect(await iterator.next() == .message(.error(code: "allow-rollback", v: 10)))
        #expect(await room.hellos == [.host])
        #expect(await room.badSignatures == 0)
        await client.stop()
        guard case .closed(_, false)? = await iterator.next() else {
            Issue.record("expected a final close")
            return
        }
        #expect(await iterator.next() == nil)
    }

    @Test func aHostKeyForAnotherRoomIsRefused() async throws {
        let room = FakeRelayRoom()
        let client = SignalingClient(baseURL: URL(string: "wss://relay.test")!, room: String(repeating: "0", count: 64),
                                     role: .host, signer: EphemeralRelaySigner(), connector: room.connector)
        await client.start()
        var iterator = client.events.makeAsyncIterator()
        #expect(await iterator.next() == .open)
        guard case .closed(_, false)? = await iterator.next() else {
            Issue.record("expected the socket to close")
            return
        }
        #expect(await room.hostOnline == false)
    }

    @Test func keepalivePingsAndReconnectsWithBackoff() async throws {
        let room = FakeRelayRoom()
        let signer = EphemeralRelaySigner()
        let client = SignalingClient(baseURL: URL(string: "wss://relay.test")!,
                                     room: RelayRoom.id(hostFingerprint: signer.fingerprint), role: .host,
                                     signer: signer, reconnect: .init(enabled: true, initialDelay: 0.05, jitter: 0),
                                     pingInterval: .milliseconds(50), connector: room.connector)
        await client.start()
        let readies = Locked(0)
        let drops = Locked(0)
        let reader = Task {
            for await event in client.events {
                switch event {
                case .message(.ready): readies.mutate { $0 += 1 }
                case .closed(_, true): drops.mutate { $0 += 1 }
                default: break
                }
            }
        }
        #expect(await eventually { readies.get() == 1 })
        #expect(await eventually { await room.pings >= 3 }, "a text ping every interval; the room answers pong")
        await room.dropAll()
        #expect(await eventually { drops.get() == 1 && readies.get() == 2 }, "reconnected and re-authenticated")
        #expect(await client.isConnected)
        #expect(await room.hellos == [.host, .host])
        await client.stop()
        await reader.value
    }

    @Test func viewerOfAnOfflineHostHearsHostOffline() async throws {
        let room = FakeRelayRoom()
        let session = ICESession.viewer(baseURL: URL(string: "wss://relay.test")!,
                                        room: String(repeating: "1", count: 64), signer: EphemeralRelaySigner(),
                                        deviceName: "iPad", connector: room.connector)
        await #expect(throws: ICESession.Failure.hostOffline) { try await session.connect() }
        #expect(session.phase == .ended)
        #expect(await room.byes.isEmpty, "no session existed, so nothing to revoke")
    }
}

@Suite struct RelayHelperTests {
    @Test func darkoICEIsLinked() {
        let version = darkoICEVersion()
        #expect(version.hasPrefix("DarkoICE "))
        #expect(version.contains("pion/ice v4.4.10"))
    }

    @Test func baseURLsAreNormalizedAndRoomsAppended() throws {
        #expect(RelayDefaults.normalizedBaseURL("https://relay.example.com/")?.absoluteString == "wss://relay.example.com")
        #expect(RelayDefaults.normalizedBaseURL(" wss://a.workers.dev ")?.absoluteString == "wss://a.workers.dev")
        #expect(RelayDefaults.normalizedBaseURL("http://localhost:8787")?.absoluteString == "ws://localhost:8787")
        #expect(RelayDefaults.normalizedBaseURL("ftp://x") == nil)
        #expect(RelayDefaults.normalizedBaseURL("not a url") == nil)
        let base = try #require(URL(string: "wss://relay.example.com"))
        #expect(RelayDefaults.roomURL(base: base, room: "abc").absoluteString == "wss://relay.example.com/v1/rooms/abc/ws")
    }

    /// TURN credentials ride the signaling socket, so cleartext is refused unless the Worker is on this machine.
    @Test func cleartextIsRefusedExceptOnLoopback() throws {
        #expect(RelayDefaults.normalizedBaseURL("ws://relay.example.com") == nil)
        #expect(RelayDefaults.normalizedBaseURL("http://relay.example.com") == nil)
        #expect(RelayDefaults.normalizedBaseURL("ws://192.168.1.20:8787") == nil)
        #expect(RelayDefaults.normalizedBaseURL("WS://Relay.Example.com/prefix/") == nil)
        #expect(RelayDefaults.normalizedBaseURL("wss://relay.example.com")?.absoluteString == "wss://relay.example.com")
        #expect(RelayDefaults.normalizedBaseURL("https://relay.example.com")?.absoluteString == "wss://relay.example.com")
        #expect(RelayDefaults.normalizedBaseURL("ws://127.0.0.1:8787")?.absoluteString == "ws://127.0.0.1:8787")
        #expect(RelayDefaults.normalizedBaseURL("ws://localhost:8787")?.absoluteString == "ws://localhost:8787")
        #expect(RelayDefaults.normalizedBaseURL("http://[::1]:8787")?.absoluteString == "ws://[::1]:8787")

        let defaults = try #require(UserDefaults(suiteName: "darko-relay-test-\(UUID().uuidString)"))
        #expect(!RelayDefaults.setSignalingURLOverride("ws://relay.example.com", defaults: defaults))
        #expect(defaults.string(forKey: RelayDefaults.signalingURLOverrideKey) == nil)
        #expect(RelayDefaults.signalingBaseURL(for: RelayConfig(url: "ws://relay.example.com"), defaults: defaults)
            == RelayDefaults.signalingURL)
    }

    @Test func overridesAndTheEnabledSwitch() throws {
        let defaults = try #require(UserDefaults(suiteName: "darko-relay-test-\(UUID().uuidString)"))
        #expect(RelayDefaults.signalingBaseURL(defaults: defaults) == RelayDefaults.signalingURL)
        #expect(RelayDefaults.setSignalingURLOverride("https://mine.example", defaults: defaults))
        #expect(RelayDefaults.signalingBaseURL(defaults: defaults)?.absoluteString == "wss://mine.example")
        #expect(RelayDefaults.isRelayEnabled(defaults: defaults))
        let record = RelayConfig(url: "wss://record.example", enabled: nil)
        #expect(RelayDefaults.signalingBaseURL(for: record, defaults: defaults)?.absoluteString == "wss://record.example")
        #expect(!RelayDefaults.isRelayEnabled(for: RelayConfig(enabled: false), defaults: defaults))
        defaults.set(false, forKey: RelayDefaults.relayEnabledKey)
        #expect(!RelayDefaults.isRelayEnabled(defaults: defaults))
        defaults.removeObject(forKey: RelayDefaults.relayEnabledKey)
        #expect(!RelayDefaults.setSignalingURLOverride("gopher://x", defaults: defaults))
        #expect(RelayDefaults.setSignalingURLOverride(nil, defaults: defaults))
        #expect(RelayDefaults.signalingBaseURL(defaults: defaults) == RelayDefaults.signalingURL)
    }

    @Test func recordRoomOverride() {
        let fp = String(repeating: "c", count: 64)
        var record = HostRecordV1(fp: fp, name: "Mac", editedAt: Date())
        #expect(RelayRoom.id(for: record) == RelayRoom.id(hostFingerprint: fp))
        record.relay = RelayConfig(room: String(repeating: "D", count: 64))
        #expect(RelayRoom.id(for: record) == String(repeating: "d", count: 64))
        record.relay = RelayConfig(room: "short")
        #expect(RelayRoom.id(for: record) == RelayRoom.id(hostFingerprint: fp), "a malformed override is ignored")
    }

    @Test func pathLabels() {
        #expect(RelayPathLabel.text(for: .directUDP) == "Direct · LAN")
        #expect(RelayPathLabel.text(for: .directUDP, directKind: .tailscale) == "Direct · Tailscale")
        #expect(RelayPathLabel.text(for: .directUDP, directHost: "100.101.102.103") == "Direct · Tailscale")
        #expect(RelayPathLabel.text(for: .directUDP, directHost: "mac.tail1234.ts.net") == "Direct · Tailscale")
        #expect(RelayPathLabel.text(for: .directUDP, directHost: "fd7a:115c:a1e0::1") == "Direct · Tailscale")
        #expect(RelayPathLabel.text(for: .directUDP, directHost: "192.168.1.20") == "Direct · LAN")
        #expect(RelayPathLabel.text(for: .directUDP, directHost: "100.200.1.1") == "Direct · LAN", "outside 100.64/10")
        let ice = PacketPathInfo(kind: .ice, isRemotePath: true)
        #expect(RelayPathLabel.text(for: ice) == "Internet · P2P")
        for (proto, label) in [(PacketPathInfo.RelayProtocol.udp, "UDP"), (.tcp, "TCP"), (.tls, "TLS 443"), (.dtls, "DTLS")] {
            let info = PacketPathInfo(kind: .ice, route: .relayed, relayProtocol: proto, isRemotePath: true)
            #expect(RelayPathLabel.text(for: info) == "Internet · Relayed (\(label))")
        }
        #expect(RelayPathLabel.text(for: PacketPathInfo(kind: .ice, route: .relayed, isRemotePath: true))
            == "Internet · Relayed")
        // Milestone 3's nearby links; a dialed address's kind never relabels them.
        let usb = PacketPathInfo(kind: .usb, isRemotePath: false)
        let p2p = PacketPathInfo(kind: .peerToPeer, isRemotePath: false)
        #expect(RelayPathLabel.text(for: usb) == "Direct · USB")
        #expect(RelayPathLabel.text(for: p2p) == "Direct · P2P Wi-Fi")
        #expect(RelayPathLabel.text(for: usb, directKind: .tailscale, directHost: "100.101.1.2") == "Direct · USB")
        #expect(RelayPathLabel.text(for: p2p, directKind: .tailscale) == "Direct · P2P Wi-Fi")
    }
}
