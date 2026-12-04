// darko-display (MIT). The Host's Direct Wireless (AWDL) listener (M3 blueprint §3.1, §3.3).
//
// AWDL hurts jitter for every session on the radio, and the kernel turns it on for a peer-to-peer Bonjour
// registration and off about 30 s after none remain. So the setting is off by default, and when it's on the listener
// and its `_darko-p2p._udp` registration exist only while the Host has no session, or its session is itself AWDL
// (the Host allows one session: advertising during a LAN or USB session gains nothing and costs it jitter).
//
// An idle advertisement re-registers every 15 minutes (`idleRotationInterval`) with a fresh random instance name and
// tag nonce, so a Mac left on with the setting on doesn't broadcast one identity for days; never during a session or
// the pairing window (a rotation due then waits for its end). A listener that fails (`.failed`: Wi-Fi off,
// mDNSResponder gone) goes down at once and is retried after 5 s, doubling to 60 s, while it should exist.
//
// - `LinkScope`: which endpoints and interfaces are peer-to-peer (awdl*, llw*; both report `.wifi` like en0, so
//   only the name tells them apart).
// - `DirectWirelessHostCore`: the pure lifecycle and admission rules, driven with explicit times.
// - `DirectWirelessHost` (macOS): the core around a real `NWListener`, handing accepted connections to the Host as
//   `NWPacketTransport`s. The app glue (Apps/MacHost/HostDirect.swift) wires its hooks to `HostControls`.
import DarkoSync
// Foundation is public API only in the macOS listener (`UserDefaults`); iOS uses it internally, and an unused
// `public import` is a warning (an error here).
#if os(macOS)
public import Foundation
#else
import Foundation
#endif
public import GlassActTransport
public import Network
#if os(macOS)
import SystemConfiguration
#endif

// MARK: - Peer-to-peer scope (pure)

public enum LinkScope {
    /// awdl0 (AWDL) and llw0 (low-latency WLAN) are the peer-to-peer interfaces.
    public static func isPeerToPeer(interfaceName: String) -> Bool {
        interfaceName.hasPrefix("awdl") || interfaceName.hasPrefix("llw")
    }

    /// Whether `endpoint` is a peer reached over a peer-to-peer interface (`fe80::1%awdl0.5000`: yes; `%en0`,
    /// `127.0.0.1`: no). The Host's listener cancels anything else: the LAN belongs to the QUIC listener.
    public static func isPeerToPeer(endpoint: NWEndpoint) -> Bool {
        scope(of: endpoint).map(isPeerToPeer(interfaceName:)) ?? false
    }

    /// The interface an endpoint's address is scoped to: the address's own interface, else the text after `%`.
    public static func scope(of endpoint: NWEndpoint) -> String? {
        switch endpoint {
        case .hostPort(let host, _):
            return scope(of: host)
        case .service(_, _, _, let interface):
            return interface?.name
        default:
            return scope(text: endpoint.debugDescription)
        }
    }

    public static func scope(of host: NWEndpoint.Host) -> String? {
        switch host {
        case .ipv6(let address):
            return address.interface?.name ?? scope(text: "\(address)")
        case .ipv4(let address):
            return address.interface?.name ?? scope(text: "\(address)")
        case .name(let name, let interface):
            return interface?.name ?? scope(text: name)
        @unknown default:
            return scope(text: "\(host)")
        }
    }

    /// The interface name after `%` (`"fe80::1%awdl0.5000"` → `"awdl0"`, `"[fe80::1%llw0]:5000"` → `"llw0"`).
    public static func scope(text: String) -> String? {
        guard let percent = text.firstIndex(of: "%") else { return nil }
        let name = text[text.index(after: percent)...].prefix { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return name.isEmpty ? nil : String(name)
    }

    /// The endpoint's address is link-local (`fe80::/10`, `169.254/16`); a `.name` endpoint isn't.
    public static func isLinkLocal(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv6(let address): return address.isLinkLocal
        case .ipv4(let address): return address.isLinkLocal
        default: return false
        }
    }
}

// MARK: - Lifecycle and admission (pure)

