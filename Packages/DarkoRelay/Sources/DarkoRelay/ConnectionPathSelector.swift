// darko-display (MIT). How a Viewer reaches a saved Host: every path is asked at once, and one session is made.
//
// Every saved address is asked at t0, pinned to the Host's key, while an ICE session pre-warms over the relay. Among
// the paths that answer, a LAN address beats Direct Wireless, which beats Tailscale and MagicDNS, which beat the
// relay (it costs TURN quota and an extra hop). A better path still pending holds up one that is ready only for its
// bounded grace, never for its whole timeout. A USB cable is not raced: the app dials a listed one at once.
//
// The Host admits one session, so there is no second one to "upgrade" to later. An unused ICE session is ended with
// `bye`, which revokes its TURN credentials.
public import DarkoDirect
public import DarkoSync
public import Foundation
import GlassActTransport
import GlassActWire
public import Security

public enum ConnectionPathSelector {
    /// How long an address gets to answer.
    public static let addressTimeout: Duration = .milliseconds(2500)
    /// Happy Eyeballs: once an address answers, the ones ahead of it get this long to answer too.
    static let addressGrace: Duration = .milliseconds(200)
    /// Once the relay is ready, don't wait out silent direct addresses' full timeout.
    static let relayAddressGrace: Duration = .milliseconds(600)
    /// Direct Wireless is looked for once every LAN address has failed, or after this long: its peer-to-peer browse
    /// makes the Wi-Fi radio hop channels, which a LAN session starting meanwhile would feel.
    static let nearbyDelay: Duration = .milliseconds(300)
    /// How long the search for it holds up a path ranked below it that is ready.
    static let nearbyGrace: Duration = .seconds(1)
    /// How long the search goes on while nothing else is ready.
    public static let nearbyBudget: Duration = .seconds(4)
    /// How long a connected, unused relay may wait and still carry a session: the Host's QUICServer drops a relay
    /// path that carries no QUIC session within 10 s of attaching it, so this leaves the handshake 4 s.
    public static let maxPrewarmAge: Duration = .seconds(6)
    /// What timers and main-thread hops may add between a race and the dial of its winner.
    static let handoverSlack: Duration = .milliseconds(500)

    /// The addresses worth asking on `network` (nil: unknown): on cellular alone nothing answers at a link-local one.
    /// A private address may still be a VPN's.
    public static func reachable(_ addresses: [HostAddress], on network: NetworkSnapshot?) -> [HostAddress] {
        network?.hasLocalNetwork ?? true ? addresses : addresses.filter { !$0.isLinkLocal }
    }

    public enum Winner<Relay: Sendable>: Sendable {
        /// This address answered with the Host's key.
        case direct(HostAddress)
        /// A Direct Wireless link is listed: dial it (`NWPacketTransport.dial`). A listing proves nothing until the
        /// pinned handshake over the link completes, so a relay that had already connected comes along as `standby`:
        /// end it with `bye` once the link's session is up, or fall back on it if the link fails.
        case link(LinkCandidate, standby: Relay?)
        case relay(Relay)
        /// Nothing reached the Host. `otherKey`: an address that answered with another key.
        case unanswered(otherKey: HostAddress?)
    }

    /// What an address said.
    enum Answer: Sendable {
        case hostKey
        case otherKey
        case silent
    }

    private enum Event<Relay: Sendable>: Sendable {
        case answer(Int, Answer)
        case nearby(LinkCandidate?)
        case relay(Relay?)
        /// A grace may have run out.
        case timer
    }

