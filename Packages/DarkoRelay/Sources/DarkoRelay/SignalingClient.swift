// darko-display (MIT). One relay signaling socket (Server/SignalingWorker): connect, answer the challenge with a
// signed hello, then a stream of frames, a 25 s keepalive and, for the Host, reconnects with backoff.
//
// The socket is only a rendezvous. Media runs over ICE/TURN independently of it (Carbon #1): a closed socket never
// ends a connected `ICEPacketTransport` — see `ICESession`.
public import Foundation

/// A signaling socket's end.
public enum SignalingTransportError: Error, Equatable, Sendable {
    /// Closed by either side; the WebSocket close code and reason when known.
    case closed(code: Int?, reason: String?)
}

/// One WebSocket-like text connection. `URLSessionSignalingTransport` in the apps; in-memory pipes in tests run
/// full `ICESession`s and `RelayHost`s without a network.
public protocol SignalingTransport: AnyObject, Sendable {
    func send(_ text: String) async throws
    /// The next text frame. Throws `SignalingTransportError.closed` once the connection is closed (either side).
    func receive() async throws -> String
    /// Idempotent; a pending `receive` throws.
    func close()
}

/// Opens a connection to a room's WebSocket URL.
public typealias SignalingConnector = @Sendable (URL) async throws -> any SignalingTransport

/// `URLSessionWebSocketTask` as a `SignalingTransport`.
public final class URLSessionSignalingTransport: SignalingTransport, @unchecked Sendable {
    // URLSessionWebSocketTask is thread-safe; `@unchecked` only because it isn't marked Sendable.
    private let task: URLSessionWebSocketTask

    public static let connector: SignalingConnector = { url in URLSessionSignalingTransport(url: url) }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        // Bounds the upgrade; the 25 s keepalive keeps an established socket well inside it.
        config.timeoutIntervalForRequest = 40
        return URLSession(configuration: config)
    }()

    public init(url: URL) {
        task = Self.session.webSocketTask(with: url)
        task.maximumMessageSize = 64 * 1024
        task.resume()
    }

    public func send(_ text: String) async throws {
        do {
            try await task.send(.string(text))
        } catch {
            throw closedError()
        }
    }

    public func receive() async throws -> String {
        let message: URLSessionWebSocketTask.Message
        do {
            message = try await task.receive()
        } catch {
            throw closedError()
        }
        switch message {
        case .string(let text): return text
        case .data(let data): return String(decoding: data, as: UTF8.self)
        @unknown default: return ""
        }
    }

    public func close() {
        task.cancel(with: .normalClosure, reason: nil)
    }

    private func closedError() -> SignalingTransportError {
        let code = task.closeCode
        return .closed(code: code == .invalid ? nil : code.rawValue,
                       reason: task.closeReason.map { String(decoding: $0, as: UTF8.self) })
    }
}

/// When a dropped signaling socket is reopened.
public struct SignalingReconnectPolicy: Equatable, Sendable {
    public var enabled: Bool
    /// The first retry's delay (s); each failed attempt doubles it, up to `maxDelay`.
    public var initialDelay: Double
    public var maxDelay: Double
    /// Up to this fraction of each delay is taken off at random, so a fleet of Hosts doesn't reconnect in step.
    public var jitter: Double
    /// The waits (s) after consecutive closes that retrying can't fix (`fatalCloseCodes`), the last one repeating,
    /// each at most `maxDelay`. The Worker's `ready` doesn't reset them (a Host whose `allow` is too big hears `ready`
    /// on every socket before the 1009); a socket that ends any other way does.
    public var fatalDelays: [Double]

    public init(enabled: Bool, initialDelay: Double = 1, maxDelay: Double = 60, jitter: Double = 0.25,
                fatalDelays: [Double] = [5, 10, 30, 60]) {
        self.enabled = enabled
        self.initialDelay = initialDelay
        self.maxDelay = maxDelay
        self.jitter = jitter
        self.fatalDelays = fatalDelays
    }

    /// The Worker's closes that say this client is wrong, not the network: 1009 (a frame over its limit), 4400 (a
    /// malformed or out-of-order message), 4403 (a key not enrolled or not allowlisted, or another key's room).
    /// The same socket would get the same answer a second later, so these back off on `fatalDelays`.
    public static let fatalCloseCodes: Set<Int> = [1009, 4400, 4403]