/// The Direct Wireless Host's rules, as a value driven with explicit times. Every mutation returns what to do.
public struct DirectWirelessHostCore: Sendable, Equatable {
    /// A dropped AWDL registration re-advertised within milliseconds left a stale record for minutes; 0.25 s or more
    /// cleared it. Every (re)advertisement waits this long.
    public static let advertiseDelay: Duration = .milliseconds(1500)
    /// AWDL paths pending without a session: they share `QUICServer.maxPaths = 4` with ICE, which keeps two.
    public static let maxPendingPaths = 2
    /// "Allow New Devices Over Direct Wireless (5 min)".
    public static let pairingWindow: Duration = .seconds(300)
    /// An idle listener's age at which it re-registers with a fresh random name and tag (down, `advertiseDelay`,
    /// up), so a passive listener can't follow a Mac left advertising from place to place.
    public static let idleRotationInterval: Duration = .seconds(900)
    /// A failed listener's first retry; each further consecutive failure doubles it, up to `failureRetryMax`.
    public static let failureRetryBase: Duration = .seconds(5)
    public static let failureRetryMax: Duration = .seconds(60)
    /// The TXT `n` value's limit (a DNS-SD TXT value stays short).
    public static let maxComputerNameBytes = 63

    public enum Session: Sendable, Equatable {
        case none
        case live(PacketPathInfo.Kind)
    }

    public enum Action: Sendable, Equatable {
        /// Build the listener and register the service (`pairing`: with `p=1` and `n`).
        case startListener(pairing: Bool)
        /// Cancel the listener (and so its registration).
        case stopListener
        /// The setting went off during an AWDL session: end it too (its socket keeps AWDL up otherwise).
        case cancelLiveSession
    }

    public enum Rejection: Sendable, Equatable {
        /// No listener should be up (off, or a non-AWDL session is live).
        case notListening
        /// The peer isn't on awdl*/llw*.
        case notPeerToPeer
        /// `maxPendingPaths` AWDL paths are already waiting for a session.
        case pendingCap
    }

    public enum Admission: Sendable, Equatable {
        /// The pairing window is open: `HostControls.attachLocalPath` (`.local`: approval prompt, sign-in).
        case attachLocal
        /// Approved keys only, no prompt: `HostControls.attachRemotePath` (`.remotePinnedOnly`).
        case attachRemote
        case reject(Rejection)
    }

    public let delay: Duration
    public let rotationInterval: Duration
    public let retryBase: Duration
    public let retryMax: Duration
    public private(set) var enabled = false
    public private(set) var session = Session.none
    /// A listener is up (asked for by the last `.startListener`, and not failed since).
    public private(set) var listening = false
    /// The pending (re)advertisement (after the delay, or a failure's backoff).
    public private(set) var advertiseAt: ContinuousClock.Instant?
    public private(set) var pairingUntil: ContinuousClock.Instant?
    /// When the up listener's name and tag are due to rotate (`rotationInterval` after it started). Acted on only
    /// while idle with the pairing window closed (`rotationDue`); a rotation due during either waits for its end.
    public private(set) var rotateAt: ContinuousClock.Instant?
    /// Consecutive listener failures: the retry backoff's step. Back to 0 on a toggle, a session, or a listener that
    /// lasted until its rotation.
    public private(set) var failures = 0

    /// - Parameters: the defaults; tests shorten them.
    public init(advertiseDelay: Duration = DirectWirelessHostCore.advertiseDelay,
                idleRotationInterval: Duration = DirectWirelessHostCore.idleRotationInterval,
                failureRetryBase: Duration = DirectWirelessHostCore.failureRetryBase,
                failureRetryMax: Duration = DirectWirelessHostCore.failureRetryMax) {
        delay = advertiseDelay
        rotationInterval = idleRotationInterval
        retryBase = failureRetryBase
        retryMax = failureRetryMax
    }

    /// A listener should exist: on, and idle or in an AWDL session.
    public var wantsListener: Bool {
        enabled && (session == .none || session == .live(.peerToPeer))
    }

    public func isPairingOpen(at now: ContinuousClock.Instant) -> Bool {
        pairingUntil.map { now < $0 } ?? false
    }

    /// When `tick` next has something to do.
    public var nextDeadline: ContinuousClock.Instant? {
        [advertiseAt, pairingUntil, rotationDue].compactMap(\.self).min()
    }

    /// `rotateAt` while a rotation may happen: listening, no session, the pairing window closed.
    public var rotationDue: ContinuousClock.Instant? {
        listening && session == .none && pairingUntil == nil ? rotateAt : nil
    }