    /// The race. `addresses` are in dial order; `ask`, `findNearby` and `prewarmRelay` each end by themselves, or at
    /// once when cancelled. `awaiting`: a typed Connect's typed address (`AddressProbeRule.Awaited`), whose answer
    /// with another key ends the race. Returns once every loser has ended.
    static func select<Relay: Sendable>(
        addresses: [HostAddress], awaiting: AddressProbeRule.Awaited? = nil,
        ask: @escaping @Sendable (HostAddress) async -> Answer,
        findNearby: (@Sendable () async -> LinkCandidate?)?,
        prewarmRelay: (@Sendable () async -> Relay?)?,
        discardRelay: @escaping @Sendable (Relay) async -> Void
    ) async -> Winner<Relay> {
        // Direct Wireless ranks between the LAN addresses and the others.
        let ranked = findNearby == nil ? addresses
            : addresses.filter { $0.kind == .lan } + addresses.filter { $0.kind != .lan }
        return await withTaskGroup(of: Event<Relay>.self) { group in
            let start = ContinuousClock.now
            var answers = [Answer?](repeating: nil, count: ranked.count)
            var firstAnswer: ContinuousClock.Instant?
            var searchStart: ContinuousClock.Instant?
            var searching = findNearby != nil
            var link: LinkCandidate?
            var relay: Relay?
            var relayReady: ContinuousClock.Instant?
            var relayPending = prewarmRelay != nil

            func over(_ grace: Duration, since instant: ContinuousClock.Instant?) -> Bool {
                instant.map { ContinuousClock.now - $0 >= grace } ?? false
            }
            func wake(after grace: Duration) {
                group.addTask {
                    try? await Task.sleep(for: grace)
                    return .timer
                }
            }
            func relayWaitEnded() -> Bool {
                firstAnswer == nil && over(relayAddressGrace, since: relayReady)
            }
            func searchNearbyIfDue() {
                guard let findNearby, searchStart == nil else { return }
                let lan = answers.prefix(ranked.count { $0.kind == .lan })
                guard !lan.contains(.hostKey), !lan.contains(nil) || over(nearbyDelay, since: start) else { return }
                searchStart = .now
                group.addTask { .nearby(await findNearby()) }
                wake(after: nearbyGrace)
            }
            /// The winner among what has arrived; nil to keep waiting.
            func decide() -> Winner<Relay>? {
                if let awaiting, answers[awaiting.index] == .otherKey {
                    return .unanswered(otherKey: ranked[awaiting.index])
                }
                let searchOver = !searching || over(nearbyGrace, since: searchStart)
                let probed = answers.map { $0.map { $0 == .hostKey } }
                let verdict: AddressProbeRule.Verdict = relayWaitEnded() ? .noneAnswered
                    : AddressProbeRule.verdict(probed, graceOver: over(addressGrace, since: firstAnswer),
                                               awaiting: awaiting)
                if case .dial(let i) = verdict, ranked[i].kind == .lan || (searchOver && link == nil) {
                    return .direct(ranked[i])
                }
                let lanAnswered = zip(ranked, answers).contains { $0.kind == .lan && $1 == .hostKey }
                if let link, !lanAnswered { return .link(link, standby: relay) }
                guard verdict == .noneAnswered, searchOver else { return nil }
                if let relay { return .relay(relay) }
                if relayPending || searching { return nil }
                return .unanswered(otherKey: zip(ranked, answers).first { $1 == .otherKey }?.0)
            }

            for (i, address) in ranked.enumerated() { group.addTask { .answer(i, await ask(address)) } }
            if let prewarmRelay { group.addTask { .relay(await prewarmRelay()) } }
            if findNearby != nil { wake(after: nearbyDelay) }
            searchNearbyIfDue()

            var winner = decide()
            for await event in group {
                switch event {
                case .answer(let i, let answer):
                    if !relayWaitEnded() {
                        answers[i] = answer
                        if answer == .hostKey, firstAnswer == nil {
                            firstAnswer = .now
                            wake(after: addressGrace)
                        }
                    }
                case .nearby(let found):
                    searching = false
                    link = found
                case .relay(let connected):
                    relayPending = false
                    if winner == nil {
                        relay = connected
                        // An explicitly awaited typed endpoint is handled by its own proof rules.
                        if connected != nil, awaiting == nil {
                            relayReady = .now
                            wake(after: relayAddressGrace)
                        }
                    } else if let connected {
                        await discardRelay(connected)
                    }
                case .timer:
                    break
                }
                guard winner == nil else { continue }
                searchNearbyIfDue()
                winner = decide()
                if winner != nil { group.cancelAll() }
            }
            switch winner {
            case .direct?, .unanswered?, nil:
                if let relay { await discardRelay(relay) }
            case .link?, .relay?:
                break
            }
            return winner ?? .unanswered(otherKey: nil)
        }
    }
}

// MARK: - The apps' race

/// Where and as whom a Viewer joins a Host's relay room.
public struct RelayDialConfiguration: Sendable {
    public var baseURL: URL
    public var room: String
    public var signer: RelaySigner
    public var deviceName: String
    public var options: ICESession.Options
    public var connector: SignalingConnector

    public init(baseURL: URL, room: String, signer: RelaySigner, deviceName: String,
                options: ICESession.Options = ICESession.Options(),
                connector: @escaping SignalingConnector = URLSessionSignalingTransport.connector) {
        self.baseURL = baseURL
        self.room = room
        self.signer = signer
        self.deviceName = deviceName
        self.options = options
        self.connector = connector
    }

