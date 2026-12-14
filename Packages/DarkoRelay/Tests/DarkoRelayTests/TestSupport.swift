// darko-display (MIT). Test doubles: an in-memory signaling pipe and a fake relay room that speaks the Worker's
// protocol (Server/SignalingWorker src/core.ts) closely enough for full ICESession / RelayHost / QUIC runs with no
// network: challenge → signed hello (verified with CryptoKit) → ready / welcome + incoming, `allow` versions,
// `sig` forwarding, `bye` / close → `peer-gone`, and the runtime's "ping" → "pong".
import CryptoKit
import DarkoRelay
import Foundation
import GlassActTransport
import Network
import Security

/// A value behind a lock, for counters and boxes shared with callback queues.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.withLock { value } }
    func set(_ newValue: Value) { lock.withLock { value = newValue } }
    func mutate<R>(_ body: (inout Value) -> R) -> R { lock.withLock { body(&value) } }
}

/// Polls `condition` (on the caller's actor) until it holds or `seconds` pass.
func eventually(_ seconds: Double = 10, isolation: isolated (any Actor)? = #isolation,
                _ condition: () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}

/// FIFO of text frames with a close.
actor Mailbox {
    private var queue: [String] = []
    private var waiter: CheckedContinuation<String?, Never>?
    private var closed = false

    func put(_ text: String) {
        guard !closed else { return }
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: text)
        } else {
            queue.append(text)
        }
    }

    /// The next frame; nil once closed and drained.
    func take() async -> String? {
        if !queue.isEmpty { return queue.removeFirst() }
        if closed { return nil }
        return await withCheckedContinuation { waiter = $0 }
    }

    func close() {
        closed = true
        waiter?.resume(returning: nil)
        waiter = nil
    }
}

/// One end of an in-memory WebSocket.
final class MemorySocket: SignalingTransport, @unchecked Sendable {
    let inbox = Mailbox()
    private let state = Locked<(peer: MemorySocket?, closed: Bool)>((nil, false))

    static func pair() -> (client: MemorySocket, server: MemorySocket) {
        let a = MemorySocket(), b = MemorySocket()
        a.state.mutate { $0.peer = b }
        b.state.mutate { $0.peer = a }
        return (a, b)
    }

    func send(_ text: String) async throws {
        let (peer, closed) = state.get()
        guard !closed, let peer else { throw SignalingTransportError.closed(code: 1006, reason: nil) }
        await peer.inbox.put(text)
    }

    func receive() async throws -> String {
        guard let text = await inbox.take() else { throw SignalingTransportError.closed(code: 1001, reason: "going away") }
        return text
    }

    func close() {
        let peer: MemorySocket? = state.mutate { s in
            guard !s.closed else { return nil }
            s.closed = true
            defer { s.peer = nil }
            return s.peer
        }
        Task {
            await inbox.close()
            await peer?.closeFromPeer()
        }
    }

    private func closeFromPeer() async {
        state.mutate { $0.closed = true; $0.peer = nil }
        await inbox.close()
    }
}

/// What one side put on the wire, in order: each frame as it was handed to the socket, then the socket's close.
enum WireEntry: Equatable, Sendable {
    case sent(String)
    case closed
}

/// A client-side socket that logs its frames and its close, optionally holding every send back first (a slow
/// network, so an outbox backs up). A frame sent after the close is refused, as a WebSocket refuses it.
final class RecordingSocket: SignalingTransport, @unchecked Sendable {
    private let inner: any SignalingTransport
    private let sendDelay: Duration
    private let state = Locked<(log: [WireEntry], closed: Bool)>(([], false))

    init(_ inner: any SignalingTransport, sendDelay: Duration) {
        self.inner = inner
        self.sendDelay = sendDelay
    }

    var log: [WireEntry] { state.get().log }
    var isClosed: Bool { state.get().closed }

    func send(_ text: String) async throws {
        if sendDelay > .zero { try? await Task.sleep(for: sendDelay) }
        let open = state.mutate { s -> Bool in
            guard !s.closed else { return false }
            s.log.append(.sent(text))
            return true
        }
        guard open else { throw SignalingTransportError.closed(code: 1006, reason: nil) }
        try await inner.send(text)
    }

    func receive() async throws -> String { try await inner.receive() }

    func close() {
        state.mutate { s in
            guard !s.closed else { return }
            s.closed = true
            s.log.append(.closed)
        }
        inner.close()
    }
}

/// Wraps a connector so every socket it opens is a `RecordingSocket`.
final class WireRecorder: Sendable {
    let sendDelay: Duration
    private let opened = Locked<[RecordingSocket]>([])