    /// The wait before retrying after `failures` consecutive failures: `retryBase`, doubling, at most `retryMax`
    /// (5, 10, 20, 40, 60, 60 … s).
    public func retryDelay(afterFailures failures: Int) -> Duration {
        var wait = retryBase
        var doublings = failures - 1
        while doublings > 0, wait < retryMax {
            wait = wait * 2
            doublings -= 1
        }
        return min(wait, retryMax)
    }

    public mutating func setEnabled(_ on: Bool, now: ContinuousClock.Instant) -> [Action] {
        guard on != enabled else { return [] }
        enabled = on
        failures = 0
        if on {
            pairingUntil = nil
            if wantsListener, !listening { advertiseAt = now + delay }
            return []
        }
        advertiseAt = nil
        pairingUntil = nil
        var actions = stopListening()
        if session == .live(.peerToPeer) { actions.append(.cancelLiveSession) }
        return actions
    }

    /// A session began on a path of `kind`; unless it's AWDL, the listener goes down (and a failed one's retry is
    /// off). An AWDL session's listener stays up and keeps its name and tag until the session ends.
    public mutating func sessionBegan(kind: PacketPathInfo.Kind, now: ContinuousClock.Instant) -> [Action] {
        session = .live(kind)
        failures = 0
        guard !wantsListener else { return [] }
        advertiseAt = nil
        return stopListening()
    }

    /// The session ended: re-advertise after the delay. An AWDL session's listener is still up; if its rotation came
    /// due during the session, it rotates now.
    public mutating func sessionEnded(now: ContinuousClock.Instant) -> [Action] {
        session = .none
        if wantsListener, !listening, advertiseAt == nil { advertiseAt = now + delay }
        return rotateIfDue(now: now)
    }

    /// The listener failed (`.failed`: Wi-Fi off, mDNSResponder gone, a registration error) or couldn't be built:
    /// down at once, and retried after `retryDelay` (never sooner than the advertise delay) while one should exist.
    /// Turning off or a non-AWDL session ends the retries. A listener already down (a late report) changes nothing.
    public mutating func advertiserFailed(at now: ContinuousClock.Instant) -> [Action] {
        guard listening else { return [] }
        let actions = stopListening()
        failures += 1
        if wantsListener { advertiseAt = now + max(delay, retryDelay(afterFailures: failures)) }
        return actions
    }

    /// Opens the 5-minute pairing window (only while on): the listener re-registers with `p=1` and `n`.
    public mutating func openPairingWindow(now: ContinuousClock.Instant) -> [Action] {
        guard enabled else { return [] }
        pairingUntil = now + Self.pairingWindow
        return restart(now: now)
    }

    public mutating func closePairingWindow(now: ContinuousClock.Instant) -> [Action] {
        guard pairingUntil != nil else { return [] }
        pairingUntil = nil
        return restart(now: now)
    }

    /// Timers: the pairing window's expiry, then a due idle rotation, then a due advertisement.
    public mutating func tick(now: ContinuousClock.Instant) -> [Action] {
        var actions: [Action] = []
        if let until = pairingUntil, now >= until {
            pairingUntil = nil
            actions += restart(now: now)
        }
        actions += rotateIfDue(now: now)
        if let at = advertiseAt, now >= at {
            advertiseAt = nil
            if wantsListener, !listening {
                listening = true
                rotateAt = now + rotationInterval
                actions.append(.startListener(pairing: isPairingOpen(at: now)))
            }
        }
        return actions
    }

    /// How a connection the listener accepted is admitted. `openPaths`: AWDL paths handed to the Host that are still
    /// open (the live AWDL session's among them).
    public func admit(isPeerToPeer: Bool, openPaths: Int, now: ContinuousClock.Instant) -> Admission {
        guard listening, wantsListener else { return .reject(.notListening) }
        guard isPeerToPeer else { return .reject(.notPeerToPeer) }
        let pending = openPaths - (session == .live(.peerToPeer) ? 1 : 0)
        guard pending < Self.maxPendingPaths else { return .reject(.pendingCap) }
        return isPairingOpen(at: now) ? .attachLocal : .attachRemote
    }