    /// A Viewer: a new socket would be a new session (a new `sid`, new TURN credentials), so it never reconnects.
    public static let never = SignalingReconnectPolicy(enabled: false)
    /// The Host: always reachable for new viewers, 1 s → 60 s with jitter; 5 s → 10 s → 30 s → 60 s after a close
    /// the Worker means as final (`fatalCloseCodes`).
    public static let backoff = SignalingReconnectPolicy(enabled: true)

    /// The wait before retry `attempt` (0 = the first after a drop). `random` in 0..<1.
    public func delay(attempt: Int, random: Double) -> Double {
        let base = min(maxDelay, initialDelay * pow(2, Double(min(max(attempt, 0), 30))))
        return base * (1 - jitter * min(max(random, 0), 1))
    }

    /// The wait after fatal close `attempt` (0 = the first of a run; `fatalCloseCodes`). `random` in 0..<1.
    public func fatalDelay(attempt: Int, random: Double) -> Double {
        let scheduled = fatalDelays.isEmpty ? maxDelay : fatalDelays[min(max(attempt, 0), fatalDelays.count - 1)]
        return min(maxDelay, scheduled) * (1 - jitter * min(max(random, 0), 1))
    }
}

/// What a `SignalingClient` reports.
public enum SignalingEvent: Equatable, Sendable {
    /// A socket opened and the signed hello went out (`ready` / `welcome` / an error follows).
    case open
    case message(SignalingMessage)
    /// The socket closed. `willReconnect`: the policy will open another (the stream continues).
    case closed(reason: String, willReconnect: Bool)
}

