// darko-display (MIT). The device's usable routes, in Network.framework's preference order.
import Dispatch
public import Network

public struct NetworkSnapshot: Equatable, Sendable {
    public struct Interface: Equatable, Sendable {
        public let type: NWInterface.InterfaceType
        public let name: String

        public init(_ type: NWInterface.InterfaceType, name: String) {
            self.type = type
            self.name = name
        }
    }

    public var status: NWPath.Status
    public var availableInterfaces: [Interface]
    public var gateways: Set<NWEndpoint>

    public init(status: NWPath.Status, availableInterfaces: [Interface], gateways: Set<NWEndpoint> = []) {
        self.status = status
        self.availableInterfaces = availableInterfaces
        self.gateways = gateways
    }

    init(_ path: NWPath) {
        self.init(status: path.status,
                  availableInterfaces: path.availableInterfaces.filter { $0.type != .loopback }.map {
                      Interface($0.type, name: $0.name)
                  }, gateways: Set(path.gateways))
    }

    /// Wi-Fi or Ethernet: a LAN address may answer.
    public var hasLocalNetwork: Bool { availableInterfaces.contains { $0.type == .wifi || $0.type == .wiredEthernet } }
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
        let previous = state.withLock { s -> NetworkSnapshot? in
            defer { s.current = snapshot }
            return s.current
        }
        guard previous != snapshot else { return }
        // Report loss even if the new route comes up before the debounce ends.
        if previous == nil || snapshot.status != .satisfied {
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
