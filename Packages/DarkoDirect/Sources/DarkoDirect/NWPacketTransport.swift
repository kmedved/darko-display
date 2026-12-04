// darko-display (MIT). A Network.framework UDP connection as Glass Act's packet path (DESIGN §6.10, M3 blueprint
// §3.2): QUIC runs over it unchanged. One class carries the Viewer's USB dial (pinned to the wired interface), the
// Viewer's Direct Wireless dial (pinned to awdl0/llw0, peer-to-peer allowed) and the Host's accepted Direct Wireless
// connections. BSD sockets can't opt into AWDL with public API; Network.framework can.
//
// Threading: everything runs on the queue passed to `start(on:)` (the connection is started there, so its receive,
// send and state completions fire there). The callbacks live behind a lock so `cancel()` clears them at once from
// any thread; one lock round per packet.
//
// Receive: one preallocated 2 KB slot (rust decrypts in place, so it needs a mutable pointer). The completions are
// serialized on the queue, so re-arming before `onPacket` never lets a second datagram overwrite the slot mid-call.
// Network.framework's `Data` is the one allocation per packet, acceptable outside glassact's hot-path rule (measure:
// blueprint §6.4).
//
// Send: never blocks. Before `.ready`, up to 8 packets wait (QUIC's Initials) and go out on `.ready`; after it, past
// 512 sends in flight the packet is dropped and counted (QUIC's loss recovery repairs what matters).
public import Dispatch
import Foundation
public import GlassActTransport
public import Network
import os

public final class NWPacketTransport: PacketTransport, @unchecked Sendable {
    /// 1232, Glass Act's direct default: awdl0, llw0 and the NCM link all have MTU 1500 (1452 bytes of IPv6 UDP
    /// payload), and nothing wraps these packets (no TURN), so 1200 isn't needed.
    public static let defaultMaxPacket = 1232
    /// The receive slot (≥ `RustQUICConnection.txBufferSize`); larger datagrams are dropped.
    public static let slotBytes = 2048
    /// About 630 KB in flight; past it a send is dropped, never queued.
    public static let maxInFlightSends = 512
    /// Packets sent before `.ready` (the Initials), flushed on `.ready`.
    public static let preReadySlots = 8
    /// How long the link may be `.waiting` or not viable before the path fails (a pulled cable, out of range).
    public static let linkLossGraceS = 1.0
    /// How long a started connection may take to become `.ready`.
    public static let readyTimeoutS = 2.5
    /// How long a cancelled connection lingers before `NWConnection.cancel()`, so QUIC's CONNECTION_CLOSE leaves
    /// (as `ICEPacketTransport.closeLingerS`).
    public static let closeLingerS = 0.1

    /// Counters, for tests and diagnostics.
    public struct Stats: Sendable, Equatable {
        /// Datagrams handed to `onPacket`.
        public var received = 0
        /// `onDrainComplete` calls (each after at least one packet).
        public var drains = 0
        /// Received datagrams over `slotBytes`, dropped.
        public var oversizeDrops = 0
        /// Receive completions that carried an error.
        public var receiveErrors = 0
        /// Packets given to the connection.
        public var sent = 0
        /// Sends dropped past `maxInFlightSends`.
        public var sendDrops = 0
        /// Sends dropped before `.ready` past `preReadySlots`.
        public var preReadyDrops = 0
        /// Sends refused: empty, or over `maxPacket`.
        public var refusedSends = 0
        /// The largest packet offered to `send` and the largest received.
        public var largestSent = 0
        public var largestReceived = 0
        /// Sends the connection hasn't finished with yet.
        public var inFlight = 0
    }

    // MARK: PacketTransport

    public let maxPacket: Int
    /// The kind the path was opened as (`.usb`, `.peerToPeer`, `.udp`); `pathInfo.kind` is what it resolved to.
    public let requestedKind: PacketPathInfo.Kind
    public var pathInfo: PacketPathInfo { lock.withLock { pathInfoValue } }
    public var peerDescription: String { lock.withLock { peerDescriptionValue } }

