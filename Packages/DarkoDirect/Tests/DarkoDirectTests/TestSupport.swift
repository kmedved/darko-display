// darko-display (MIT). Loopback Network.framework links.
@testable import DarkoDirect
import DarkoTestSupport
import Foundation
import GlassActTransport
import Network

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
