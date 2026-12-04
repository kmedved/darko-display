// darko-display (MIT). One ICE negotiation over the relay (transport blueprint §3.4): a controlling (viewer) or
// controlled (host) `ICEPacketTransport`, its credentials and trickled candidates swapped as `sig` frames, and an
// 8 s budget to reach CONNECTED.
//
// Lifetime (Carbon #1). Signaling and media are decoupled once ICE connects. The signaling socket closing, or the
// Worker's `peer-gone`, only detaches the session: the connected `ICEPacketTransport` (owned by QUIC from the
// handoff) keeps running, and QUIC's own close or idle timeout decides when media ends. `bye` — the one way to
// revoke the session's TURN credentials — is sent only when the data path is deliberately torn down: the transport
// is cancelled (the QUIC session ended or `close()`), or an unused pre-warmed session is discarded (a lost race).
// It goes out at most once, ahead of the socket's close: the session's own socket only ever `finish()`es (which
// flushes the outbox first), never `stop()`s, and `close()` posts it on the caller's thread so a caller that then
// finishes the socket (`RelayHost.stop()`) has it queued in time.
// A WebSocket drop never sends it, and never reconnects a Viewer's socket (a new socket is a new session): after
// ICE connects, re-signaling is only ever triggered by ICE itself going DISCONNECTED or FAILED
// (`onICEStateChange`; FAILED also fails the path, so QUIC fails and the app redials).
public import Foundation

public final class ICESession: @unchecked Sendable {
    /// How the agent gathers, and the connect budget.
    public struct Options: Sendable {
        /// From `connect()` (a viewer: including the Worker's welcome) to ICE CONNECTED.
        public var connectTimeout: Duration
        public var maxPacket: Int
        public var relayOnly: Bool
        public var includeLoopback: Bool
        public var ipv4Only: Bool
        #if DEBUG
        /// TESTS ONLY: `ICEPacketTransport.Options.insecureTurnTLS`.
        public var insecureTurnTLS = false
        #endif

        public init(connectTimeout: Duration = .seconds(8), maxPacket: Int = ICEPacketTransport.defaultMaxPacket,
                    relayOnly: Bool = false, includeLoopback: Bool = false, ipv4Only: Bool = false) {
            self.connectTimeout = connectTimeout
            self.maxPacket = maxPacket
            self.relayOnly = relayOnly
            self.includeLoopback = includeLoopback
            self.ipv4Only = ipv4Only
        }

        func transportOptions(role: ICEPacketTransport.Role, servers: [ICEServer]) -> ICEPacketTransport.Options {
            var o = ICEPacketTransport.Options(role: role, iceServers: servers, maxPacket: maxPacket,
                                               relayOnly: relayOnly, includeLoopback: includeLoopback,
                                               ipv4Only: ipv4Only)
            #if DEBUG
            o.insecureTurnTLS = insecureTurnTLS
            #endif
            return o
        }
    }

    public enum Phase: Equatable, Sendable {
        case idle
        /// Viewer: the hello is out, waiting for the Worker's `welcome`.
        case awaitingWelcome
        /// Swapping credentials and candidates; checks running.
        case negotiating
        /// ICE connected; the transport was handed off.
        case connected
        case ended
    }

    public enum Failure: Error, Equatable, Sendable {
        /// The Worker says the Host isn't online.
        case hostOffline
        /// The Worker refused (`not-allowed`, `busy`, `rate-limited`, `turn-unavailable`, …).
        case refused(String)
        /// The signaling socket closed before ICE connected.
        case signalingClosed(String)
        /// The Worker can no longer signal for this session (before ICE connected).
        case peerGone
        case iceFailed
        case timedOut
        case cancelled
        case agent(String)
    }

    public let role: ICEPacketTransport.Role
    /// Host side: who is joining (`incoming.viewerFp`, `incoming.dev`).
    public let viewerFingerprint: String?
    public let viewerDevice: String?

