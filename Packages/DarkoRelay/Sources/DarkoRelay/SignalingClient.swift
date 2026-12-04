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

    public init(enabled: Bool, initialDelay: Double = 1, maxDelay: Double = 60, jitter: Double = 0.25) {
        self.enabled = enabled
        self.initialDelay = initialDelay
        self.maxDelay = maxDelay
        self.jitter = jitter
    }

    /// A Viewer: a new socket would be a new session (a new `sid`, new TURN credentials), so it never reconnects.
    public static let never = SignalingReconnectPolicy(enabled: false)
    /// The Host: always reachable for new viewers, 1 s → 60 s with jitter.
    public static let backoff = SignalingReconnectPolicy(enabled: true)

    /// The wait before retry `attempt` (0 = the first after a drop). `random` in 0..<1.
    public func delay(attempt: Int, random: Double) -> Double {
        let base = min(maxDelay, initialDelay * pow(2, Double(min(max(attempt, 0), 30))))
        return base * (1 - jitter * min(max(random, 0), 1))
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

    /// - Parameters:
    ///   - baseURL: the Worker, `wss://…` (`RelayDefaults.signalingBaseURL`).
    ///   - room: `RelayRoom.id(…)`; signed into the hello.
    ///   - deviceName: `hello.dev` (≤ 64 characters).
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

    /// Sends everything posted so far, then closes for good (a final `bye` reaches the Worker).
    public nonisolated func finish() {
        outboxSink.yield(.finish)
    }

    /// Closes now, for good.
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

    // MARK: - Connection loop

    private func run() async {
        while !stopped, !Task.isCancelled {
            let reason = await connectOnce()
            let again = policy.enabled && !stopped && !Task.isCancelled
            eventSink.yield(.closed(reason: reason, willReconnect: again))
            guard again else { break }
            let wait = policy.delay(attempt: attempt, random: Double.random(in: 0..<1))
            attempt += 1
            try? await Task.sleep(for: .seconds(wait))
        }
        stopped = true
        socket = nil
        outboxSink.finish()
        eventSink.finish()
    }

    /// One socket's life; returns why it ended.
    private func connectOnce() async -> String {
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
            guard !stopped else { return "stopped" }
            let first = try await conn.receive()
            guard case .challenge(let nonce, _) = try? SignalingMessage.decode(first) else {
                return "no challenge"
            }
            let hello = try SignalingMessage.Hello.signed(role: role, room: room, nonce: nonce, timestampMS: nowMS(),
                                                          signer: signer, deviceName: deviceName)
            try await conn.send(SignalingMessage.hello(hello).encoded())
            guard !stopped else { return "stopped" }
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
            return reason
        } catch {
            return "failed: \(error)"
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
