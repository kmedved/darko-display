// darko-display (MIT). How a Viewer reaches a saved Host (transport blueprint §3.4): race the paths, commit to one
// session.
//
// At t0 the direct addresses are tried in order — LAN (1.5 s; skipped when the network has no Wi-Fi or Ethernet),
// then Tailscale / MagicDNS (3 s each) — while an ICE session pre-warms over the relay in parallel (signaling, the
// Worker's TURN mint, gathering, checks), when a relay is configured and enabled. A direct address that answers wins
// at once, and the pre-warmed ICE session is discarded with `bye` so its TURN credentials are revoked. ICE wins once
// every direct address has failed (direct paths are preferred: no TURN quota, no extra hop); with no direct address,
// it wins as soon as it connects. Late results of losers are discarded the same way. The Host admits one session, so
// there is never a second one to "upgrade" to later.
public import DarkoSync
public import Foundation
public import GlassActCore
public import GlassActSession
import GlassActTransport
import GlassActWire
public import Security

public enum ConnectionPathSelector {
    public static let lanBudget: Duration = .milliseconds(1500)
    public static let tailscaleBudget: Duration = .seconds(3)

    /// One direct address to try, with the time it gets.
    public struct DirectStep: Equatable, Sendable {
        public var address: HostAddress
        public var budget: Duration

        public init(address: HostAddress, budget: Duration) {
            self.address = address
            self.budget = budget
        }
    }

    /// The direct addresses in the order tried: LAN first (only with Wi-Fi or Ethernet; `network` nil means
    /// unknown, so they're tried), then Tailscale, MagicDNS and any other kind. Duplicates are dropped.
    public static func directPlan(addresses: [HostAddress], network: NetworkSnapshot?) -> [DirectStep] {
        let hasLAN = network?.hasLocalNetwork ?? true
        var seen = Set<String>()
        var lan: [DirectStep] = []
        var rest: [DirectStep] = []
        for address in addresses where seen.insert(address.pinKey).inserted {
            if address.kind == .lan {
                if hasLAN { lan.append(DirectStep(address: address, budget: lanBudget)) }
            } else {
                rest.append(DirectStep(address: address, budget: tailscaleBudget))
            }
        }
        return lan + rest
    }

    /// The racers, injectable for tests.
    /// - `dialDirect`: reach the Host at an address within the budget (the selector also enforces it and cancels
    ///   the call); nil: it didn't answer.
    /// - `discardDirect`: a direct result that arrived after another path won.
    /// - `prewarmRelay`: an ICE session over the relay, connected; nil: no relay (or it failed). Nil closure: no relay.
    /// - `discardRelay`: an unused pre-warmed relay session: end it with `bye`.
    public struct Racers<Direct: Sendable, Relay: Sendable>: Sendable {
        public var dialDirect: @Sendable (HostAddress, Duration) async -> Direct?
        public var discardDirect: @Sendable (Direct) async -> Void
        public var prewarmRelay: (@Sendable () async -> Relay?)?
        public var discardRelay: @Sendable (Relay) async -> Void

        public init(dialDirect: @escaping @Sendable (HostAddress, Duration) async -> Direct?,
                    discardDirect: @escaping @Sendable (Direct) async -> Void = { _ in },
                    prewarmRelay: (@Sendable () async -> Relay?)?,
                    discardRelay: @escaping @Sendable (Relay) async -> Void) {
            self.dialDirect = dialDirect
            self.discardDirect = discardDirect
            self.prewarmRelay = prewarmRelay
            self.discardRelay = discardRelay
        }
    }

    public enum Outcome<Direct: Sendable, Relay: Sendable>: Sendable {
        case direct(HostAddress, Direct)
        case relay(Relay)
        /// Nothing answered.
        case failed
    }

    private enum Event<Direct: Sendable, Relay: Sendable>: Sendable {
        case direct(HostAddress, Direct)
        case directExhausted
        case relay(Relay)
        case relayFailed
    }

    /// Races `plan` against the relay pre-warm and commits to one winner; every loser is cancelled, and any result a
    /// loser still produces is discarded (an unused ICE session sends `bye`). Returns once every racer has finished.
    public static func select<Direct: Sendable, Relay: Sendable>(
        plan: [DirectStep], racers: Racers<Direct, Relay>
    ) async -> Outcome<Direct, Relay> {
        await withTaskGroup(of: Event<Direct, Relay>.self) { group in
            group.addTask {
                for step in plan {
                    if Task.isCancelled { break }
                    if let won = await withBudget(step, racers) { return .direct(step.address, won) }
                }
                return .directExhausted
            }
            if let prewarm = racers.prewarmRelay {
                group.addTask { await prewarm().map { .relay($0) } ?? .relayFailed }
            }
            var winner: Outcome<Direct, Relay>?
            var heldRelay: Relay?
            var directDone = false
            var relayDone = racers.prewarmRelay == nil
            for await event in group {
                switch event {
                case .direct(let address, let value):
                    directDone = true
                    if winner == nil {
                        winner = .direct(address, value)
                        group.cancelAll()
                    } else {
                        await racers.discardDirect(value)
                    }
                case .directExhausted:
                    directDone = true
                case .relay(let relay):
                    relayDone = true
                    if winner == nil, !Task.isCancelled { heldRelay = relay } else { await racers.discardRelay(relay) }
                case .relayFailed:
                    relayDone = true
                }
                if winner == nil, directDone, let relay = heldRelay {
                    heldRelay = nil
                    winner = .relay(relay)
                    group.cancelAll()
                } else if winner == nil, directDone, relayDone {
                    winner = .failed
                }
            }
            if let relay = heldRelay { await racers.discardRelay(relay) } // a direct path won while it waited
            return winner ?? .failed
        }
    }