    public var sid: String? { state.withLock { $0.sid } }
    public var phase: Phase { state.withLock { $0.phase } }
    /// The relay can still signal for this session (socket open, no `peer-gone`).
    public var isSignalingAttached: Bool { state.withLock { $0.attached } }
    /// The agent, once created.
    public var transport: ICEPacketTransport? { state.withLock { $0.transport } }
    /// When ICE reached CONNECTED (and the transport was handed off); nil before. A connected session the Viewer
    /// holds unused goes stale on the Host's side: its QUICServer drops a relay path that carries no QUIC session
    /// within 10 s of attaching it, and nothing tells the Viewer. Compare against
    /// `ConnectionPathSelector.maxPrewarmAge` before starting a session on a held one.
    public var connectedAt: ContinuousClock.Instant? { state.withLock { $0.connectedAt } }
    /// Tests: `bye` went out.
    var sentBye: Bool { state.withLock { $0.byeSent } }

    /// On the session's queue. `.ended` once the transport is gone (session over, `bye` sent if it could be).
    public var onPhaseChange: (@Sendable (Phase) -> Void)? {
        get { state.withLock { $0.onPhaseChange } }
        set { state.withLock { $0.onPhaseChange = newValue } }
    }

    /// On the session's queue, after the handoff: ICE went DISCONNECTED or FAILED (a cue to re-signal: re-run the
    /// path selection), or recovered. FAILED also fails the transport (`PacketTransport.onFailure`).
    public var onICEStateChange: (@Sendable (ICEPacketTransport.State) -> Void)? {
        get { state.withLock { $0.onICEStateChange } }
        set { state.withLock { $0.onICEStateChange = newValue } }
    }

    private struct Shared {
        var sid: String?
        var phase = Phase.idle
        var attached = false
        var transport: ICEPacketTransport?
        var connectedAt: ContinuousClock.Instant?
        var byeSent = false
        var onPhaseChange: (@Sendable (Phase) -> Void)?
        var onICEStateChange: (@Sendable (ICEPacketTransport.State) -> Void)?
    }

    private let state: LockedState<Shared>
    /// Everything below runs here; it is also the agent's `eventQueue`.
    let queue: DispatchQueue
    private let options: Options
    private let post: @Sendable (SignalingMessage) -> Void
    private let ownedClient: SignalingClient?
    private var hostServers: [ICEServer]?

    // `queue` only
    private var continuation: CheckedContinuation<ICEPacketTransport, any Error>?
    private var outcome: Result<ICEPacketTransport, Failure>?
    private var began = false
    private var remoteCredApplied = false
    private var pendingSigs: [SignalingMessage] = []
    private var pump: Task<Void, Never>?

    /// Viewer: joins the Host's room as a viewer (its own signaling socket, never reconnected), and on the Worker's
    /// `welcome` runs a controlling agent with the viewer's TURN credential.
    public static func viewer(baseURL: URL, room: String, signer: any RelaySigning, deviceName: String,
                              options: Options = Options(), pingInterval: Duration = .seconds(25),
                              connector: @escaping SignalingConnector = URLSessionSignalingTransport.connector)
        -> ICESession {
        let client = SignalingClient(baseURL: baseURL, room: room, role: .viewer, signer: signer,
                                     deviceName: deviceName, reconnect: .never, pingInterval: pingInterval,
                                     connector: connector)
        return ICESession(role: .controlling, viewerFingerprint: nil, viewerDevice: nil, options: options,
                          client: client, post: { client.post($0) })
    }

    /// Host: answers the Worker's `incoming` for `sid` with a controlled agent and the host's TURN credential.
    /// `post` sends a frame on the Host's signaling socket; route this session's `sig` and `peer-gone` frames to
    /// `handle(_:)`, and a socket close to `signalingClosed(_:)`.
    public convenience init(incoming sid: String, viewerFingerprint: String, viewerDevice: String,
                            iceServers: [ICEServer], options: Options = Options(),
                            post: @escaping @Sendable (SignalingMessage) -> Void) {
        self.init(role: .controlled, viewerFingerprint: viewerFingerprint, viewerDevice: viewerDevice,
                  options: options, client: nil, post: post)
        state.withLock {
            $0.sid = sid
            $0.attached = true
        }
        hostServers = iceServers
    }

    private init(role: ICEPacketTransport.Role, viewerFingerprint: String?, viewerDevice: String?, options: Options,
                 client: SignalingClient?, post: @escaping @Sendable (SignalingMessage) -> Void) {
        self.role = role
        self.viewerFingerprint = viewerFingerprint
        self.viewerDevice = viewerDevice
        self.options = options
        self.ownedClient = client
        self.post = post
        state = LockedState(Shared())
        queue = DispatchQueue(label: "darko.ice.session")
    }

