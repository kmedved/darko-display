// darko-display (MIT). How a Viewer reaches a saved Host (transport blueprint §3.4, M3 blueprint §4.1): race the
// paths, commit to one session.
//
// At t0 the steps are tried in order — the USB cable (0.5 s, when DarkoDirect lists the Host on a wired interface),
// the LAN addresses (1.5 s each; skipped when the network has no Wi-Fi or Ethernet), Direct Wireless (4 s, when the
// Host was reached over it before or the user asked to search nearby), then Tailscale / MagicDNS (3 s each) — while
// an ICE session pre-warms over the relay in parallel (signaling, the Worker's TURN mint, gathering, checks), when a
// relay is configured and enabled. A direct address that answers wins at once, and the pre-warmed ICE session is
// discarded with `bye` so its TURN credentials are revoked: that answer already proved the Host's key there. A nearby
// link that is found wins at once too, but a Bonjour listing proves nothing yet (the pinned QUIC handshake over it
// is still to come), so an ICE session already connected is kept warm as its standby (`Outcome.link`'s
// `standbyRelay`, `Selection.standbyRelay`): the caller ends it with `bye` once the link's session is up, or fails
// over to it without signaling again. ICE wins once every step has failed (direct paths are preferred: no TURN quota,
// no extra hop); with no step, it wins as soon as it connects. Late results of losers are discarded the same way. The
// Host admits one session, so there is never a second one to "upgrade" to later.
//
// A pre-warmed relay doesn't keep: the Host's QUICServer drops a relay path that carries no QUIC session within 10 s
// of attaching it (Glass Act's `classifyTimeoutS`), and the steps can take longer than that (13 s for two LAN
// addresses, Direct Wireless, Tailscale and MagicDNS). So a relay held past `maxPrewarmAge` when it would win is
// discarded (`bye`) and one fresh pre-warm takes its place, giving the session the Host's whole window.
public import DarkoDirect
public import DarkoSync
public import Foundation
public import GlassActCore
public import GlassActSession
public import GlassActTransport
import GlassActWire
public import Security

public enum ConnectionPathSelector {
    public static let lanBudget: Duration = .milliseconds(1500)
    public static let tailscaleBudget: Duration = .seconds(3)
    /// How long the USB step waits for the Host's listing on a wired interface.
    public static let usbListWait: Duration = .milliseconds(500)
    /// How long the Direct Wireless step browses peer-to-peer for the Host.
    public static let nearbyBudget: Duration = .seconds(4)
    /// How long a pre-warmed relay may wait, connected and unused, and still win. Past this it is replaced: the Host
    /// gives a relay path 10 s from attaching it to carry a QUIC session, so this leaves the handshake 4 s.
    public static let maxPrewarmAge: Duration = .seconds(6)

    /// One direct address to try, with the time it gets.
    public struct DirectStep: Equatable, Sendable {
        public var address: HostAddress
        public var budget: Duration

        public init(address: HostAddress, budget: Duration) {
            self.address = address
            self.budget = budget
        }
    }

    /// One nearby link to look for (`.usb` or `.peerToPeer`), with the time it gets.
    public struct LinkStep: Equatable, Sendable {
        public var kind: PacketPathInfo.Kind
        public var budget: Duration

        public init(kind: PacketPathInfo.Kind, budget: Duration) {
            self.kind = kind
            self.budget = budget
        }
    }

    /// One step of a plan: a nearby link or a direct address.
    public enum Step: Equatable, Sendable {
        case link(LinkStep)
        case address(DirectStep)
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

    /// Every step in the order tried: USB (`usb`: the Host is listed on a wired interface), the LAN addresses,
    /// Direct Wireless (`nearby`: reached over it before, or the user asked), then Tailscale, MagicDNS and any other
    /// kind. The addresses are `directPlan`'s (a cable needs no Wi-Fi, so USB doesn't depend on `network`).
    public static func plan(addresses: [HostAddress], network: NetworkSnapshot?, usb: Bool, nearby: Bool) -> [Step] {
        let direct = directPlan(addresses: addresses, network: network)
        let lanCount = direct.prefix { $0.address.kind == .lan }.count
        var steps: [Step] = []
        if usb { steps.append(.link(LinkStep(kind: .usb, budget: usbListWait))) }
        steps += direct.prefix(lanCount).map(Step.address)
        if nearby { steps.append(.link(LinkStep(kind: .peerToPeer, budget: nearbyBudget))) }
        steps += direct.dropFirst(lanCount).map(Step.address)
        return steps
    }

