// darko-display (MIT). One Pion ICE agent (Go/DarkoICE, `darko_ice.h`) as Glass Act's packet path (DESIGN §6.10,
// transport blueprint §3.4): QUIC runs over the agent's selected pair unchanged.
//
// Threading: DarkoICE calls back on Go-owned threads. Every callback here only hops (a dispatch `async`, or
// `add(data:)` on a user-data source) and returns, so `darko_ice_close`, which waits for callbacks in flight,
// can never deadlock, and it is never called from inside a callback. ICE negotiation events (`onLocalCandidate`,
// `onStateChange`) fire on `eventQueue`; the packet path's callbacks fire on the queue passed to `start(on:)`.
//
// The packet path's four callbacks live under `lock`: the owner sets them around `start(on:)` and `cancel()` clears
// them, from any thread, while the packet queue reads them. A setter releases the closure it replaces only after
// unlocking (it may hold the last reference to an owner whose deinit calls back in here).
//
// Hot path: the receive ring is drained in batches into 64 preallocated 1500-byte slots — no allocation, ARC
// traffic or locking per packet (the callbacks are read once per drain). `send` copies into DarkoICE's 128-slot
// drop-oldest transmit ring and never blocks.
import DarkoICEC
public import Dispatch
import Foundation
public import GlassActTransport
import os

public enum ICETransportError: Error, Equatable, Sendable {
    case createFailed(String)
    /// A `darko_ice_*` call failed (bad state, closed, unparseable input).
    case callFailed(String)
}

public final class ICEPacketTransport: PacketTransport, @unchecked Sendable {
    /// The viewer is CONTROLLING (QUIC client), the host CONTROLLED (QUIC server).
    public enum Role: Sendable {
        case controlling
        case controlled
    }

    /// `DARKO_ICE_NEW` … `DARKO_ICE_CLOSED`.
    public enum State: UInt32, Sendable {
        case new = 0, checking, connected, completed, disconnected, failed, closed

        public var isConnected: Bool { self == .connected || self == .completed }
    }

    /// What one agent gathers and how it checks.
    public struct Options: Sendable {
        public var role: Role
        /// The Worker's STUN/TURN servers; empty: host candidates only.
        public var iceServers: [ICEServer]
        /// The largest datagram (`darko_ice_config_t.max_packet`, ≥ 1200). QUIC is told the same.
        public var maxPacket: Int
        /// Relay candidates only (forced TURN).
        public var relayOnly: Bool
        /// Also gather on loopback (tests).
        public var includeLoopback: Bool
        /// No IPv6 candidates, no TURN over IPv6.
        public var ipv4Only: Bool
        /// 0 = DarkoICE's defaults: 200 ms, 5 s, 15 s and 2 s.
        public var checkIntervalMS: UInt32 = 0
        public var disconnectedTimeoutMS: UInt32 = 0
        public var failedTimeoutMS: UInt32 = 0
        public var keepaliveMS: UInt32 = 0
        #if DEBUG
        /// TESTS ONLY (`DARKO_ICE_FLAG_INSECURE_TURN_TLS`): skip certificate checks for `turns:` / DTLS TURN, for
        /// Go/DarkoICE/cmd/turnd's self-signed certificate. Doesn't exist in Release builds, so shipping code can't
        /// set it.
        public var insecureTurnTLS = false
        #endif

        public init(role: Role, iceServers: [ICEServer] = [], maxPacket: Int = ICEPacketTransport.defaultMaxPacket,
                    relayOnly: Bool = false, includeLoopback: Bool = false, ipv4Only: Bool = false) {
            self.role = role
            self.iceServers = iceServers
            self.maxPacket = maxPacket
            self.relayOnly = relayOnly
            self.includeLoopback = includeLoopback
            self.ipv4Only = ipv4Only
        }

        var flags: UInt32 {
            var f: UInt32 = 0
            if relayOnly { f |= UInt32(DARKO_ICE_FLAG_RELAY_ONLY) }
            if includeLoopback { f |= UInt32(DARKO_ICE_FLAG_LOOPBACK) }
            if ipv4Only { f |= UInt32(DARKO_ICE_FLAG_NO_IPV6) }
            #if DEBUG
            if insecureTurnTLS { f |= UInt32(DARKO_ICE_FLAG_INSECURE_TURN_TLS) }
            #endif
            return f
        }
    }

