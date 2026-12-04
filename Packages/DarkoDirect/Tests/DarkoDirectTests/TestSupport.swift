// darko-display (MIT). Test doubles for DarkoDirect: locked boxes, polling, Glass Act identities (as
// DarkoRelayTests/TestSupport.swift makes them), and loopback Network.framework links.
@testable import DarkoDirect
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
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

/// A Glass Act identity, as the apps make them (PKCS#12, memory-only import).
func makeIdentity(_ name: String) throws -> (identity: SecIdentity, fingerprint: String) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("darko-direct-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let identity = try QUICIdentity.loadOrCreate(directory: dir, name: name, commonName: "darko-direct-test")
    return (identity, try QUICIdentity.fingerprint(of: identity))
}

/// A UDP `NWListener` on loopback; every connection it accepts goes to `onConnection` (unstarted).
final class LoopbackListener: @unchecked Sendable {
    let listener: NWListener
    let port: NWEndpoint.Port

    private init(listener: NWListener, port: NWEndpoint.Port) {
        self.listener = listener
        self.port = port
    }

    static func start(onConnection: @escaping @Sendable (NWConnection) -> Void) async throws -> LoopbackListener {
        let parameters = NWParameters.udp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = onConnection
        let ready = Locked(false)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.set(true) }
        }
        listener.start(queue: DispatchQueue(label: "test.loopback.listener"))
        let up = await eventually(5) { ready.get() && listener.port != nil }
        guard up, let port = listener.port else { throw LoopbackError.listenerNotReady }
        return LoopbackListener(listener: listener, port: port)
    }

    var endpoint: NWEndpoint { .hostPort(host: "127.0.0.1", port: port) }

    func cancel() { listener.cancel() }
}

enum LoopbackError: Error { case listenerNotReady }

/// lo0, as Network.framework reports it (a `LinkCandidate` pins its dial to an `NWInterface`).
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

/// The Viewer's end over loopback: `NWPacketTransport.dial` pinned to lo0 (unstarted).
func dialLoopback(_ listener: LoopbackListener, kind: PacketPathInfo.Kind = .usb,
                  maxPacket: Int = NWPacketTransport.defaultMaxPacket) async throws -> NWPacketTransport {
    guard let lo0 = await loopbackInterface() else { throw LoopbackError.listenerNotReady }
    let candidate = LinkCandidate(kind: kind, endpoint: listener.endpoint, interface: lo0, name: "loopback",
                                  listedSince: .now)
    return NWPacketTransport.dial(candidate, maxPacket: maxPacket)
}

/// A plain UDP sender to the listener (for datagrams `NWPacketTransport.send` would refuse).
func rawSender(to listener: LoopbackListener) async throws -> NWConnection {
    let parameters = NWParameters.udp
    parameters.requiredInterfaceType = .loopback
    let connection = NWConnection(to: listener.endpoint, using: parameters)
    let ready = Locked(false)
    connection.stateUpdateHandler = { state in
        if case .ready = state { ready.set(true) }
    }
    connection.start(queue: DispatchQueue(label: "test.raw.sender"))
    guard await eventually(5, { ready.get() }) else { throw LoopbackError.listenerNotReady }
    return connection
}

extension NWConnection {
    /// One datagram, waiting until Network.framework took it.
    func sendDatagram(_ data: Data) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            send(content: data, completion: .contentProcessed { _ in continuation.resume() })
        }
    }
}
