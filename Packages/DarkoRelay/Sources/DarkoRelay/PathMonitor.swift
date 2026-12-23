// darko-display (MIT). The device's network, as the path race needs it: whether there is a usable one, and which kinds
// of interface carry it. `NWPathMonitor` reports far more often than that changes (expensive and constrained flips,
// address churn).
import Dispatch
public import Network

public struct NetworkSnapshot: Equatable, Sendable {
    public var status: NWPath.Status
    /// `.other`: VPNs and tunnels (Tailscale's utun), bridges. Never `.loopback`.
    public var interfaces: Set<NWInterface.InterfaceType>

    public init(status: NWPath.Status, interfaces: Set<NWInterface.InterfaceType>) {
        self.status = status
        self.interfaces = interfaces
    }

    init(_ path: NWPath) {
        self.init(status: path.status, interfaces: Set(path.availableInterfaces.map(\.type)).subtracting([.loopback]))
    }

    /// Wi-Fi or Ethernet: a LAN address may answer.
    public var hasLocalNetwork: Bool { interfaces.contains(.wifi) || interfaces.contains(.wiredEthernet) }
}

public final class PathMonitor: @unchecked Sendable {
    private struct State {
        var current: NetworkSnapshot?
        var reported: NetworkSnapshot?
        var onChange: (@Sendable (NetworkSnapshot) -> Void)?
    }

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "darko.relay.path")
    private let state = LockedState(State())

    public init() {}

    deinit { monitor.cancel() }

    /// The latest snapshot, settled or not; nil before the first update. Any thread.
    public var current: NetworkSnapshot? { state.withLock { $0.current } }

    /// Starts monitoring, once. `onChange` fires on the monitor's queue: at once with the first snapshot, then with
    /// each different one still current 500 ms later.
    public func start(onChange: @escaping @Sendable (NetworkSnapshot) -> Void) {
        state.withLock { $0.onChange = onChange }
        monitor.pathUpdateHandler = { [weak self] path in self?.update(NetworkSnapshot(path)) }
        monitor.start(queue: queue)
    }

    public func cancel() {
        state.withLock { $0.onChange = nil }
        monitor.cancel()
    }

    private func update(_ snapshot: NetworkSnapshot) {
        let isFirst = state.withLock { s -> Bool in
            defer { s.current = snapshot }
            return s.current == nil
        }
        if isFirst {
            report(snapshot)
        } else {
            queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.report(snapshot) }
        }
    }

    private func report(_ snapshot: NetworkSnapshot) {
        let hook = state.withLock { s -> (@Sendable (NetworkSnapshot) -> Void)? in
            guard s.current == snapshot, s.reported != snapshot else { return nil }
            s.reported = snapshot
            return s.onChange
        }
        hook?(snapshot)
    }
}