    /// The selected candidate pair (`darko_ice_path_t`).
    public struct SelectedPair: Equatable, Sendable {
        public var route: PacketPathInfo.Route
        public var relayProtocol: PacketPathInfo.RelayProtocol
        /// `DARKO_ICE_ROUTE_*` as DarkoICE reported it (host, srflx, prflx, relay).
        public var rawRoute: UInt32
        public var localIsIPv6: Bool
        /// Latest STUN round trip on the pair; 0 until measured.
        public var rttUS: UInt64
        public var localAddress: String
        public var remoteAddress: String

        public var pathInfo: PacketPathInfo {
            PacketPathInfo(kind: .ice, route: route, relayProtocol: relayProtocol, isRemotePath: true)
        }
    }

    /// 1200: QUIC's minimum, so a TURN ChannelData frame (+4) over IPv6 (+48) still fits a 1280-byte MTU.
    public static let defaultMaxPacket = 1200
    static let batchSlots = 64
    static let slotBytes = 1500
    /// How long a cancelled agent lingers before closing, so QUIC's last packets (CONNECTION_CLOSE) leave the
    /// transmit ring.
    static let closeLingerS = 0.1

    // MARK: PacketTransport

    public let maxPacket: Int
    public var pathInfo: PacketPathInfo { lock.withLock { pathInfoValue } }
    public var peerDescription: String { lock.withLock { peerDescriptionValue } }
    public var onPacket: ((_ bytes: UnsafeMutablePointer<UInt8>, _ count: Int, _ nowUS: UInt64) -> Void)? {
        get { lock.withLock { packetCallbacks.packet } }
        set { replacePacketCallbacks { $0.packet = newValue } }
    }
    public var onDrainComplete: ((_ nowUS: UInt64) -> Void)? {
        get { lock.withLock { packetCallbacks.drainComplete } }
        set { replacePacketCallbacks { $0.drainComplete = newValue } }
    }
    public var onPathChange: ((PacketPathInfo) -> Void)? {
        get { lock.withLock { packetCallbacks.pathChange } }
        set { replacePacketCallbacks { $0.pathChange = newValue } }
    }
    public var onFailure: ((_ reason: String) -> Void)? {
        get { lock.withLock { packetCallbacks.failure } }
        set { replacePacketCallbacks { $0.failure = newValue } }
    }

    // MARK: ICE negotiation (on `eventQueue`)

    /// A local candidate to trickle (`nil`: gathering is done — send end-of-candidates).
    public var onLocalCandidate: ((String?) -> Void)?
    public var onStateChange: ((State) -> Void)?
    public let role: Role
    /// Where `onLocalCandidate` and `onStateChange` fire.
    public let eventQueue: DispatchQueue

    public var state: State { lock.withLock { stateValue } }
    public var isCancelled: Bool { lock.withLock { cancelled } }

    /// Fires once, on `eventQueue`, when `cancel()` runs (whoever calls it): `ICESession` ends its relay session
    /// (`bye`) there. Internal: the session's hook, not an app callback.
    var onCancel: (@Sendable () -> Void)? {
        get { lock.withLock { onCancelValue } }
        set { lock.withLock { onCancelValue = newValue } }
    }
    private var onCancelValue: (@Sendable () -> Void)?

    private let handle: darko_ice_t
    private let bridge: Bridge
    private let rxBuffer: UnsafeMutablePointer<UInt8>
    private let rxLengths: UnsafeMutablePointer<UInt16>
    private let closed = DispatchGroup()

    /// The `PacketTransport` callbacks (under `lock`).
    private struct PacketCallbacks {
        var packet: ((_ bytes: UnsafeMutablePointer<UInt8>, _ count: Int, _ nowUS: UInt64) -> Void)?
        var drainComplete: ((_ nowUS: UInt64) -> Void)?
        var pathChange: ((PacketPathInfo) -> Void)?
        var failure: ((_ reason: String) -> Void)?
    }

    private let lock = NSLock()
    private var packetCallbacks = PacketCallbacks()
    /// `cancelled`, readable per packet for the cost of an unfair lock: a cancel from inside `onPacket` stops the
    /// rest of that batch.
    private let cancelFlag = OSAllocatedUnfairLock(initialState: false)
    private var pathInfoValue = PacketPathInfo(kind: .ice, route: .direct, relayProtocol: .none, isRemotePath: true)
    private var peerDescriptionValue = "ice"
    private var selected: SelectedPair?
    private var stateValue = State.new
    private var packetQueue: DispatchQueue?
    private var cancelled = false
    private var failureBeforeStart: String?
    /// `packetQueue` only: datagrams `darko_ice_send` refused (over `maxPacket`, or closed).
    private(set) var refusedSends = 0

