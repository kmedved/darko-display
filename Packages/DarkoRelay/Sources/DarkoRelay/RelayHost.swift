// darko-display (MIT). The Host's side of the relay: keeps the Host's room socket open (reconnecting with backoff),
// publishes the allowlist, answers each `incoming` viewer with a controlled `ICESession`, and hands every connected
// ICE path to Glass Act's QUICServer (`HostControls.attachRemotePath`, admitted `.remotePinnedOnly`: approved keys
// only, no prompt, no sign-in).
#if os(macOS)
public import Foundation
import GlassActTransport

@MainActor
public final class RelayHost {
    public let room: String
    /// The room socket is open and the Worker said `ready`.
    public private(set) var isOnline = false
    /// What was last published (canonical, sorted).
    public private(set) var allowedViewers: [String] = []
    /// The `v` of the last `allow` posted (0: none yet). Monotonic: a republish (reconnect, rollback) only raises it.
    public private(set) var publishedAllowVersion: Int64 = 0
    /// The highest `v` the Worker acked. The Worker sends `allow-ok` only after it has ended every live session
    /// and revoked every TURN credential of a viewer the list dropped, so `ackedAllowVersion >=
    /// publishedAllowVersion` means the current list is in force at the relay, not merely stored.
    public private(set) var ackedAllowVersion: Int64 = 0
    /// Relay sessions negotiating or carrying media.
    public var liveSessionCount: Int { sessions.count }
    public var onLog: ((String) -> Void)?

    private let makeClient: () -> SignalingClient
    /// Relay sessions negotiating or carrying media at once: what the Worker allows per room.
    private static let maxSessions = 2
    private let sessionOptions: ICESession.Options
    private let attachRemotePath: @MainActor (ICEPacketTransport) -> Void
    private var client: SignalingClient?
    /// Every session not yet ended, by `sid`; connected ones stay here across socket drops.
    private var sessions: [String: ICESession] = [:]
    private var storedVersion: Int64 = 0
    /// The current `allowedViewers` changed while offline and has not been posted yet.
    private var allowUnpublished = false
    /// `waitForAllowAck` callers, each resumed once: acked (true), or offline / stopped / timed out (false).
    private var allowWaiters: [UUID: (minVersion: Int64, continuation: CheckedContinuation<Bool, Never>)] = [:]

    /// - Parameters:
    ///   - baseURL: the Worker (`RelayDefaults.signalingBaseURL`).
    ///   - attachRemotePath: `HostControls.attachRemotePath` (QUICServer `.remotePinnedOnly`).
    public init(baseURL: URL, signer: RelaySigner, deviceName: String,
                sessionOptions: ICESession.Options = ICESession.Options(),
                reconnect: SignalingReconnectPolicy = .backoff,
                connector: @escaping SignalingConnector = URLSessionSignalingTransport.connector,
                attachRemotePath: @escaping @MainActor (ICEPacketTransport) -> Void) {
        let room = RelayRoom.id(hostFingerprint: signer.fingerprint) // the only room the Worker lets this key host
        self.room = room
        self.sessionOptions = sessionOptions
        self.attachRemotePath = attachRemotePath
        makeClient = {
            SignalingClient(baseURL: baseURL, room: room, role: .host, signer: signer, deviceName: deviceName,
                            reconnect: reconnect, connector: connector)
        }
    }

    /// Opens the room socket and keeps it open.
    public func start(allowedViewers fingerprints: [String]) {
        guard client == nil else { return setAllowedViewers(fingerprints) }
        allowedViewers = Self.canonical(fingerprints)
        let client = makeClient()
        self.client = client
        Task { [weak self] in
            await client.start()
            for await event in client.events {
                guard let self else { return }
                self.handle(event)
            }
        }
    }

    /// The approved viewers changed: publish the new list (a strictly newer `v`). A viewer removed from it loses its
    /// relay session and TURN credentials at the Worker.
    public func setAllowedViewers(_ fingerprints: [String]) {
        let list = Self.canonical(fingerprints)
        guard list != allowedViewers else { return }
        allowedViewers = list
        allowUnpublished = true
        publishAllow()
    }