/// One role's signaling connection to one room.
public actor SignalingClient {
    /// Everything that happens, in order. Finishes once the client stops for good.
    public nonisolated let events: AsyncStream<SignalingEvent>
    public nonisolated let room: String
    public nonisolated let role: RelayRole

    private let url: URL
    private let signer: any RelaySigning
    private let deviceName: String
    private let policy: SignalingReconnectPolicy
    private let pingInterval: Duration
    private let connector: SignalingConnector
    private let nowMS: @Sendable () -> Int64
    private let eventSink: AsyncStream<SignalingEvent>.Continuation
    private let outbox: AsyncStream<Outgoing>
    private let outboxSink: AsyncStream<Outgoing>.Continuation

    private enum Outgoing: Sendable {
        case text(String)
        case finish
    }

    /// The authenticated socket (hello sent); outgoing frames go only here.
    private var socket: (any SignalingTransport)?
    /// A socket still in its handshake, so `stop()` can close it.
    private var opening: (any SignalingTransport)?
    private var runTask: Task<Void, Never>?
    private var outboxTask: Task<Void, Never>?
    private var started = false
    private var stopped = false
    private var attempt = 0
    /// Consecutive fatal closes (`SignalingReconnectPolicy.fatalCloseCodes`).
    private var fatalAttempt = 0
    /// The wait between sockets; tests record it instead.
    private var reconnectSleep: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }

    /// - Parameters:
    ///   - baseURL: the Worker, `wss://…` (`RelayDefaults.signalingBaseURL`).
    ///   - room: `RelayRoom.id(…)`; signed into the hello.
    ///   - deviceName: `hello.dev` (cut to 64 UTF-8 bytes: `SignalingMessage.Hello.deviceField`).
    public init(baseURL: URL, room: String, role: RelayRole, signer: any RelaySigning, deviceName: String = "",
                reconnect: SignalingReconnectPolicy = .never, pingInterval: Duration = .seconds(25),
                connector: @escaping SignalingConnector = URLSessionSignalingTransport.connector,
                nowMS: @escaping @Sendable () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }) {
        self.url = RelayDefaults.roomURL(base: baseURL, room: room)
        self.room = room
        self.role = role
        self.signer = signer
        self.deviceName = deviceName
        self.policy = reconnect
        self.pingInterval = pingInterval
        self.connector = connector
        self.nowMS = nowMS
        (events, eventSink) = AsyncStream.makeStream(of: SignalingEvent.self, bufferingPolicy: .unbounded)
        (outbox, outboxSink) = AsyncStream.makeStream(of: Outgoing.self, bufferingPolicy: .unbounded)
    }

    /// True while a socket is open and authenticated (hello sent).
    public var isConnected: Bool { socket != nil }

    /// Opens the socket. Once only.
    public func start() {
        guard !started, !stopped else { return }
        started = true
        runTask = Task { await self.run() }
        outboxTask = Task { await self.drainOutbox() }
    }

    /// Queues a frame for the open socket, in order. Frames posted while no socket is open are dropped: everything
    /// stateful (`allow`) is republished on the next `ready`.
    public nonisolated func post(_ message: SignalingMessage) {
        guard let text = try? message.encoded() else { return }
        outboxSink.yield(.text(text))
    }

    /// Sends everything posted so far, then closes for good (a final `bye` reaches the Worker). Safe from a
    /// `deinit` and before `start()`: a client that never started has no socket to flush, so it just stops (its
    /// `events` finish and a later `start()` does nothing). Use this, not `stop()`, to end a session whose `bye`
    /// may still be queued: `stop()` closes the socket and drops the outbox.
    public nonisolated func finish() {
        outboxSink.yield(.finish)
        Task { await self.stopIfNeverStarted() }
    }

    /// `finish()`'s other half: once started, the outbox drain reaches the `.finish` and stops after flushing.
    private func stopIfNeverStarted() {
        guard !started else { return }
        stop()
    }

    /// Closes now, for good. Anything still queued — a `bye` included — is dropped: see `finish()`.
    public func stop() {
        guard !stopped else { return }
        stopped = true
        socket?.close()
        opening?.close()
        runTask?.cancel()
        outboxSink.finish()
        outboxTask?.cancel()
        if !started { eventSink.finish() } // run() finishes it otherwise
    }

    /// Closes the current socket; the policy decides whether another opens (tests, a network change).
    public func dropConnection() {
        socket?.close()
        opening?.close()
    }

    /// Tests: replaces the wait between sockets (set before `start()`).
    func setReconnectSleep(_ sleep: @escaping @Sendable (Duration) async -> Void) {
        reconnectSleep = sleep
    }

    // MARK: - Connection loop

    private func run() async {
        while !stopped, !Task.isCancelled {
            let end = await connectOnce()
            let again = policy.enabled && !stopped && !Task.isCancelled
            eventSink.yield(.closed(reason: end.reason, willReconnect: again))
            guard again else { break }
            let wait: Double
            if let code = end.code, SignalingReconnectPolicy.fatalCloseCodes.contains(code) {
                // The Worker refused this client: once a second, forever, would only hammer it.
                wait = policy.fatalDelay(attempt: fatalAttempt, random: Double.random(in: 0..<1))
                fatalAttempt += 1
            } else {
                fatalAttempt = 0
                wait = policy.delay(attempt: attempt, random: Double.random(in: 0..<1))
                attempt += 1
            }
            await reconnectSleep(.seconds(wait))
        }
        stopped = true
        socket = nil
        outboxSink.finish()
        eventSink.finish()
    }

    /// How one socket ended: a reason for the log, and the WebSocket close code when there was one.
    private struct SocketEnd {
        var reason: String
        var code: Int?
    }

    /// One socket's life; returns how it ended.
    private func connectOnce() async -> SocketEnd {
        var current: (any SignalingTransport)?
        defer {
            current?.close()
            socket = nil
            opening = nil
        }
        do {
            let conn = try await connector(url)
            current = conn
            opening = conn
            guard !stopped else { return SocketEnd(reason: "stopped") }
            let first = try await conn.receive()
            guard case .challenge(let nonce, _) = try? SignalingMessage.decode(first) else {
                return SocketEnd(reason: "no challenge")
            }
            let hello = try SignalingMessage.Hello.signed(role: role, room: room, nonce: nonce, timestampMS: nowMS(),
                                                          signer: signer, deviceName: deviceName)
            try await conn.send(SignalingMessage.hello(hello).encoded())
            guard !stopped else { return SocketEnd(reason: "stopped") }
            opening = nil
            socket = conn
            eventSink.yield(.open)
            let interval = pingInterval
            let keepalive = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: interval)
                    if Task.isCancelled { break }
                    try? await conn.send("ping") // the Worker's runtime answers "pong" without waking the room
                }
            }
            defer { keepalive.cancel() }
            while true {
                let text = try await conn.receive()
                if text == "pong" { continue }
                guard let message = try? SignalingMessage.decode(text) else { continue }
                if case .error = message {} else { attempt = 0 }
                eventSink.yield(.message(message))
            }
        } catch SignalingTransportError.closed(let code, let why) {
            var reason = "closed"
            if let code { reason += " \(code)" }
            if let why, !why.isEmpty { reason += " (\(why))" }
            return SocketEnd(reason: reason, code: code)
        } catch {
            return SocketEnd(reason: "failed: \(error)")
        }
    }

    private func drainOutbox() async {
        for await item in outbox {
            switch item {
            case .text(let text):
                guard let socket else { continue }
                try? await socket.send(text)
            case .finish:
                stop()
                return
            }
        }
    }
}