    public init(options: Options, eventQueue: DispatchQueue = DispatchQueue(label: "darko.ice.events")) throws {
        let bridge = Bridge(eventQueue: eventQueue)
        let context = Unmanaged.passRetained(bridge) // released only after darko_ice_close returns
        var config = darko_ice_config_t()
        config.role = UInt32(options.role == .controlling ? DARKO_ICE_CONTROLLING : DARKO_ICE_CONTROLLED)
        config.max_packet = UInt32(clamping: options.maxPacket)
        config.flags = options.flags
        config.check_interval_ms = options.checkIntervalMS
        config.disconnected_timeout_ms = options.disconnectedTimeoutMS
        config.failed_timeout_ms = options.failedTimeoutMS
        config.keepalive_ms = options.keepaliveMS
        let callbacks = Bridge.callbacks(context: context.toOpaque())
        var error = [CChar](repeating: 0, count: 256)
        let json = ICEServer.json(options.iceServers)
        let h = json.withCString { servers -> darko_ice_t in
            config.ice_servers_json = servers
            return darko_ice_new(&config, callbacks, &error, error.count)
        }
        guard h != 0 else {
            context.release()
            let reason = error.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            throw ICETransportError.createFailed(reason)
        }
        handle = h
        self.bridge = bridge
        self.role = options.role
        self.eventQueue = eventQueue
        maxPacket = options.maxPacket
        rxBuffer = .allocate(capacity: Self.batchSlots * Self.slotBytes)
        rxLengths = .allocate(capacity: Self.batchSlots)
        closed.enter()
        bridge.owner = self // before any call that can start callbacks
    }

    deinit {
        if !cancelled {
            bridge.uninstall()
            Self.close(handle: handle, bridge: bridge, group: closed, linger: 0)
        }
        rxBuffer.deallocate()
        rxLengths.deallocate()
    }

    // MARK: - Negotiation

    /// This agent's ICE username fragment and password (send them as `cred`).
    public func localCredentials() throws -> (ufrag: String, pwd: String) {
        var ufrag = [CChar](repeating: 0, count: 256)
        var pwd = [CChar](repeating: 0, count: 256)
        guard darko_ice_local_credentials(handle, &ufrag, ufrag.count, &pwd, pwd.count) == 0 else {
            throw ICETransportError.callFailed("local credentials")
        }
        return (Self.string(ufrag), Self.string(pwd))
    }

    /// Starts gathering; candidates arrive through `onLocalCandidate`.
    public func gather() throws {
        guard darko_ice_gather(handle) == 0 else { throw ICETransportError.callFailed("gather") }
    }

    /// One remote candidate; nil is end-of-candidates.
    public func addRemoteCandidate(_ candidate: String?) throws {
        let result: Int32
        if let candidate, !candidate.isEmpty {
            result = candidate.withCString { darko_ice_add_remote_candidate(handle, $0, strlen($0)) }
        } else {
            result = darko_ice_add_remote_candidate(handle, nil, 0)
        }
        guard result == 0 else { throw ICETransportError.callFailed("remote candidate") }
    }

    /// Starts connectivity checks against the peer's credentials (Dial when controlling, Accept when controlled).
    public func connect(remoteUfrag: String, remotePwd: String) throws {
        let result = remoteUfrag.withCString { u in remotePwd.withCString { p in darko_ice_connect(handle, u, p) } }
        guard result == 0 else { throw ICETransportError.callFailed("connect") }
    }

    /// ICE restart in place (new credentials, candidates dropped; the datagram path survives): then read
    /// `localCredentials()`, `gather()`, and `connect` with the peer's new credentials. Empty `iceServers` keeps them.
    public func restart(iceServers: [ICEServer] = []) throws {
        let json = ICEServer.json(iceServers)
        let result = json.withCString { darko_ice_restart(handle, json.isEmpty ? nil : $0) }
        guard result == 0 else { throw ICETransportError.callFailed("restart") }
    }

    /// The selected pair now, if any (queried from DarkoICE).
    public var selectedPair: SelectedPair? {
        var path = darko_ice_path_t()
        guard darko_ice_selected_path(handle, &path) == 0 else { return lock.withLock { selected } }
        return Self.pair(from: path)
    }

    // MARK: - PacketTransport