    /// One direct attempt, cut off at its budget (the attempt is cancelled; a result after that is discarded).
    private static func withBudget<Direct: Sendable, Relay: Sendable>(
        _ step: DirectStep, _ racers: Racers<Direct, Relay>
    ) async -> Direct? {
        await withTaskGroup(of: BudgetLeg<Direct>.self) { group in
            group.addTask { .dial(await racers.dialDirect(step.address, step.budget)) }
            group.addTask {
                try? await Task.sleep(for: step.budget)
                return .timeout
            }
            var result: Direct?
            var decided = false
            for await leg in group {
                switch leg {
                case .dial(let value):
                    if !decided, !Task.isCancelled {
                        decided = true
                        result = value
                    } else if let value {
                        await racers.discardDirect(value) // past the budget, or the race is over
                    }
                case .timeout:
                    decided = true
                }
                group.cancelAll() // whichever came first, the other is done for
            }
            return result
        }
    }
}

private enum BudgetLeg<Direct: Sendable>: Sendable {
    case dial(Direct?)
    case timeout
}

// MARK: - The production racers

/// Where and as whom a Viewer joins a Host's relay room.
public struct RelayDialConfiguration: Sendable {
    public var baseURL: URL
    public var room: String
    public var signer: any RelaySigning
    public var deviceName: String
    public var options: ICESession.Options
    public var connector: SignalingConnector

    public init(baseURL: URL, room: String, signer: any RelaySigning, deviceName: String,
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
    public init?(record: HostRecordV1, signer: any RelaySigning, deviceName: String,
                 defaults: UserDefaults = .standard) {
        guard RelayDefaults.isRelayEnabled(for: record.relay, defaults: defaults),
              let base = RelayDefaults.signalingBaseURL(for: record.relay, defaults: defaults) else { return nil }
        self.init(baseURL: base, room: RelayRoom.id(for: record), signer: signer, deviceName: deviceName)
    }
}

extension ConnectionPathSelector {
    /// What won, ready to start.
    public struct Selection {
        public enum Route {
            case direct(HostAddress)
            case relay(ICESession)
        }

        /// Not started: set its callbacks, then `start()`. A relay controller owns the ICE path (its teardown sends
        /// `bye`).
        public let controller: ViewerController
        public let route: Route
    }

    /// The apps' racers. Direct: a pinned sign-in query (`SignInClient`, `.query`) — the TLS handshake proves the
    /// Host's key at that address, and no session is used up. Relay: a pre-warmed controlling `ICESession`, closed
    /// (with `bye`) if it loses.
    public static func viewerRacers(hostFingerprint: String, deviceName: String,
                                    relay: RelayDialConfiguration?) -> Racers<HostAddress, ICESession> {
        let fp = QUICIdentity.normalize(hostFingerprint)
        var prewarm: (@Sendable () async -> ICESession?)?
        if let relay { prewarm = { await prewarmSession(relay) } }
        return Racers(
            dialDirect: { address, budget in
                await withCheckedContinuation { (cont: CheckedContinuation<HostAddress?, Never>) in
                    SignInClient.send(SignInRequest(op: .query, device: deviceName), host: address.host,
                                      port: address.port, pinnedFingerprint: fp, identity: nil,
                                      timeout: budget.seconds) { outcome in
                        let reached = !outcome.hostKeyMismatch
                            && outcome.hostFingerprint.map(QUICIdentity.normalize) == fp
                        cont.resume(returning: reached ? address : nil)
                    }
                }
            },
            prewarmRelay: prewarm,
            discardRelay: { $0.close() })
    }

    /// A controlling ICE session over the relay, connected; nil (after `bye`) if it couldn't connect.
    private static func prewarmSession(_ config: RelayDialConfiguration) async -> ICESession? {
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

    /// Selects a path to `record` and builds its (unstarted) `ViewerController`; nil when nothing answered.
    @MainActor
    public static func makeController(
        record: HostRecordV1, identity: SecIdentity?, network: NetworkSnapshot?, relay: RelayDialConfiguration?,
        deviceName: String = ViewerSession.computerName, videoDecoders: ViewerVideoDecoders = .videoToolbox(av1: false)
    ) async -> Selection? {
        let plan = directPlan(addresses: record.addrs, network: network)
        let outcome = await select(plan: plan, racers: viewerRacers(hostFingerprint: record.fp,
                                                                    deviceName: deviceName, relay: relay))
        switch outcome {
        case .direct(let address, _):
            let controller = ViewerController(host: address.host, port: address.port, fingerprint: record.fp,
                                              identity: identity, videoDecoders: videoDecoders,
                                              deviceName: deviceName)
            return Selection(controller: controller, route: .direct(address))
        case .relay(let session):
            guard let path = session.transport, !path.isCancelled else {
                session.close()
                return nil
            }
            let controller = ViewerController(path: path, fingerprint: record.fp, identity: identity,
                                              videoDecoders: videoDecoders, deviceName: deviceName)
            return Selection(controller: controller, route: .relay(session))
        case .failed:
            return nil
        }
    }
}