    /// The racers, injectable for tests.
    /// - `dialDirect`: reach the Host at an address within the budget (the selector also enforces it and cancels
    ///   the call); nil: it didn't answer.
    /// - `discardDirect`: a direct result that arrived after another path won.
    /// - `findLink`: a nearby link of the step's kind to the Host, found within the budget (enforced the same way);
    ///   nil: none. Nil closure: link steps are skipped.
    /// - `prewarmRelay`: an ICE session over the relay, connected; nil: no relay (or it failed). Nil closure: no relay.
    /// - `discardRelay`: an unused pre-warmed relay session: end it with `bye`.
    public struct Racers<Direct: Sendable, Relay: Sendable>: Sendable {
        public var dialDirect: @Sendable (HostAddress, Duration) async -> Direct?
        public var discardDirect: @Sendable (Direct) async -> Void
        public var findLink: (@Sendable (LinkStep) async -> LinkCandidate?)?
        public var prewarmRelay: (@Sendable () async -> Relay?)?
        public var discardRelay: @Sendable (Relay) async -> Void

        public init(dialDirect: @escaping @Sendable (HostAddress, Duration) async -> Direct?,
                    discardDirect: @escaping @Sendable (Direct) async -> Void = { _ in },
                    findLink: (@Sendable (LinkStep) async -> LinkCandidate?)? = nil,
                    prewarmRelay: (@Sendable () async -> Relay?)?,
                    discardRelay: @escaping @Sendable (Relay) async -> Void) {
            self.dialDirect = dialDirect
            self.discardDirect = discardDirect
            self.findLink = findLink
            self.prewarmRelay = prewarmRelay
            self.discardRelay = discardRelay
        }
    }

    public enum Outcome<Direct: Sendable, Relay: Sendable>: Sendable {
        case direct(HostAddress, Direct)
        /// A nearby link was found: dial it (`NWPacketTransport.dial`). `standbyRelay`: the pre-warmed relay, when it
        /// had already connected, handed over instead of discarded, since the listing is not yet the Host proven:
        /// the caller keeps it warm until the link's pinned session is up (then `discardRelay`s it, `bye`), or uses
        /// it if the link fails. Nil when the relay hadn't connected by then (it was cancelled and discarded).
        case link(LinkCandidate, standbyRelay: Relay?)
        case relay(Relay)
        /// Nothing answered.
        case failed
    }

    private enum Event<Direct: Sendable, Relay: Sendable>: Sendable {
        case direct(HostAddress, Direct)
        case link(LinkCandidate)
        case stepsExhausted
        case relay(Relay)
        case relayFailed
    }

    /// The M2 plan (direct addresses only): `select(plan:racers:)` over `.address` steps. Disfavored so an empty
    /// literal plan picks the `[Step]` overload; both give the same result for it.
    @_disfavoredOverload
    public static func select<Direct: Sendable, Relay: Sendable>(
        plan: [DirectStep], racers: Racers<Direct, Relay>,
        maxPrewarmAge: Duration = ConnectionPathSelector.maxPrewarmAge
    ) async -> Outcome<Direct, Relay> {
        await select(plan: plan.map(Step.address), racers: racers, maxPrewarmAge: maxPrewarmAge)
    }