    public func start(on queue: DispatchQueue) {
        let (proceed, failure): (Bool, String?) = lock.withLock {
            guard !cancelled, packetQueue == nil else { return (false, nil) }
            packetQueue = queue
            return (true, failureBeforeStart)
        }
        guard proceed else { return }
        let source = DispatchSource.makeUserDataAddSource(queue: queue)
        source.setEventHandler { [weak self] in self?.drain() }
        bridge.install(source)
        source.activate()
        source.add(data: 1) // drain whatever arrived before start; a drain that finds nothing re-arms on_readable
        if let failure {
            queue.async { [weak self] in
                guard let self, !self.isCancelled else { return }
                self.onFailure?(failure)
            }
        }
    }

    public func send(_ bytes: UnsafePointer<UInt8>, count: Int) {
        if darko_ice_send(handle, bytes, count) != 0 { refusedSends &+= 1 }
    }

    /// Stops the path: nothing fires after it (packet callbacks are released on the packet queue). The agent closes
    /// on a background thread shortly after (`closeLingerS`), and the Go context is released once it has.
    public func cancel() {
        let (first, queue, hook): (Bool, DispatchQueue?, (@Sendable () -> Void)?) = lock.withLock {
            guard !cancelled else { return (false, nil, nil) }
            cancelled = true
            cancelFlag.withLock { $0 = true }
            defer { onCancelValue = nil }
            return (true, packetQueue, onCancelValue)
        }
        guard first else { return }
        bridge.uninstall()
        if let queue {
            queue.async { [self] in releasePacketCallbacks() }
        } else {
            releasePacketCallbacks()
        }
        eventQueue.async { [self] in
            onLocalCandidate = nil
            onStateChange = nil
            hook?()
        }
        Self.close(handle: handle, bridge: bridge, group: closed, linger: Self.closeLingerS)
    }

    /// Tests: blocks until `darko_ice_close` has returned (after `cancel()`).
    func waitUntilClosed(timeout: Double) -> Bool {
        closed.wait(timeout: .now() + timeout) == .success
    }

    private func releasePacketCallbacks() {
        replacePacketCallbacks { $0 = PacketCallbacks() }
    }

    /// Changes the callbacks under `lock`; the closures replaced are released only once it is unlocked.
    private func replacePacketCallbacks(_ change: (inout PacketCallbacks) -> Void) {
        _ = lock.withLock { () -> PacketCallbacks in
            let replaced = packetCallbacks
            change(&packetCallbacks)
            return replaced
        }
    }

    private static func close(handle: darko_ice_t, bridge: Bridge, group: DispatchGroup, linger: Double) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + linger) {
            darko_ice_close(handle) // no callback runs after this returns
            Unmanaged.passUnretained(bridge).release()
            group.leave()
        }
    }

    // MARK: - Receive (packet queue)

    /// Moves every queued datagram to `onPacket`, one batch of up to 64 at a time, until the ring is empty (which
    /// re-arms `on_readable`).
    private func drain() {
        // Read once per drain, not per packet. A cancel mid-drain is caught by `cancelFlag`: nothing fires after it.
        let callbacks = lock.withLock { packetCallbacks }
        while !cancelFlag.withLock({ $0 }) {
            let n = darko_ice_recv_batch(handle, rxBuffer, Self.batchSlots * Self.slotBytes, rxLengths, Self.batchSlots)
            if n == 0 { return }
            let nowUS = MonotonicClock.nowUS
            var offset = 0
            for i in 0..<n {
                guard !cancelFlag.withLock({ $0 }) else { return } // cancelled from inside onPacket
                let count = Int(rxLengths[i])
                callbacks.packet?(rxBuffer + offset, count, nowUS)
                offset += count
            }
            guard !cancelFlag.withLock({ $0 }) else { return } // cancelled from inside the batch's last onPacket
            callbacks.drainComplete?(nowUS)
        }
    }

    // MARK: - Events (eventQueue)

    fileprivate func handleState(_ raw: UInt32) {
        guard let state = State(rawValue: raw) else { return }
        lock.withLock { stateValue = state }
        if state.isConnected, let pair = selectedPair { handleSelectedPair(pair) }
        onStateChange?(state)
        if state == .failed || state == .closed { deliverFailure("ICE \(state)") }
    }

    fileprivate func handleSelectedPair(_ pair: SelectedPair) {
        let (queue, changed): (DispatchQueue?, Bool) = lock.withLock {
            let changed = selected != pair
            selected = pair
            pathInfoValue = pair.pathInfo
            peerDescriptionValue = pair.remoteAddress.isEmpty ? "ice" : pair.remoteAddress
            return (cancelled ? nil : packetQueue, changed)
        }
        guard changed, let queue else { return }
        let info = pair.pathInfo
        queue.async { [weak self] in
            guard let self, !self.isCancelled else { return }
            self.onPathChange?(info)
        }
    }

    fileprivate func handleLocalCandidate(_ candidate: String?) {
        onLocalCandidate?(candidate)
    }

    private func deliverFailure(_ reason: String) {
        let queue: DispatchQueue? = lock.withLock {
            guard !cancelled else { return nil }
            if packetQueue == nil, failureBeforeStart == nil { failureBeforeStart = reason }
            return packetQueue
        }
        queue?.async { [weak self] in
            guard let self, !self.isCancelled else { return }
            self.onFailure?(reason)
        }
    }

    // MARK: - C helpers

    fileprivate static func pair(from path: darko_ice_path_t) -> SelectedPair {
        let route: PacketPathInfo.Route = path.route == UInt32(DARKO_ICE_ROUTE_RELAY) ? .relayed : .direct
        let relay: PacketPathInfo.RelayProtocol
        switch Int(path.relay_protocol) {
        case Int(DARKO_ICE_RELAY_UDP): relay = .udp
        case Int(DARKO_ICE_RELAY_TCP): relay = .tcp
        case Int(DARKO_ICE_RELAY_TLS): relay = .tls
        case Int(DARKO_ICE_RELAY_DTLS): relay = .dtls
        default: relay = .none
        }
        return SelectedPair(route: route, relayProtocol: relay, rawRoute: path.route, localIsIPv6: path.local_is_ipv6 != 0,
                            rttUS: path.rtt_us, localAddress: tupleString(path.local_addr),
                            remoteAddress: tupleString(path.remote_addr))
    }

    private static func string(_ buffer: [CChar]) -> String {
        buffer.withUnsafeBufferPointer { raw in
            String(decoding: raw.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
    }

    private static func tupleString<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self) }
    }
}