    /// Waits until the Worker acks an allowlist at least as new as `minVersion` (pass `publishedAllowVersion` read
    /// right after `setAllowedViewers`). False at once while offline or with the current list still unposted (the
    /// relay can't have applied it; detached TURN credentials stay valid until it does), false if the socket drops
    /// or `stop()` runs while waiting, and false after `timeout`. Lets a revocation tell "acked" from "relay pending".
    public func waitForAllowAck(minVersion: Int64, timeout: Duration) async -> Bool {
        guard isOnline, !allowUnpublished else { return false }
        if ackedAllowVersion >= minVersion { return true }
        let id = UUID()
        let timer = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            self?.resolveAllowWaiter(id, acked: false)
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                allowWaiters[id] = (minVersion, continuation)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resolveAllowWaiter(id, acked: false) }
        }
    }

    /// Shutdown: every relay session ends with `bye` (revoking its TURN credentials), then the socket closes.
    public func stop() {
        // `close()` posts each session's `bye` before it returns (the rest of its teardown is async), so every
        // `bye` is in the client's outbox ahead of the `finish()`, which flushes the outbox before closing.
        for session in sessions.values { session.close() }
        sessions.removeAll()
        client?.finish()
        client = nil
        setOnline(false)
        resolveAllowWaiters(acked: false)
    }

    // MARK: - Events

    private func handle(_ event: SignalingEvent) {
        switch event {
        case .open:
            break
        case .closed(let reason, let willReconnect):
            log("signaling closed: \(reason)\(willReconnect ? "; reconnecting" : "")")
            setOnline(false)
            // Sessions still negotiating fail; connected ones keep their media. Their `sid`s die with
            // the socket at the Worker, so nothing more is routed to them.
            for session in sessions.values { session.signalingClosed(reason) }
        case .message(let message):
            handle(message)
        }
    }

    private func handle(_ message: SignalingMessage) {
        switch message {
        case .ready(let v):
            storedVersion = max(storedVersion, v)
            setOnline(true)
            publishAllow()
        case .allowOK(let v):
            storedVersion = max(storedVersion, v)
            ackedAllowVersion = max(ackedAllowVersion, v)
            for (id, waiter) in allowWaiters where waiter.minVersion <= ackedAllowVersion {
                resolveAllowWaiter(id, acked: true)
            }
        case .error(let code, let v, _) where code == SignalingMessage.allowRollbackCode:
            storedVersion = max(storedVersion, v ?? 0)
            publishAllow()
        case .error(let code, _, _):
            log("signaling error: \(code)")
        case .incoming(let sid, let viewerFp, let dev, let ice):
            accept(sid: sid, viewerFingerprint: viewerFp, device: dev, iceServers: ice)
        case .sig(let sid, _, _), .peerGone(let sid):
            sessions[sid]?.handle(message)
        default:
            break
        }
    }

    private func accept(sid: String, viewerFingerprint: String, device: String, iceServers: [ICEServer]) {
        guard let client else { return }
        guard allowedViewers.contains(QUICIdentity.normalize(viewerFingerprint)) else {
            log("relay: refusing \(viewerFingerprint.prefix(16)) (not approved)")
            client.post(.bye(sid: sid))
            return
        }
        guard sessions.count < Self.maxSessions else {
            log("relay: refusing \(viewerFingerprint.prefix(16)) (\(sessions.count) sessions)")
            client.post(.bye(sid: sid))
            return
        }
        let session = ICESession(incoming: sid, iceServers: iceServers, options: sessionOptions,
                                 post: { client.post($0) })
        sessions[sid] = session
        session.onPhaseChange = { [weak self, weak session] phase in
            guard phase == .ended else { return }
            Task { @MainActor in
                guard let self, let session, self.sessions[sid] === session else { return }
                self.sessions[sid] = nil
            }
        }
        log("relay: \(device.isEmpty ? "a viewer" : device) is joining (\(sid))")
        Task { [weak self] in
            do {
                let transport = try await session.connect()
                guard let self else { return transport.cancel() }
                self.log("relay: \(sid) connected (\(RelayPathLabel.text(for: transport.pathInfo)))")
                self.attachRemotePath(transport)
            } catch {
                self?.log("relay: \(sid) failed: \(error)")
            }
        }
    }

    // MARK: - Allowlist

    private func publishAllow() {
        guard isOnline, let client else { return }
        let v = max(Date.nowMS, max(storedVersion, publishedAllowVersion) + 1)
        publishedAllowVersion = v
        allowUnpublished = false
        client.post(.allow(v: v, fps: allowedViewers))
    }

    private func resolveAllowWaiter(_ id: UUID, acked: Bool) {
        allowWaiters.removeValue(forKey: id)?.continuation.resume(returning: acked)
    }

    private func resolveAllowWaiters(acked: Bool) {
        for id in Array(allowWaiters.keys) { resolveAllowWaiter(id, acked: acked) }
    }

    private func setOnline(_ online: Bool) {
        guard online != isOnline else { return }
        isOnline = online
        if !online { resolveAllowWaiters(acked: false) }
    }

    private func log(_ text: String) {
        onLog?(text)
    }

    /// 64-hex key IDs, deduplicated and sorted; at most the Worker's 256.
    static func canonical(_ fingerprints: [String]) -> [String] {
        let keys = Set(fingerprints.map(QUICIdentity.normalize).filter { $0.count == 64 && $0.allSatisfy(\.isHexDigit) })
        return Array(keys.sorted().prefix(256))
    }
}
#endif