    /// Races `plan`, walked in order, against the relay pre-warm and commits to one winner; every loser is
    /// cancelled, and any result a loser still produces is discarded (an unused ICE session sends `bye`). A relay
    /// that connected more than `maxPrewarmAge` before it would win is discarded too, and the relay pre-warms once
    /// more: the fresh one wins as soon as it connects. Returns once every racer has finished.
    public static func select<Direct: Sendable, Relay: Sendable>(
        plan: [Step], racers: Racers<Direct, Relay>,
        maxPrewarmAge: Duration = ConnectionPathSelector.maxPrewarmAge
    ) async -> Outcome<Direct, Relay> {
        await withTaskGroup(of: Event<Direct, Relay>.self) { group in
            group.addTask {
                for step in plan {
                    if Task.isCancelled { break }
                    switch step {
                    case .address(let direct):
                        let won = await withBudget(direct.budget, discard: racers.discardDirect) {
                            await racers.dialDirect(direct.address, direct.budget)
                        }
                        if let won { return .direct(direct.address, won) }
                    case .link(let link):
                        guard let findLink = racers.findLink else { continue }
                        let found = await withBudget(link.budget, discard: { _ in }) { await findLink(link) }
                        if let found { return .link(found) }
                    }
                }
                return .stepsExhausted
            }
            if let prewarm = racers.prewarmRelay {
                group.addTask { await prewarm().map { .relay($0) } ?? .relayFailed }
            }
            var winner: Outcome<Direct, Relay>?
            var heldRelay: Relay?
            var heldSince = ContinuousClock.now // when `heldRelay` connected
            var refreshed = false
            var stepsDone = false
            var relayDone = racers.prewarmRelay == nil
            for await event in group {
                switch event {
                case .direct(let address, let value):
                    stepsDone = true
                    if winner == nil {
                        winner = .direct(address, value)
                        group.cancelAll()
                    } else {
                        await racers.discardDirect(value)
                    }
                case .link(let candidate):
                    stepsDone = true
                    if winner == nil { // a found link holds nothing open: a late one is simply dropped
                        // A relay already connected stays warm until the link is authenticated (the caller's); one
                        // still connecting is cancelled now, and discarded below if it connects anyway.
                        winner = .link(candidate, standbyRelay: heldRelay)
                        heldRelay = nil
                        group.cancelAll()
                    }
                case .stepsExhausted:
                    stepsDone = true
                case .relay(let relay):
                    relayDone = true
                    if winner == nil, !Task.isCancelled {
                        heldRelay = relay
                        heldSince = .now
                    } else {
                        await racers.discardRelay(relay)
                    }
                case .relayFailed:
                    relayDone = true
                }
                if winner == nil, stepsDone, let relay = heldRelay {
                    heldRelay = nil
                    if !refreshed, let prewarm = racers.prewarmRelay, ContinuousClock.now - heldSince > maxPrewarmAge,
                       !Task.isCancelled {
                        // Stale: the Host has dropped its side, or is about to. A fresh one gets the whole window.
                        refreshed = true
                        relayDone = false
                        await racers.discardRelay(relay)
                        group.addTask { await prewarm().map { .relay($0) } ?? .relayFailed }
                    } else {
                        winner = .relay(relay)
                        group.cancelAll()
                    }
                } else if winner == nil, stepsDone, relayDone {
                    winner = .failed
                }
            }
            if let relay = heldRelay { await racers.discardRelay(relay) } // a direct address won while it waited
            return winner ?? .failed
        }
    }