/// The C callbacks' context: retained for the agent's whole life (until `darko_ice_close` returns), so a callback
/// never sees a freed context. It holds the transport weakly and only hops.
private final class Bridge: @unchecked Sendable {
    weak var owner: ICEPacketTransport?
    let eventQueue: DispatchQueue
    private let lock = NSLock()
    private var source: (any DispatchSourceUserDataAdd)?
    private var uninstalled = false

    init(eventQueue: DispatchQueue) {
        self.eventQueue = eventQueue
    }

    func install(_ source: any DispatchSourceUserDataAdd) {
        lock.withLock {
            guard !uninstalled else { return }
            self.source = source
        }
    }

    func uninstall() {
        let source: (any DispatchSourceUserDataAdd)? = lock.withLock {
            uninstalled = true
            defer { self.source = nil }
            return self.source
        }
        source?.cancel()
    }

    /// Go thread: the receive ring went non-empty. Before `start`, nothing: `start` drains once anyway.
    func readable() {
        lock.withLock { source?.add(data: 1) }
    }

    func state(_ raw: UInt32) {
        eventQueue.async { [weak owner] in owner?.handleState(raw) }
    }

    func localCandidate(_ candidate: String?) {
        eventQueue.async { [weak owner] in owner?.handleLocalCandidate(candidate) }
    }

    func selectedPath(_ pair: ICEPacketTransport.SelectedPair) {
        eventQueue.async { [weak owner] in owner?.handleSelectedPair(pair) }
    }

    static func callbacks(context: UnsafeMutableRawPointer) -> darko_ice_callbacks_t {
        var cb = darko_ice_callbacks_t()
        cb.ctx = context
        cb.on_local_candidate = { ctx, cand, len in
            guard let ctx else { return }
            let text = (len == 0 || cand == nil) ? nil : String(cString: cand!)
            Unmanaged<Bridge>.fromOpaque(ctx).takeUnretainedValue().localCandidate(text)
        }
        cb.on_state = { ctx, state in
            guard let ctx else { return }
            Unmanaged<Bridge>.fromOpaque(ctx).takeUnretainedValue().state(state)
        }
        cb.on_selected_path = { ctx, path in
            guard let ctx, let path else { return }
            let pair = ICEPacketTransport.pair(from: path.pointee) // copied: `path` is valid only during the call
            Unmanaged<Bridge>.fromOpaque(ctx).takeUnretainedValue().selectedPath(pair)
        }
        cb.on_readable = { ctx in
            guard let ctx else { return }
            Unmanaged<Bridge>.fromOpaque(ctx).takeUnretainedValue().readable()
        }
        return cb
    }
}