    init(sendDelay: Duration = .zero) {
        self.sendDelay = sendDelay
    }

    func connector(_ inner: @escaping SignalingConnector) -> SignalingConnector {
        { [self] url in
            let socket = RecordingSocket(try await inner(url), sendDelay: sendDelay)
            opened.mutate { $0.append(socket) }
            return socket
        }
    }

    var sockets: [RecordingSocket] { opened.get() }
    /// At least one socket opened, and every one is closed.
    var allClosed: Bool { !sockets.isEmpty && sockets.allSatisfy(\.isClosed) }

    /// `message` went out on a socket that was closed only after it.
    func sentBeforeClose(_ message: SignalingMessage) -> Bool {
        sockets.contains { socket in
            let log = socket.log
            guard let sent = log.firstIndex(where: { entry in
                guard case .sent(let text) = entry else { return false }
                return (try? SignalingMessage.decode(text)) == message
            }), let closed = log.firstIndex(of: .closed) else { return false }
            return sent < closed
        }
    }
}

/// The Worker's room protocol, in memory.
actor FakeRelayRoom {
    struct Conn {
        let socket: MemorySocket
        let room: String
        var nonce: String?
        var role: RelayRole?
        var fp: String?
        var sid: String?
    }

    /// TURN servers each side's "mint" hands out (empty: host candidates only).
    var viewerICE: [ICEServer]
    var hostICE: [ICEServer]

    private var nextID = 0
    private var conns: [Int: Conn] = [:]
    private var sessions: [String: (viewer: Int, host: Int)] = [:]
    private(set) var allowVersion: Int64 = 0
    private(set) var allowList: [String] = []
    private(set) var byes: [String] = []
    private(set) var pings = 0
    private(set) var hellos: [RelayRole] = []
    private(set) var welcomed: [String] = []
    private(set) var badSignatures = 0
    /// While set, an `allow` is stored at once but its `allow-ok` waits for `releaseAllowAcks()`: the Worker still
    /// tearing down the dropped viewers' sessions and TURN credentials.
    private(set) var holdsAllowAcks = false
    private var heldAllowAcks: [(id: Int, v: Int64)] = []

    init(viewerICE: [ICEServer] = [], hostICE: [ICEServer] = []) {
        self.viewerICE = viewerICE
        self.hostICE = hostICE
    }

    nonisolated var connector: SignalingConnector {
        { [self] url in await self.accept(url) }
    }

    var hostOnline: Bool { conns.values.contains { $0.role == .host } }
    var liveSessions: Int { sessions.count }

    func holdAllowAcks() { holdsAllowAcks = true }

    /// Sends every held `allow-ok` (to sockets still open) and stops holding.
    func releaseAllowAcks() async {
        holdsAllowAcks = false
        let held = heldAllowAcks
        heldAllowAcks = []
        for ack in held { await send(ack.id, .allowOK(v: ack.v)) }
    }

    /// Every socket closes at once (Cloudflare recycling sockets, 1001).
    func dropAll() {
        for conn in conns.values { conn.socket.close() }
    }

    private func accept(_ url: URL) async -> any SignalingTransport {
        let parts = url.pathComponents // ["/", "v1", "rooms", room, "ws"]
        let room = parts.count >= 5 ? parts[parts.count - 2] : ""
        let (client, server) = MemorySocket.pair()
        nextID += 1
        let id = nextID
        let nonce = Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        conns[id] = Conn(socket: server, room: room, nonce: nonce)
        try? await server.send(SignalingMessage.challenge(nonce: nonce, exp: nowMS() + 30_000).encoded())
        Task {
            while let text = try? await server.receive() { await self.onText(id, text) }
            await self.onClose(id)
        }
        return client
    }

    private func send(_ id: Int, _ message: SignalingMessage) async {
        guard let conn = conns[id], let text = try? message.encoded() else { return }
        try? await conn.socket.send(text)
    }

    private func onText(_ id: Int, _ text: String) async {
        guard var conn = conns[id] else { return }
        if text == "ping" {
            pings += 1
            try? await conn.socket.send("pong")
            return
        }
        guard let message = try? SignalingMessage.decode(text) else { return fail(id) }
        switch message {
        case .hello(let hello):
            guard conn.role == nil else { return fail(id) }
            let expected = conn.nonce
            conn.nonce = nil
            conns[id] = conn
            guard hello.nonce == expected,
                  let pub = Data(base64Encoded: hello.pub), let der = Data(base64Encoded: hello.sig),
                  let key = try? P256.Signing.PublicKey(x963Representation: pub),
                  let signature = try? P256.Signing.ECDSASignature(derRepresentation: der),
                  key.isValidSignature(signature, for: RelayAuthMessage.payload(role: hello.role, room: conn.room,
                                                                                nonce: hello.nonce,
                                                                                timestampMS: hello.ts))
            else {
                badSignatures += 1
                return fail(id)
            }
            hellos.append(hello.role)
            let fp = QUICIdentity.fingerprint(p256PublicKey: pub)
            conn.fp = fp
            if hello.role == .host {
                guard RelayRoom.id(hostFingerprint: fp) == conn.room else { return fail(id) }
                for (other, c) in conns where c.role == .host && other != id {
                    await send(other, .error(code: "replaced"))
                    c.socket.close()
                }
                conn.role = .host
                conns[id] = conn
                await send(id, .ready(v: allowVersion))
            } else {
                conn.role = .viewer
                guard let host = conns.first(where: { $0.value.role == .host })?.key else {
                    conns[id] = conn
                    await send(id, .hostOffline)
                    return conn.socket.close()
                }
                guard allowList.contains(fp) else {
                    conns[id] = conn
                    await send(id, .error(code: "not-allowed"))
                    return conn.socket.close()
                }
                let sid = (0..<12).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
                conn.sid = sid
                conns[id] = conn
                sessions[sid] = (id, host)
                welcomed.append(sid)
                await send(id, .welcome(sid: sid, ice: viewerICE))
                await send(host, .incoming(sid: sid, viewerFp: fp, dev: hello.dev, ice: hostICE))
            }
        case .allow(let v, let fps):
            guard conn.role == .host else { return fail(id) }
            if v <= allowVersion {
                await send(id, .error(code: SignalingMessage.allowRollbackCode, v: allowVersion))
            } else {
                allowVersion = v
                allowList = fps
                if holdsAllowAcks {
                    heldAllowAcks.append((id, v))
                } else {
                    await send(id, .allowOK(v: v))
                }
            }
        case .sig(let sid, _, _):
            guard let s = sessions[sid], s.viewer == id || s.host == id else {
                return await send(id, .error(code: "unknown-session", sid: sid))
            }
            await send(s.viewer == id ? s.host : s.viewer, message)
        case .bye(let sid):
            guard let s = sessions[sid], s.viewer == id || s.host == id else {
                return await send(id, .error(code: "unknown-session", sid: sid))
            }
            byes.append(sid)
            sessions[sid] = nil
            await send(s.viewer == id ? s.host : s.viewer, .peerGone(sid: sid))
            conns[s.viewer]?.socket.close()
        default:
            await send(id, .error(code: "unknown-type"))
        }
    }

    private func fail(_ id: Int) {
        conns[id]?.socket.close()
    }

    private func onClose(_ id: Int) async {
        guard conns.removeValue(forKey: id) != nil else { return }
        for (sid, s) in sessions where s.viewer == id || s.host == id {
            sessions[sid] = nil
            let survivor = s.viewer == id ? s.host : s.viewer
            await send(survivor, .peerGone(sid: sid))
            if survivor == s.viewer { conns[survivor]?.socket.close() }
        }
    }

    private func nowMS() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
}