    /// One attempt (a direct dial, a link search), cut off at its budget (the attempt is cancelled; a result after
    /// that is discarded).
    private static func withBudget<Value: Sendable>(
        _ budget: Duration, discard: @escaping @Sendable (Value) async -> Void,
        _ attempt: @escaping @Sendable () async -> Value?
    ) async -> Value? {
        await withTaskGroup(of: BudgetLeg<Value>.self) { group in
            group.addTask { .attempt(await attempt()) }
            group.addTask {
                try? await Task.sleep(for: budget)
                return .timeout
            }
            var result: Value?
            var decided = false
            for await leg in group {
                switch leg {
                case .attempt(let value):
                    if !decided, !Task.isCancelled {
                        decided = true
                        result = value
                    } else if let value {
                        await discard(value) // past the budget, or the race is over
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

private enum BudgetLeg<Value: Sendable>: Sendable {
    case attempt(Value?)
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
            /// A nearby link (USB, Direct Wireless): the controller runs over `NWPacketTransport.dial(candidate)`.
            /// Keep the candidate to `DirectLinks.refuse` it if the session fails to come up.
            case link(LinkCandidate)
            case relay(ICESession)
        }

        /// Not started: set its callbacks, then `start()`. A relay or link controller owns its packet path (a
        /// relay's teardown sends `bye`; a link's cancels its connection).
        public let controller: ViewerController
        public let route: Route
        /// A link's warm fallback: the pre-warmed relay session, already connected when the link was found (nil for
        /// a direct address or a relay, and when the relay hadn't connected yet). The link is only a listing until
        /// `controller`'s pinned QUIC handshake completes: once it is ready, `discardStandbyRelay()` (`bye`); if it
        /// fails instead, `standbyController(…)` runs the session over this relay at once, without signaling again.
        public let standbyRelay: ICESession?

        init(controller: ViewerController, route: Route, standbyRelay: ICESession? = nil) {
            self.controller = controller
            self.route = route
            self.standbyRelay = standbyRelay
        }

        /// Ends the standby relay with `bye` (its TURN credentials revoked): the link's session is up. Nothing
        /// without one.
        public func discardStandbyRelay() {
            standbyRelay?.close()
        }

        /// A new (unstarted) controller over the standby relay, for when the link fails to come up: pinned to
        /// `fingerprint` like the first. Nil without a standby, or when its path has ended (it is closed, `bye`).
        @MainActor
        public func standbyController(fingerprint: String, identity: SecIdentity?,
                                      videoDecoders: ViewerVideoDecoders = .videoToolbox(av1: false),
                                      deviceName: String = ViewerSession.computerName) -> ViewerController? {
            guard let standbyRelay else { return nil }
            return ConnectionPathSelector.controller(overRelay: standbyRelay, fingerprint: fingerprint,
                                                     identity: identity, videoDecoders: videoDecoders,
                                                     deviceName: deviceName)
        }
    }

    /// An (unstarted) controller over a connected relay session, pinned to `fingerprint`; nil, with the session
    /// closed (`bye`), when its path has already ended.
    @MainActor
    public static func controller(overRelay session: ICESession, fingerprint: String, identity: SecIdentity?,
                                  videoDecoders: ViewerVideoDecoders = .videoToolbox(av1: false),
                                  deviceName: String = ViewerSession.computerName) -> ViewerController? {
        guard let path = session.transport, !path.isCancelled else {
            session.close()
            return nil
        }
        return ViewerController(path: path, fingerprint: fingerprint, identity: identity,
                                videoDecoders: videoDecoders, deviceName: deviceName)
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

    /// Which link steps a plan to `record` gets: USB when `links` lists the Host on a wired interface now; Direct
    /// Wireless when `nearby` says so (nil: reached over it before, or the user asked to search nearby). None
    /// without `links`.
    @MainActor
    static func linkSteps(links: DirectLinks?, record: HostRecordV1, nearbyName: String?,
                          nearby: Bool?) -> (usb: Bool, nearby: Bool) {
        guard let links else { return (false, false) }
        return (links.usbCandidate(for: record, nearbyName: nearbyName) != nil,
                nearby ?? (links.isRememberedP2P(fp: record.fp) || links.askedNearby))
    }

    /// Selects a path to `record` and builds its (unstarted) `ViewerController`; nil when nothing answered.
    /// - `links`: the Viewer's nearby links. With them the plan starts with USB when the Host is listed on a wired
    ///   interface now, and includes Direct Wireless after the LAN addresses when `nearby` says so (nil: when this
    ///   Host was reached over it before, `DirectLinks.rememberP2P`, or the user asked to search nearby). Without
    ///   them, the M2 plan: direct addresses only.
    /// - `nearbyName`: the Nearby row the user chose, for matching the Host's USB listing by service name.
    @MainActor
    public static func makeController(
        record: HostRecordV1, identity: SecIdentity?, network: NetworkSnapshot?, relay: RelayDialConfiguration?,
        links: DirectLinks? = nil, nearbyName: String? = nil, nearby: Bool? = nil,
        deviceName: String = ViewerSession.computerName, videoDecoders: ViewerVideoDecoders = .videoToolbox(av1: false)
    ) async -> Selection? {
        var racers = viewerRacers(hostFingerprint: record.fp, deviceName: deviceName, relay: relay)
        if let links {
            racers.findLink = { step in
                await links.waitForCandidate(step.kind, record: record, nearbyName: nearbyName, budget: step.budget)
            }
        }
        let wanted = linkSteps(links: links, record: record, nearbyName: nearbyName, nearby: nearby)
        let steps = plan(addresses: record.addrs, network: network, usb: wanted.usb, nearby: wanted.nearby)
        switch await select(plan: steps, racers: racers) {
        case .direct(let address, _):
            let controller = ViewerController(host: address.host, port: address.port, fingerprint: record.fp,
                                              identity: identity, videoDecoders: videoDecoders,
                                              deviceName: deviceName)
            return Selection(controller: controller, route: .direct(address))
        case .link(let candidate, let standby):
            // The QUIC handshake's pin on `record.fp` is the identity check; the session owns the path from here.
            // Until it passes, a relay that had already connected stays warm beside it.
            let controller = ViewerController(path: NWPacketTransport.dial(candidate), fingerprint: record.fp,
                                              identity: identity, videoDecoders: videoDecoders,
                                              deviceName: deviceName)
            let warm = standby.flatMap { session -> ICESession? in
                guard let path = session.transport, !path.isCancelled else {
                    session.close()
                    return nil
                }
                return session
            }
            return Selection(controller: controller, route: .link(candidate), standbyRelay: warm)
        case .relay(let session):
            guard let controller = controller(overRelay: session, fingerprint: record.fp, identity: identity,
                                              videoDecoders: videoDecoders, deviceName: deviceName) else {
                return nil
            }
            return Selection(controller: controller, route: .relay(session))
        case .failed:
            return nil
        }
    }
}