    /// Down now, up again after the delay (the TXT changed: a new random name and nonce).
    private mutating func restart(now: ContinuousClock.Instant) -> [Action] {
        let actions = stopListening()
        if wantsListener { advertiseAt = now + delay }
        return actions
    }

    /// The idle listener's name and tag are due: re-register (down now, up after the delay with fresh ones). It
    /// lasted its whole interval, so the failure backoff starts over.
    private mutating func rotateIfDue(now: ContinuousClock.Instant) -> [Action] {
        guard let at = rotationDue, now >= at else { return [] }
        failures = 0
        return restart(now: now)
    }

    private mutating func stopListening() -> [Action] {
        rotateAt = nil
        guard listening else { return [] }
        listening = false
        return [.stopListener]
    }

    // MARK: Advertisement

    /// `v=1`, `t=<tag>`; while pairing also `p=1` and `n=<computer name, ≤ 63 bytes>`.
    public static func txtRecord(fingerprint: String, nonce: [UInt8], pairing: Bool,
                                 computerName: String) -> [String: String] {
        var txt = ["v": "1", "t": P2PTag.make(fingerprint: fingerprint, nonce: nonce)]
        if pairing {
            txt["p"] = "1"
            txt["n"] = truncated(computerName, maxBytes: maxComputerNameBytes)
        }
        return txt
    }

    /// `"Darko " + 6 random [a-z0-9]`: the instance name never names the Mac.
    public static func instanceName(using generator: inout some RandomNumberGenerator) -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return "Darko " + String((0..<6).map { _ in alphabet.randomElement(using: &generator)! })
    }

    /// `text` cut to at most `maxBytes` of UTF-8 on a character boundary.
    public static func truncated(_ text: String, maxBytes: Int) -> String {
        var out = ""
        var bytes = 0
        for character in text {
            let size = String(character).utf8.count
            guard bytes + size <= maxBytes else { break }
            out.append(character)
            bytes += size
        }
        return out
    }
}

#if os(macOS)

// MARK: - The listener (macOS Host)

/// One Direct Wireless advertisement: a listener plus its Bonjour registration. The real one is
/// `NWListenerAdvertiser`; tests inject a fake (a real one would turn AWDL on on the test machine).
@MainActor public protocol DirectWirelessAdvertiser: AnyObject {
    /// Listen and register `name` / `txt`; every accepted connection goes to `accept`, unstarted. If the listener
    /// later fails (`.failed`), `onFailed` gets the reason (on any thread), once; never after `stop()`.
    func start(name: String, txt: [String: String], accept: @escaping @MainActor (NWConnection) -> Void,
               onFailed: @escaping @Sendable (String) -> Void) throws
    /// Cancel the listener (and its registration). Idempotent.
    func stop()
}

/// `_darko-p2p._udp` on peer-to-peer interfaces only: UDP, `includePeerToPeer`, wired, cellular, loopback and other
/// interfaces prohibited (awdl0 and llw0 type as `.wifi`), an ephemeral port (Viewers resolve the SRV record).
@MainActor public final class NWListenerAdvertiser: DirectWirelessAdvertiser {
    private var listener: NWListener?

    public init() {}

    public func start(name: String, txt: [String: String], accept: @escaping @MainActor (NWConnection) -> Void,
                      onFailed: @escaping @Sendable (String) -> Void) throws {
        stop()
        let parameters = NWParameters.udp
        parameters.includePeerToPeer = true
        parameters.serviceClass = .interactiveVideo
        parameters.prohibitedInterfaceTypes = [.wiredEthernet, .cellular, .loopback, .other]
        let listener = try NWListener(using: parameters)
        listener.service = NWListener.Service(name: name, type: DirectWirelessHost.serviceType, domain: nil,
                                              txtRecord: NWTXTRecord(txt))
        listener.newConnectionHandler = { connection in
            MainActor.assumeIsolated { accept(connection) } // started on .main
        }
        // `.failed` is final (Wi-Fi off, mDNSResponder gone, a registration error); `.waiting` recovers by itself.
        listener.stateUpdateHandler = { state in
            if case .failed(let error) = state { onFailed("\(error)") }
        }
        listener.start(queue: .main)
        self.listener = listener
    }

    public func stop() {
        listener?.newConnectionHandler = nil
        listener?.stateUpdateHandler = nil
        listener?.cancel()
        listener = nil
    }
}