    deinit {
        pump?.cancel()
        // Normally the session ended (and queued its `bye`) before it could be released; this is the safety net.
        sendByeIfOwed()
        // `finish()`, not `stop()`: a `bye` queued by `endSession()` is still in the outbox and must reach the
        // Worker before the socket closes, or the session's TURN credentials live out their TTL (4 h).
        ownedClient?.finish()
    }

    // MARK: - Public

    /// Negotiates to ICE CONNECTED and hands the transport over (pass it to `QUICTransport.connect(path:)` or
    /// `QUICServer.attach(path:admission:)`, which own it from there). Throws `Failure`. Cancelling the calling
    /// task ends the attempt (and sends `bye`).
    public func connect() async throws -> ICEPacketTransport {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<ICEPacketTransport, any Error>) in
                queue.async { self.begin(cont) }
            }
        } onCancel: {
            queue.async { self.fail(.cancelled) }
        }
    }

    /// Host side: a frame for this session from the Host's socket (`sig`, `peer-gone`).
    public func handle(_ message: SignalingMessage) {
        queue.async { self.receive(message) }
    }

    /// The signaling socket closed. Before ICE connected the attempt fails; after, only signaling is lost.
    public func signalingClosed(_ reason: String) {
        queue.async { self.detachSignaling(reason) }
    }

    /// Deliberately ends the session: `bye` (when the relay can still hear it) revokes its TURN credentials, and
    /// the transport — handed off or not — is cancelled. An unused pre-warmed session is discarded this way.
    /// The `bye` is posted before this returns, so a caller closing the signaling socket next with
    /// `SignalingClient.finish()` (`RelayHost.stop()`) still sends it; the rest happens on the session's queue.
    public func close() {
        sendByeIfOwed()
        queue.async { self.closeNow() }
    }

    // MARK: - Negotiation (queue)

    private func begin(_ cont: CheckedContinuation<ICEPacketTransport, any Error>) {
        if let outcome {
            cont.resume(with: outcome.mapError { $0 as any Error })
            return
        }
        guard !began else {
            cont.resume(throwing: Failure.agent("connect() called twice"))
            return
        }
        began = true
        continuation = cont
        let timeout = options.connectTimeout
        queue.asyncAfter(deadline: .now() + timeout.seconds) { [weak self] in self?.fail(.timedOut) }
        if let client = ownedClient {
            setPhase(.awaitingWelcome)
            pump = Task { [weak self] in
                await client.start()
                for await event in client.events {
                    guard let self else { return }
                    self.queue.async { self.receive(event) }
                }
                self?.queue.async { self?.detachSignaling("signaling finished") }
            }
        } else if let servers = hostServers {
            startAgent(servers: servers)
        }
    }

    private func receive(_ event: SignalingEvent) {
        switch event {
        case .open:
            state.withLock { $0.attached = true }
        case .message(let message):
            receive(message)
        case .closed(let reason, let willReconnect):
            if !willReconnect { detachSignaling(reason) }
        }
    }

    private func receive(_ message: SignalingMessage) {
        let (sid, phase) = state.withLock { ($0.sid, $0.phase) }
        switch message {
        case .welcome(let newSid, let servers):
            guard role == .controlling, phase == .awaitingWelcome else { return }
            state.withLock { $0.sid = newSid }
            startAgent(servers: servers)
        case .hostOffline:
            fail(.hostOffline)
        case .error(let code, _, _):
            // A refusal ends an attempt that hasn't connected; protocol chatter (`unknown-session`) doesn't.
            guard code != "unknown-session", code != "unknown-type", code != SignalingMessage.allowRollbackCode
            else { return }
            fail(.refused(code))
        case .sig(let s, _, _):
            guard s == sid else { return }
            if transport == nil { pendingSigs.append(message) } else { apply(message) }
        case .peerGone(let s):
            guard s == sid else { return }
            state.withLock { $0.attached = false }
            fail(.peerGone) // no-op once connected: the media path doesn't depend on the relay
        default:
            break
        }
    }

    private func startAgent(servers: [ICEServer]) {
        guard phase == .awaitingWelcome || phase == .idle else { return }
        do {
            let t = try ICEPacketTransport(options: options.transportOptions(role: role, servers: servers),
                                           eventQueue: queue)
            state.withLock { $0.transport = t }
            t.onLocalCandidate = { [weak self] candidate in self?.localCandidate(candidate) }
            t.onStateChange = { [weak self] s in self?.iceStateChanged(s) }
            // Strong on purpose: the session (and a viewer's socket) lives as long as the data path, so the
            // transport's end can still send `bye`.
            t.onCancel = { [self] in queue.async { self.transportEnded() } }
            let (ufrag, pwd) = try t.localCredentials()
            sendSig(.cred, .object(["ufrag": .string(ufrag), "pwd": .string(pwd)]))
            setPhase(.negotiating)
            try t.gather()
            let early = pendingSigs
            pendingSigs = []
            early.forEach(apply)
        } catch {
            fail(.agent("\(error)"))
        }
    }

    private func apply(_ message: SignalingMessage) {
        guard case .sig(_, let kind, let data) = message, let t = transport else { return }
        switch kind {
        case .cred:
            guard !remoteCredApplied, let ufrag = data?["ufrag"]?.stringValue, let pwd = data?["pwd"]?.stringValue
            else { return }
            remoteCredApplied = true
            do { try t.connect(remoteUfrag: ufrag, remotePwd: pwd) } catch { fail(.agent("\(error)")) }
        case .cand:
            guard let candidate = data?.stringValue else { return }
            try? t.addRemoteCandidate(candidate) // an unusable candidate (another family) is skipped
        case .eoc:
            try? t.addRemoteCandidate(nil)
        case .restart:
            break // in-place ICE restart over the relay is M2.1
        }
    }

    private func localCandidate(_ candidate: String?) {
        if let candidate { sendSig(.cand, .string(candidate)) } else { sendSig(.eoc, nil) }
    }

    private func iceStateChanged(_ s: ICEPacketTransport.State) {
        switch phase {
        case .negotiating:
            if s.isConnected, let t = transport {
                state.withLock { $0.connectedAt = .now }
                setPhase(.connected)
                resolve(.success(t))
            } else if s == .failed || s == .closed {
                fail(.iceFailed)
            }
        case .connected:
            state.withLock { $0.onICEStateChange }?(s)
        default:
            break
        }
    }

    // MARK: - Ending (queue)

    /// Ends an attempt that hasn't connected. A no-op after the handoff.
    private func fail(_ failure: Failure) {
        guard phase != .connected, phase != .ended else { return }
        resolve(.failure(failure))
        endSession()
    }

    private func closeNow() {
        if phase == .connected {
            transport?.cancel() // → transportEnded → bye
        } else {
            fail(.cancelled)
        }
    }

    private func detachSignaling(_ reason: String) {
        state.withLock { $0.attached = false }
        fail(.signalingClosed(reason)) // no-op once connected (Carbon #1)
    }

    /// The transport was cancelled (QUIC teardown, `close()`, a lost race): the session is over.
    private func transportEnded() {
        endSession()
    }

    private func endSession() {
        guard phase != .ended else { return }
        setPhase(.ended)
        sendByeIfOwed()
        transport?.cancel()
        ownedClient?.finish() // after the bye: the outbox is ordered, and finish() flushes it before closing
    }

    /// Posts the session's one `bye` if it is owed (a `sid`, the relay still attached) and not yet sent. Any
    /// thread: the claim is atomic, so `close()` on the caller's thread and `endSession()` on the queue never both
    /// send it.
    private func sendByeIfOwed() {
        let sid: String? = state.withLock { s in
            guard let sid = s.sid, s.attached, !s.byeSent else { return nil }
            s.byeSent = true
            return sid
        }
        if let sid { post(.bye(sid: sid)) }
    }

    private func resolve(_ result: Result<ICEPacketTransport, Failure>) {
        guard outcome == nil else { return }
        outcome = result
        continuation?.resume(with: result.mapError { $0 as any Error })
        continuation = nil
    }

    private func setPhase(_ p: Phase) {
        let hook: (@Sendable (Phase) -> Void)? = state.withLock {
            $0.phase = p
            return $0.onPhaseChange
        }
        hook?(p)
    }

    private func sendSig(_ kind: SignalingMessage.SigKind, _ data: JSONValue?) {
        guard let sid else { return }
        post(.sig(sid: sid, kind: kind, data: data))
    }
}

/// A value behind an `NSLock` (`Mutex` is macOS 15+).
final class LockedState<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}

extension Duration {
    /// Whole and fractional seconds.
    var seconds: Double {
        let (s, attoseconds) = components
        return Double(s) + Double(attoseconds) / 1e18
    }
}
