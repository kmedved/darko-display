// darko-display (MIT). The device's network, as the path selector needs it (transport blueprint §3.4): whether
// there is a usable network and which kinds of interface carry it. `NWPathMonitor` reports far more often than that
// changes (expensive/constrained flips, address churn), so updates are debounced 500 ms and only a change of
// `status` or of the set of interface kinds is reported.
public import Dispatch
import Foundation
public import Network

/// What the selector looks at in a network path.
public struct NetworkSnapshot: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case satisfied
        case unsatisfied
        case requiresConnection
    }

    public enum Interface: Hashable, Sendable {
        case wifi
        case wiredEthernet
        case cellular
        /// VPNs and tunnels (Tailscale's utun), bridges.
        case other
    }

    public var status: Status
    public var interfaces: Set<Interface>

    public init(status: Status, interfaces: Set<Interface>) {
        self.status = status
        self.interfaces = interfaces
    }

    public init(_ path: NWPath) {
        switch path.status {
        case .satisfied: status = .satisfied
        case .requiresConnection: status = .requiresConnection
        default: status = .unsatisfied
        }
        var kinds = Set<Interface>()
        for interface in path.availableInterfaces {
            switch interface.type {
            case .wifi: kinds.insert(.wifi)
            case .wiredEthernet: kinds.insert(.wiredEthernet)
            case .cellular: kinds.insert(.cellular)
            case .other: kinds.insert(.other)
            default: break // loopback
            }
        }
        interfaces = kinds
    }

    /// Wi-Fi or Ethernet: a LAN address may answer. Without one the selector skips LAN addresses.
    public var hasLocalNetwork: Bool { interfaces.contains(.wifi) || interfaces.contains(.wiredEthernet) }
}

/// Which updates are worth acting on: only a change of status or of interface kinds. Pure, for tests.
public struct PathChangeFilter: Sendable {
    public private(set) var last: NetworkSnapshot?

    public init(last: NetworkSnapshot? = nil) { self.last = last }

    /// True (and remembered) if `snapshot` differs from the last reported one in status or interface kinds.
    public mutating func shouldReport(_ snapshot: NetworkSnapshot) -> Bool {
        guard snapshot != last else { return false }
        last = snapshot
        return true
    }
}

/// `NWPathMonitor`, debounced and filtered.
public final class PathMonitor: @unchecked Sendable {
    public static let defaultDebounce: Duration = .milliseconds(500)

    /// The latest snapshot (unfiltered, undebounced); nil before the first update. Any thread.
    public var current: NetworkSnapshot? { state.withLock { $0.current } }

    private struct State {
        var current: NetworkSnapshot?
        var filter = PathChangeFilter()
        var pending: DispatchWorkItem?
        var onChange: (@Sendable (NetworkSnapshot) -> Void)?
        var started = false
    }

    private let monitor = NWPathMonitor()
    private let queue: DispatchQueue
    private let debounce: Duration
    private let state = LockedState(State())

    public init(debounce: Duration = PathMonitor.defaultDebounce,
                queue: DispatchQueue = DispatchQueue(label: "darko.relay.path")) {
        self.debounce = debounce
        self.queue = queue
    }

    deinit { monitor.cancel() }

    /// Starts monitoring. `onChange` fires on the monitor's queue: first with the initial path, then for each change
    /// of status or interface kinds that held for `debounce`.
    public func start(onChange: @escaping @Sendable (NetworkSnapshot) -> Void) {
        let first = state.withLock { s -> Bool in
            s.onChange = onChange
            defer { s.started = true }
            return !s.started
        }
        guard first else { return }
        monitor.pathUpdateHandler = { [weak self] path in self?.update(NetworkSnapshot(path)) }
        monitor.start(queue: queue)
    }

    public func cancel() {
        state.withLock {
            $0.pending?.cancel()
            $0.pending = nil
            $0.onChange = nil
        }
        monitor.cancel()
    }

    /// Monitor queue.
    private func update(_ snapshot: NetworkSnapshot) {
        let work = DispatchWorkItem { [weak self] in self?.settle(snapshot) }
        let isFirst = state.withLock { s -> Bool in
            let isFirst = s.current == nil
            s.current = snapshot
            s.pending?.cancel()
            s.pending = isFirst ? nil : work
            return isFirst
        }
        if isFirst {
            settle(snapshot) // the initial path isn't debounced
        } else {
            queue.asyncAfter(deadline: .now() + debounce.seconds, execute: work)
        }
    }

    private func settle(_ snapshot: NetworkSnapshot) {
        let hook: (@Sendable (NetworkSnapshot) -> Void)? = state.withLock { s in
            s.filter.shouldReport(snapshot) ? s.onChange : nil
        }
        hook?(snapshot)
    }
}