    public var onPacket: ((_ bytes: UnsafeMutablePointer<UInt8>, _ count: Int, _ nowUS: UInt64) -> Void)? {
        get { lock.withLock { onPacketValue } }
        set { lock.withLock { onPacketValue = cancelled ? nil : newValue } }
    }
    public var onDrainComplete: ((_ nowUS: UInt64) -> Void)? {
        get { lock.withLock { onDrainCompleteValue } }
        set { lock.withLock { onDrainCompleteValue = cancelled ? nil : newValue } }
    }
    public var onPathChange: ((PacketPathInfo) -> Void)? {
        get { lock.withLock { onPathChangeValue } }
        set { lock.withLock { onPathChangeValue = cancelled ? nil : newValue } }
    }
    public var onFailure: ((_ reason: String) -> Void)? {
        get { lock.withLock { onFailureValue } }
        set { lock.withLock { onFailureValue = cancelled ? nil : newValue } }
    }

    public var isCancelled: Bool { lock.withLock { cancelled } }
    public var isReady: Bool { lock.withLock { linkState?.isReady ?? false } }
    public var stats: Stats { lock.withLock { statsValue } }

    let connection: NWConnection
    private let slot: UnsafeMutablePointer<UInt8>
    private let lock = NSLock()
    private var pathInfoValue: PacketPathInfo
    private var peerDescriptionValue: String
    private var onPacketValue: ((UnsafeMutablePointer<UInt8>, Int, UInt64) -> Void)?
    private var onDrainCompleteValue: ((UInt64) -> Void)?
    private var onPathChangeValue: ((PacketPathInfo) -> Void)?
    private var onFailureValue: ((String) -> Void)?
    private var packetQueue: DispatchQueue?
    private var cancelled = false
    private var failed = false
    private var linkState: LinkState?
    /// The deadline a `.check` is already scheduled for (one timer per deadline).
    private var checkScheduledAt: Double?
    private var drainScheduled = false
    private var preReady: [Data] = []
    private var statsValue = Stats()

    // MARK: - Construction

    private static let log = Logger(subsystem: "com.kmedved.darko-display", category: "direct")

    /// Viewer: a connection to `candidate` (unstarted; `QUICTransport.connect(path:)` starts it on its queue).
    /// USB dials pin strictly to the wired interface (`requiredInterface`); Direct Wireless (`.peerToPeer`) keeps
    /// `requiredInterface = nil` with `includePeerToPeer = true` and scopes the Bonjour `.service` endpoint itself
    /// to `candidate.interface` (`awdl0`/`llw0`), so Network.framework brings up AWDL cleanly without falling back
    /// onto ordinary Wi-Fi (`en0`).
    public static func dial(_ candidate: LinkCandidate, maxPacket: Int = defaultMaxPacket) -> NWPacketTransport {
        let parameters = NWParameters.udp
        let endpoint = Self.dialEndpoint(for: candidate)
        if candidate.kind == .peerToPeer {
            parameters.includePeerToPeer = true
            parameters.prohibitedInterfaceTypes = [.wiredEthernet, .cellular, .loopback, .other]
        } else {
            parameters.requiredInterface = candidate.interface
            parameters.includePeerToPeer = false
        }
        parameters.serviceClass = .interactiveVideo
        let connection = NWConnection(to: endpoint, using: parameters)
        return NWPacketTransport(connection: connection, kind: candidate.kind, maxPacket: maxPacket,
                                 peerDescription: "\(candidate.name)%\(candidate.interface.name)")
    }

    /// Scopes a `.peerToPeer` Bonjour `.service` endpoint to `candidate.interface` (`awdl0`/`llw0`); leaves other
    /// kinds and non-service endpoints untouched.
    static func dialEndpoint(for candidate: LinkCandidate) -> NWEndpoint {
        guard candidate.kind == .peerToPeer,
              case let .service(name: name, type: type, domain: domain, interface: _) = candidate.endpoint else {
            return candidate.endpoint
        }
        return .service(name: name, type: type, domain: domain, interface: candidate.interface)
    }

    /// Host: a connection an `NWListener` accepted (unstarted; `QUICServer.attach(path:admission:)` starts it).
    public convenience init(accepted: NWConnection, kind: PacketPathInfo.Kind, maxPacket: Int = defaultMaxPacket) {
        self.init(connection: accepted, kind: kind, maxPacket: maxPacket,
                  peerDescription: accepted.endpoint.debugDescription)
    }