    /// The relay for a saved Host, or nil when it's off or unconfigured (`RelayDefaults.isRelayEnabled`).
    public init?(record: HostRecordV1, signer: RelaySigner, deviceName: String,
                 defaults: UserDefaults = .standard) {
        guard RelayDefaults.isRelayEnabled(for: record.relay, defaults: defaults),
              let base = RelayDefaults.signalingBaseURL(for: record.relay, defaults: defaults) else { return nil }
        self.init(baseURL: base, room: RelayRoom.id(hostFingerprint: record.fp), signer: signer, deviceName: deviceName)
    }
}

extension ConnectionPathSelector.Winner<ICESession> {
    /// Nobody will dial this (its Connect was cancelled or superseded): its relay ends with `bye`.
    public func discard() {
        switch self {
        case .relay(let session): session.close()
        case .link(_, let standby): standby?.close()
        case .direct, .unanswered: break
        }
    }
}

extension ConnectionPathSelector {
    /// Races this Viewer's (`identity`'s) ways to the Host with `fingerprint`: its `addresses` in dial order; with
    /// `findNearby` (`DirectLinks.nearbyCandidate(for:within:)`), Direct Wireless; and with `relay`, an ICE session.
    /// `warmRelay`: one left connected by an earlier race (a failed link's `standby`), used in place of a new one
    /// while it is young enough to outlast this race and the `delay` until its winner is dialed, else closed. A
    /// cancelled call still returns what it held: `discard()` it.
    @MainActor
    public static func select(
        addresses: [HostAddress], fingerprint: String, identity: SecIdentity?, deviceName: String,
        awaiting: AddressProbeRule.Awaited? = nil, findNearby: (@Sendable () async -> LinkCandidate?)? = nil,
        relay: RelayDialConfiguration? = nil, warmRelay: ICESession? = nil, dialedAfter delay: Duration = .zero
    ) async -> Winner<ICESession> {
        let pin = QUICIdentity.normalize(fingerprint)
        nonisolated(unsafe) let identity = identity // immutable: CF types just aren't marked Sendable
        var prewarmRelay: (@Sendable () async -> ICESession?)?
        if warmRelay?.usablePath(for: addressTimeout + delay + handoverSlack) != nil {
            prewarmRelay = { warmRelay }
        } else if let relay {
            prewarmRelay = { await prewarm(relay) }
        }
        return await select(addresses: addresses, awaiting: awaiting,
                            ask: { await ask($0, pin: pin, identity: identity, deviceName: deviceName) },
                            findNearby: findNearby, prewarmRelay: prewarmRelay, discardRelay: { $0.close() })
    }

    /// Asks an address for the Host's key: a sign-in query's TLS handshake proves it, and uses up no session.
    /// Nothing is sent to a host that presents another key. Without an `identity` the Host hangs up right after the
    /// handshake, sometimes before this end has seen it complete.
    private static func ask(_ address: HostAddress, pin: String, identity: SecIdentity?,
                            deviceName: String) async -> Answer {
        // A stream, which a cancelled race stops waiting for at once; the query hangs up at its own timeout.
        let answers = AsyncStream<Answer> { continuation in
            SignInClient.send(SignInRequest(op: .query, device: deviceName), host: address.host, port: address.port,
                              pinnedFingerprint: pin, identity: identity, keyProofOnly: true,
                              timeout: addressTimeout.seconds) { outcome in
                let proven = outcome.hostFingerprint.map(QUICIdentity.normalize) == pin
                continuation.yield(outcome.hostKeyMismatch ? .otherKey : proven ? .hostKey : .silent)
                continuation.finish()
            }
        }
        return await answers.first { _ in true } ?? .silent
    }

    /// A controlling ICE session over the relay, connected; nil (after `bye`) if it couldn't connect.
    static func prewarm(_ config: RelayDialConfiguration) async -> ICESession? {
        let session = ICESession.viewer(baseURL: config.baseURL, room: config.room, signer: config.signer,
                                        deviceName: config.deviceName, options: config.options,
                                        connector: config.connector)
        do {
            _ = try await session.connect()
            return session
        } catch {
            session.close()
            return nil
        }
    }
}

extension ICESession {
    /// The connected path, when a session started within `wait` can still come up on it. Nil, with this session
    /// closed (`bye`), once its path has ended or waited too long (`ConnectionPathSelector.maxPrewarmAge`).
    public func usablePath(for wait: Duration = .zero) -> ICEPacketTransport? {
        guard let transport, !transport.isCancelled, let connectedAt,
              ContinuousClock.now - connectedAt + wait <= ConnectionPathSelector.maxPrewarmAge else {
            close()
            return nil
        }
        return transport
    }
}