/// The Host's Direct Wireless coordinator (main thread). The app calls `start()` at launch, `sessionBegan(kind:)` /
/// `sessionEnded()` from its session hooks, and the menu's `setEnabled` / `openPairingWindow`.
@MainActor public final class DirectWirelessHost {
    public nonisolated static let serviceType = "_darko-p2p._udp"
    /// `UserDefaults` Bool, default false.
    public nonisolated static let enabledDefaultsKey = "DarkoDirect.hostEnabled"

    public struct Hooks {
        /// Pairing window open: `HostControls.attachLocalPath` (`.local`).
        public var attachLocalPath: @MainActor (any PacketTransport) -> Void
        /// Otherwise: `HostControls.attachRemotePath` (`.remotePinnedOnly`).
        public var attachRemotePath: @MainActor (any PacketTransport) -> Void
        /// The setting went off during an AWDL session: end that session.
        public var cancelLiveSession: @MainActor () -> Void
        /// Log lines.
        public var onStatus: @MainActor (String) -> Void

        public init(attachLocalPath: @escaping @MainActor (any PacketTransport) -> Void,
                    attachRemotePath: @escaping @MainActor (any PacketTransport) -> Void,
                    cancelLiveSession: @escaping @MainActor () -> Void,
                    onStatus: @escaping @MainActor (String) -> Void = { _ in }) {
            self.attachLocalPath = attachLocalPath
            self.attachRemotePath = attachRemotePath
            self.cancelLiveSession = cancelLiveSession
            self.onStatus = onStatus
        }
    }

    public private(set) var core: DirectWirelessHostCore
    /// The advertised instance name and TXT while listening.
    public private(set) var advertisedName: String?
    public private(set) var advertisedTXT: [String: String] = [:]

    private let fingerprint: String
    private let hooks: Hooks
    private let defaults: UserDefaults
    private let computerName: @MainActor () -> String
    private let advertiser: any DirectWirelessAdvertiser
    private var paths: [WeakPath] = []
    private var wake: Task<Void, Never>?
    private var started = false
    /// Bumped at every listener start and stop: a failure reported by a listener since replaced is stale.
    private var generation = 0

    /// - Parameters:
    ///   - fingerprint: the Host's key fingerprint (the TXT tag's key).
    ///   - computerName: the name a pairing window advertises (default: the Mac's computer name).
    ///   - advertiseDelay, idleRotationInterval, failureRetryBase, failureRetryMax: `DirectWirelessHostCore`'s
    ///     timings (tests shorten them).
    public init(fingerprint: String, hooks: Hooks, defaults: UserDefaults = .standard,
                advertiseDelay: Duration = DirectWirelessHostCore.advertiseDelay,
                idleRotationInterval: Duration = DirectWirelessHostCore.idleRotationInterval,
                failureRetryBase: Duration = DirectWirelessHostCore.failureRetryBase,
                failureRetryMax: Duration = DirectWirelessHostCore.failureRetryMax,
                computerName: @escaping @MainActor () -> String = DirectWirelessHost.localComputerName,
                advertiser: any DirectWirelessAdvertiser = NWListenerAdvertiser()) {
        self.fingerprint = HostRecordV1.canonicalFingerprint(fingerprint)
        self.hooks = hooks
        self.defaults = defaults
        self.computerName = computerName
        self.advertiser = advertiser
        core = DirectWirelessHostCore(advertiseDelay: advertiseDelay, idleRotationInterval: idleRotationInterval,
                                      failureRetryBase: failureRetryBase, failureRetryMax: failureRetryMax)
    }

    /// The persisted setting.
    public var isEnabled: Bool { defaults.bool(forKey: Self.enabledDefaultsKey) }
    public var isPairingWindowOpen: Bool { core.isPairingOpen(at: .now) }

    /// Launch: applies the persisted setting.
    public func start() {
        guard !started else { return }
        started = true
        apply(core.setEnabled(isEnabled, now: .now))
    }

    public func stop() {
        started = false
        apply(core.setEnabled(false, now: .now))
    }

    /// The menu's "Direct Wireless Connection" checkmark (persisted).
    public func setEnabled(_ on: Bool) {
        defaults.set(on, forKey: Self.enabledDefaultsKey)
        guard started else { return }
        apply(core.setEnabled(on, now: .now))
    }