/// A Glass Act identity, as the apps make them (PKCS#12, memory-only import).
func makeIdentity(_ name: String) throws -> (identity: SecIdentity, fingerprint: String) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("darko-relay-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let identity = try QUICIdentity.loadOrCreate(directory: dir, name: name, commonName: "darko-relay-test")
    return (identity, try QUICIdentity.fingerprint(of: identity))
}

/// The repository root (…/Packages/DarkoRelay/Tests/DarkoRelayTests/<file> → five components up).
let repositoryRoot: URL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()

/// lo0, as Network.framework reports it: a `LinkCandidate` pins its dial to an `NWInterface`, which has no public
/// initializer.
func loopbackInterface() async -> NWInterface? {
    let monitor = NWPathMonitor(requiredInterfaceType: .loopback)
    let pending = Locked<CheckedContinuation<NWInterface?, Never>?>(nil)
    return await withCheckedContinuation { continuation in
        pending.set(continuation)
        monitor.pathUpdateHandler = { path in
            guard let continuation = pending.mutate({ c in defer { c = nil }; return c }) else { return }
            monitor.cancel()
            continuation.resume(returning: path.availableInterfaces.first { $0.type == .loopback })
        }
        monitor.start(queue: DispatchQueue(label: "test.loopback.monitor"))
    }
}