    init(connection: NWConnection, kind: PacketPathInfo.Kind, maxPacket: Int, peerDescription: String) {
        self.connection = connection
        self.requestedKind = kind
        self.maxPacket = min(max(maxPacket, 1200), Self.slotBytes)
        pathInfoValue = PacketPathInfo(kind: kind, isRemotePath: false)
        peerDescriptionValue = peerDescription
        slot = .allocate(capacity: Self.slotBytes)
    }

    deinit {
        if !cancelled { connection.cancel() }
        slot.deallocate()
    }

    // MARK: - PacketTransport

    public func start(on queue: DispatchQueue) {
        let proceed: Bool = lock.withLock {
            guard !cancelled, packetQueue == nil else { return false }
            packetQueue = queue
            linkState = LinkState(startedAt: Self.nowS())
            return true
        }
        guard proceed else { return }
        connection.stateUpdateHandler = { [weak self] state in self?.handleState(state) }
        connection.viabilityUpdateHandler = { [weak self] viable in self?.handleLink(.viable(viable)) }
        connection.betterPathUpdateHandler = { _ in
            // Pinned to one interface: a better path elsewhere is the selector's business (LinkUpgradePolicy).
        }
        connection.start(queue: queue)
        receiveNext()
        queue.asyncAfter(deadline: .now() + Self.readyTimeoutS) { [weak self] in self?.handleLink(.check) }
    }

    public func send(_ bytes: UnsafePointer<UInt8>, count: Int) {
        enum Route { case drop, buffered, send }
        let route: Route = lock.withLock {
            statsValue.largestSent = max(statsValue.largestSent, count)
            guard !cancelled else { return .drop }
            guard count > 0, count <= maxPacket else {
                statsValue.refusedSends &+= 1
                return .drop
            }
            guard linkState?.isReady == true else {
                guard preReady.count < Self.preReadySlots else {
                    statsValue.preReadyDrops &+= 1
                    return .drop
                }
                preReady.append(Data(bytes: bytes, count: count))
                return .buffered
            }
            guard statsValue.inFlight < Self.maxInFlightSends else {
                statsValue.sendDrops &+= 1
                return .drop
            }
            statsValue.inFlight += 1
            statsValue.sent &+= 1
            return .send
        }
        guard route == .send else { return }
        transmit(Data(bytes: bytes, count: count))
    }

    /// Stops the path at once: every callback is released now and nothing fires after this returns. The connection
    /// itself is cancelled `closeLingerS` later, so a CONNECTION_CLOSE QUIC just sent still leaves. Idempotent.
    public func cancel() {
        let (first, queue): (Bool, DispatchQueue?) = lock.withLock {
            guard !cancelled else { return (false, nil) }
            cancelled = true
            onPacketValue = nil
            onDrainCompleteValue = nil
            onPathChangeValue = nil
            onFailureValue = nil
            preReady.removeAll()
            return (true, packetQueue)
        }
        guard first else { return }
        let connection = self.connection
        guard let queue else { return connection.cancel() } // never started: nothing in flight
        queue.asyncAfter(deadline: .now() + Self.closeLingerS) {
            connection.stateUpdateHandler = nil
            connection.viabilityUpdateHandler = nil
            connection.betterPathUpdateHandler = nil
            connection.cancel()
        }
    }

    // MARK: - Send (queue)