    /// "Allow New Devices Over Direct Wireless (5 min)".
    public func openPairingWindow() {
        apply(core.openPairingWindow(now: .now))
    }

    public func closePairingWindow() {
        apply(core.closePairingWindow(now: .now))
    }

    public func sessionBegan(kind: PacketPathInfo.Kind) {
        apply(core.sessionBegan(kind: kind, now: .now))
    }

    public func sessionEnded() {
        apply(core.sessionEnded(now: .now))
    }

    /// A connection the listener accepted (internal: the advertiser calls it; tests feed it).
    func accept(_ connection: NWConnection) {
        paths.removeAll { $0.path.map(\.isCancelled) ?? true }
        let endpoint = connection.endpoint
        switch core.admit(isPeerToPeer: LinkScope.isPeerToPeer(endpoint: endpoint), openPaths: paths.count,
                          now: .now) {
        case .reject(let why):
            hooks.onStatus("direct wireless: \(endpoint.debugDescription) refused (\(why))")
            connection.cancel()
        case .attachLocal:
            let path = NWPacketTransport(accepted: connection, kind: .peerToPeer)
            paths.append(WeakPath(path: path))
            hooks.onStatus("direct wireless: \(endpoint.debugDescription) attached (pairing window)")
            hooks.attachLocalPath(path)
        case .attachRemote:
            let path = NWPacketTransport(accepted: connection, kind: .peerToPeer)
            paths.append(WeakPath(path: path))
            hooks.onStatus("direct wireless: \(endpoint.debugDescription) attached (approved keys only)")
            hooks.attachRemotePath(path)
        }
    }

    /// The listener `generation` failed (the advertiser's report, hopped to the main actor).
    func advertiserFailed(_ reason: String, generation: Int) {
        guard generation == self.generation else { return } // a listener since stopped or replaced
        apply(failed(reason))
    }

    /// The core's answer to a failure, logged with the retry's wait.
    private func failed(_ reason: String) -> [DirectWirelessHostCore.Action] {
        let now = ContinuousClock.now
        let actions = core.advertiserFailed(at: now)
        let retry = core.advertiseAt.map { "; retrying in \($0 - now)" } ?? ""
        hooks.onStatus("direct wireless: listener failed: \(reason)\(retry)")
        return actions
    }

    private func apply(_ actions: [DirectWirelessHostCore.Action]) {
        var queue = actions
        var next = 0
        while next < queue.count {
            let action = queue[next]
            next += 1
            switch action {
            case .startListener(let pairing):
                // A fresh random name and nonce at every registration (launch, session end, pairing, rotation).
                var generator = SystemRandomNumberGenerator()
                let name = DirectWirelessHostCore.instanceName(using: &generator)
                let txt = DirectWirelessHostCore.txtRecord(
                    fingerprint: fingerprint,
                    nonce: (0..<P2PTag.nonceBytes).map { _ in UInt8.random(in: 0...255, using: &generator) },
                    pairing: pairing, computerName: computerName())
                generation += 1
                let listener = generation
                do {
                    try advertiser.start(
                        name: name, txt: txt,
                        accept: { [weak self] connection in self?.accept(connection) },
                        onFailed: { [weak self] reason in
                            Task { @MainActor in self?.advertiserFailed(reason, generation: listener) }
                        })
                    advertisedName = name
                    advertisedTXT = txt
                    hooks.onStatus("direct wireless: advertising \(name)\(pairing ? " (pairing window)" : "")")
                } catch {
                    queue += failed("\(error)")
                }
            case .stopListener:
                generation += 1
                advertiser.stop()
                advertisedName = nil
                advertisedTXT = [:]
                hooks.onStatus("direct wireless: listener down")
            case .cancelLiveSession:
                hooks.onStatus("direct wireless: turned off; ending the AWDL session")
                hooks.cancelLiveSession()
            }
        }
        scheduleWake()
    }

    private func scheduleWake() {
        wake?.cancel()
        guard let deadline = core.nextDeadline else { return }
        wake = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled, let self else { return }
            self.apply(self.core.tick(now: .now))
        }
    }

    /// The Mac's computer name ("Alex’s MacBook Pro").
    public static func localComputerName() -> String {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? Host.current().localizedName ?? "Mac"
    }

    private struct WeakPath {
        weak var path: NWPacketTransport?
    }
}

#endif