    private func transmit(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { self.statsValue.inFlight -= 1 }
        })
    }

    // MARK: - Receive (queue)

    private func receiveNext() {
        connection.receiveMessage { [weak self] content, _, _, error in
            self?.handleReceive(content, error: error)
        }
    }

    private func handleReceive(_ content: Data?, error: NWError?) {
        if isCancelled { return }
        if error != nil {
            // A UDP connection reports an ICMP error (ECONNREFUSED) here and stays usable; a dead one goes `.failed`
            // through the state handler. Re-arm after a breath so a persistent error can't spin.
            lock.withLock { statsValue.receiveErrors &+= 1 }
            packetQueueValue?.asyncAfter(deadline: .now() + 0.01) { [weak self] in
                guard let self, !self.isCancelled else { return }
                self.receiveNext()
            }
            return
        }
        // 1. Copy into the slot.
        var count = 0
        var oversize = false
        if let content, !content.isEmpty {
            if content.count > Self.slotBytes {
                oversize = true
            } else {
                count = content.copyBytes(to: UnsafeMutableBufferPointer(start: slot, count: Self.slotBytes))
            }
        }
        // 2. Re-arm first: the next completion can't run before this one returns (serial queue).
        receiveNext()
        // 3. Deliver, and 4. schedule one drain for the whole burst.
        let (deliver, queue): (((UnsafeMutablePointer<UInt8>, Int, UInt64) -> Void)?, DispatchQueue?) = lock.withLock {
            guard !cancelled else { return (nil, nil) }
            if oversize { statsValue.oversizeDrops &+= 1 }
            guard count > 0 else { return (nil, nil) }
            statsValue.received &+= 1
            statsValue.largestReceived = max(statsValue.largestReceived, count)
            let scheduleDrain = !drainScheduled
            drainScheduled = true
            return (onPacketValue, scheduleDrain ? packetQueue : nil)
        }
        guard count > 0 else { return }
        deliver?(slot, count, MonotonicClock.nowUS)
        queue?.async { [weak self] in self?.drainComplete() }
    }

    private func drainComplete() {
        let callback: ((UInt64) -> Void)? = lock.withLock {
            drainScheduled = false
            guard !cancelled else { return nil }
            statsValue.drains &+= 1
            return onDrainCompleteValue
        }
        callback?(MonotonicClock.nowUS)
    }

    private var packetQueueValue: DispatchQueue? { lock.withLock { packetQueue } }

    // MARK: - State (queue)

    private func handleState(_ state: NWConnection.State) {
        switch state {
        case .ready:
            becameReady()
            Self.log.notice("nw path ready peer=\(self.peerDescription, privacy: .public) kind=\(String(describing: self.pathInfo.kind), privacy: .public)")
            handleLink(.ready)
        case .waiting(let error):
            Self.log.notice("nw path waiting peer=\(self.peerDescription, privacy: .public) error=\(String(describing: error), privacy: .public)")
            handleLink(.waiting)
        case .failed(let error):
            Self.log.error("nw path failed peer=\(self.peerDescription, privacy: .public) error=\(String(describing: error), privacy: .public)")
            handleLink(.failed("\(error)"))
        case .setup, .preparing, .cancelled:
            break
        @unknown default:
            break
        }
    }

    /// `.ready` (also after a recovery): flush the Initials, name the peer, resolve the kind (§2.5).
    private func becameReady() {
        let path = connection.currentPath
        let remote = path?.remoteEndpoint ?? connection.endpoint
        let interfaceType = (connection.parameters.requiredInterface ?? path?.availableInterfaces.first)?.type
        let kind = Self.resolvedKind(requested: requestedKind, interfaceType: interfaceType,
                                     remoteLinkLocal: LinkScope.isLinkLocal(remote),
                                     remoteScope: LinkScope.scope(of: remote))
        let (flush, change, queue): ([Data], PacketPathInfo?, DispatchQueue?) = lock.withLock {
            guard !cancelled else { return ([], nil, nil) }
            let flush = preReady
            preReady.removeAll()
            statsValue.inFlight += flush.count
            statsValue.sent &+= flush.count
            peerDescriptionValue = remote.debugDescription
            var info = pathInfoValue
            info.kind = kind
            let changed = info != pathInfoValue
            pathInfoValue = info
            return (flush, changed ? info : nil, packetQueue)
        }
        for data in flush { transmit(data) }
        if let change, queue != nil, let callback = onPathChange { callback(change) }
    }

    /// Feeds the link reducer; fails the path, or schedules the next check.
    private func handleLink(_ event: LinkState.Event) {
        let now = Self.nowS()
        let (verdict, schedule, queue): (LinkState.Verdict?, Double?, DispatchQueue?) = lock.withLock {
            guard !cancelled, !failed, var state = linkState else { return (nil, nil, nil) }
            let verdict = state.apply(event, now: now)
            linkState = state
            var schedule: Double?
            if case .recheck(let at) = verdict, checkScheduledAt != at {
                checkScheduledAt = at
                schedule = at
            }
            if case .lost = verdict { failed = true }
            return (verdict, schedule, packetQueue)
        }
        if let schedule, let queue {
            queue.asyncAfter(deadline: .now() + max(0, schedule - now)) { [weak self] in self?.handleLink(.check) }
        }
        if case .lost(let reason) = verdict {
            let callback: ((String) -> Void)? = lock.withLock { cancelled ? nil : onFailureValue }
            callback?(reason)
        }
    }

    private static func nowS() -> Double { Double(MonotonicClock.nowUS) / 1_000_000 }

    // MARK: - Pure policy

    /// What a ready link turned out to be (§2.5). `.usb` needs a wired interface and a link-local peer (else it's an
    /// Ethernet adapter on a LAN: `.udp`, "Direct · LAN"); `.peerToPeer` needs the peer scoped on awdl*/llw* (else
    /// `.udp`). Other kinds stand.
    public static func resolvedKind(requested: PacketPathInfo.Kind, interfaceType: NWInterface.InterfaceType?,
                                    remoteLinkLocal: Bool, remoteScope: String?) -> PacketPathInfo.Kind {
        switch requested {
        case .usb:
            return interfaceType == .wiredEthernet && remoteLinkLocal ? .usb : .udp
        case .peerToPeer:
            return remoteScope.map(LinkScope.isPeerToPeer(interfaceName:)) == true ? .peerToPeer : .udp
        case .udp, .ice:
            return requested
        }
    }

    /// The link's health as a pure reducer over Network.framework's events (times in seconds, any monotonic
    /// origin). A path that never became ready fails at `readyTimeout` ("not ready"); a ready path that is
    /// `.waiting` or not viable for `grace` fails ("link lost"); a recovery inside `grace` clears it. `.failed`
    /// fails at once. Once lost, it stays lost.
    public struct LinkState: Sendable, Equatable {
        public enum Event: Sendable, Equatable {
            case ready
            case waiting
            case viable(Bool)
            case failed(String)
            /// A timer fired: re-evaluate the deadlines.
            case check
        }

        public enum Verdict: Sendable, Equatable {
            /// Healthy, no deadline pending.
            case ok
            /// Healthy for now; evaluate again at this time.
            case recheck(at: Double)
            /// The path is gone: fail it with this reason.
            case lost(String)
        }

        public let startedAt: Double
        public let grace: Double
        public let readyTimeout: Double
        public private(set) var isReady = false
        public private(set) var everReady = false
        public private(set) var isWaiting = false
        public private(set) var isViable = true
        /// When the current `.waiting` / non-viable spell began (after the first `.ready`).
        public private(set) var troubleSince: Double?
        public private(set) var lostReason: String?

        public init(startedAt: Double, grace: Double = NWPacketTransport.linkLossGraceS,
                    readyTimeout: Double = NWPacketTransport.readyTimeoutS) {
            self.startedAt = startedAt
            self.grace = grace
            self.readyTimeout = readyTimeout
        }

        public mutating func apply(_ event: Event, now: Double) -> Verdict {
            if let lostReason { return .lost(lostReason) }
            switch event {
            case .ready:
                isReady = true
                everReady = true
                isWaiting = false
            case .waiting:
                isReady = false
                isWaiting = true
            case .viable(let viable):
                isViable = viable
            case .failed(let reason):
                return lose(reason)
            case .check:
                break
            }
            guard everReady else {
                if now - startedAt >= readyTimeout { return lose("not ready") }
                return .recheck(at: startedAt + readyTimeout)
            }
            guard isWaiting || !isViable else {
                troubleSince = nil
                return .ok
            }
            let since = troubleSince ?? now
            troubleSince = since
            if now - since >= grace { return lose("link lost") }
            return .recheck(at: since + grace)
        }

        private mutating func lose(_ reason: String) -> Verdict {
            lostReason = reason
            return .lost(reason)
        }
    }
}
