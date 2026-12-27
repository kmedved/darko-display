// The input freshness lease's two state machines (`DarkoFeatures.inputLease`; wire in DarkoWireInputLease.swift).
// Pure and deterministic: every clock reading is passed in (`nowUS`, the caller's monotonic microsecond clock; the
// Host's and the Viewer's clocks are never compared), and nothing here imports GlassAct or UIKit.
//
// Two limits. `maxAgeMs`, the lease's age limit, measures silence: the Viewer's own pause (from receipt), the
// held-input watchdog, and which lease echoes count. A stamped INPUT (or resync, or menu press) is admitted for
// `maxAgeMs + transitHeadroomMs` from issue: the Viewer may stamp with a lease up to `maxAgeMs` old by its receipt,
// and the input still has to travel. A click queued in a blackout is seconds old, and another generation's is refused
// whatever its age.
//
// Scope: gesture-timed pointer and key events (`INPUT`) and menu presses (`MENUBAR_INVOKE`), whose delayed replay
// after a blackout would click or type on a changed screen. Session controls (`DISPLAY_SELECT`, `WINDOW_SELECT`,
// `FIDELITY_SET`, `CURTAIN_SET`, `WINDOW_AA_SET`, `CLIPBOARD_SET`) are idempotent choices, not blind spatial gestures,
// and are not stamped.

public extension DarkoFeatures {
    /// Both peers agree that PAUSE_HINT closes the input lease until the Viewer resumes the picture. (Bits 13 and 14
    /// belong to other features.)
    static let pausesInputLease = DarkoFeatures(rawValue: 1 << 15)
}

/// Glass Act INPUT kinds as the lease sees them: the low 7 bits (0x80 marks agent input). Key events carry the key code
/// in `x` and CGEventFlags in `a`; button events the click count in `a` and the button in `b`. The gate doesn't track
/// kinds 4 and 7, the scrolls without phases.
public enum DarkoInputKind {
    public static let move: UInt8 = 1
    public static let buttonDown: UInt8 = 2
    public static let buttonUp: UInt8 = 3
    public static let keyDown: UInt8 = 5
    public static let keyUp: UInt8 = 6
    /// A trackpad scroll with its gesture's phases (Glass Act's `PhasedScroll`): `a` = dx i16, dy i16;
    /// `b` = phase u8 (1 began, 2 changed, 3 ended, 4 cancelled, 5 may begin, 6 stationary), momentum u8 (1 began,
    /// 2 changed, 3 ended, 4 cancelled), 16 reserved bits. Not a release: its gesture is let go of with the rest.
    public static let phasedScroll: UInt8 = 8
    public static let agentFlag: UInt8 = 0x80

    /// The kind without the agent flag.
    public static func base(_ kind: UInt8) -> UInt8 { kind & ~agentFlag }
    /// A button up or a key up (`INPUT_STAMP.isRelease`).
    public static func isRelease(_ kind: UInt8) -> Bool {
        let k = base(kind)
        return k == buttonUp || k == keyUp
    }
}

/// An INPUT the Host makes up to let go of something this session pressed. The caller injects these, in order, exactly
/// as it would an accepted INPUT.
public struct SyntheticRelease: Equatable, Sendable, CustomStringConvertible {
    public var kind: UInt8
    public var x: Int
    public var y: Int
    public var a: Int
    public var b: Int

    public static func buttonUp(button: Int, x: Int, y: Int, clicks: Int) -> SyntheticRelease {
        SyntheticRelease(kind: DarkoInputKind.buttonUp, x: x, y: y, a: clicks, b: button)
    }

    public static func keyUp(keyCode: Int) -> SyntheticRelease {
        SyntheticRelease(kind: DarkoInputKind.keyUp, x: keyCode, y: 0, a: 0, b: 0)
    }

    /// The end of an open trackpad scroll gesture (kind 8, no delta): the fingers' gesture cancelled (phase 4), or
    /// its momentum ended (momentum 3).
    public static func scrollGestureEnd(momentum: Bool, x: Int, y: Int) -> SyntheticRelease {
        SyntheticRelease(kind: DarkoInputKind.phasedScroll, x: x, y: y, a: 0, b: momentum ? 3 << 8 : 4)
    }

    public var description: String { "k\(kind)(\(x),\(y),\(a),\(b))" }
}

// MARK: - Host

/// Why the Host refused an INPUT. The raw value is its name in the session logs (`in_drop_<name>`).
public enum HostInputDropReason: String, Sendable, CaseIterable {
    /// No `INPUT_STAMP` came ahead of it.
    case missingStamp = "missing_stamp"
    /// The stamp's `isRelease` disagrees with the INPUT's kind.
    case mismatchedStamp = "mismatched_stamp"
    /// Stamped in a generation the Host has since invalidated (or never issued).
    case staleGeneration = "stale_gen"
    /// A token this generation never issued, or one so old it has left the history.
    case unknownToken = "unknown_token"
    /// Older than its admission limit by the Host's clock, measured from issue.
    case expired
    /// The generation is new and the Viewer has not resynced on it yet.
    case awaitingResync = "awaiting_resync"
    /// A valid stamp, but an up for a button or key this session never pressed (or already let go of).
    case orphanRelease = "orphan_release"
    /// A press past `HostInputLeaseGate.maxHeldButtons` or `maxHeldKeys`: never tracked, never injected.
    case tooManyHeld = "too_many_held"
    /// The peer may only watch (a View Only key): refused before the gate tracks anything (`refuseViewOnly()`).
    case viewOnly = "view_only"
}

/// What the Host does with one INPUT.
public enum HostInputDecision: Equatable, Sendable {
    case allow
    /// Drop it; inject `syntheticReleases` (often none) in its place.
    case drop(HostInputDropReason, syntheticReleases: [SyntheticRelease])
}

/// What the Host does with one `INPUT_RESYNC`: inject `syntheticReleases` (the Viewer cleared its own gesture and key
/// state when its gate closed, so it holds nothing), then send `lease`, then `ack`.
///
/// Accepted: a lease and its ack, on which the Viewer reopens. Restarted (the resync's token had aged out, or was never
/// issued): the new generation's lease and no ack, so the Viewer stays closed until it has resynced on a token it can
/// still use. Ignored (an older generation's resync, or one without a presented surface): neither.
public struct HostInputResyncOutcome: Equatable, Sendable {
    public var lease: DarkoInputLease?
    public var syntheticReleases: [SyntheticRelease] = []
    public var ack: DarkoInputResyncAck?
}

/// The Host's side of the lease, at the shared input boundary before injection. It refuses every INPUT whose stamp is
/// missing, of another generation, unknown, or past its admission limit by the Host's clock, even when a newer token
/// has been issued since. It tracks exactly which buttons and keys this session injected, so a refusal or an
/// invalidation lets go of those (once, at the last accepted pointer) and of nothing else, and an up whose down was
/// refused is never injected.
///
/// A value type with no locks: keep it confined to the one serial queue that sees the control stream's messages in
/// order and runs the heartbeat. Per session: `issueLease(nowUS:)` every `heartbeatMs` (unchanged desktops included),
/// and at once after `invalidateGeneration()`; `stageStamp(_:)` for each `INPUT_STAMP`, then `evaluateInput(...)` for
/// the INPUT right behind it; `acceptResync(_:nowUS:)` for each `INPUT_RESYNC`; `noteLeaseAck(_:nowUS:)` for each
/// `INPUT_LEASE_ACK`; and on every heartbeat, before issuing, the held-input watchdog (`isHeldInputOverdue(nowUS:)`).
/// Tokens count up from `firstToken`, so later tokens compare greater (serial-number order on 32 bits).
public struct HostInputLeaseGate: Sendable {
    /// Tokens remembered (at the default heartbeat, 4 s: far beyond the largest admission limit).
    public static let tokenHistory = 32
    public static let defaultHeartbeatMs: UInt16 = 125
    /// The adaptive age limit stays within these bounds on a link whose own round trip fits them (every LAN, Wi-Fi
    /// and ordinary internet path). A slower link raises the ceiling (`maxAgeCeilingMs`), up to
    /// `highLatencyMaxAgeCeilingMs`.
    public static let maxAgeBoundsMs: ClosedRange<UInt16> = 350 ... 800
    /// The highest age limit a link's round trip can raise the ceiling to: the wire's own maximum, which every Viewer
    /// decodes. A link that needs more (`linkExceedsMaxAgeCeiling`) cannot keep the lease open, and the Viewer says the
    /// network is too slow.
    public static let highLatencyMaxAgeCeilingMs: UInt16 = DarkoInputLease.maxAgeRange.upperBound
    /// Buttons and keys the gate tracks as held at most, so a peer cannot grow its state (or the releases it makes)
    /// without bound. No keyboard reaches 32 keys at once.
    public static let maxHeldButtons = 16
    public static let maxHeldKeys = 32
    /// Slack added to the age limit for scheduling.
    public static let maxAgeMarginMs: UInt64 = 50
    /// How far past its lease's `maxAgeMs` a stamped INPUT, resync or menu press is still admitted: the stamp's trip to
    /// the Host. It covers a 180–250 ms one-way jitter spike on top of a heartbeat's hold; without it a tap recognised
    /// near the end of the Viewer's window was refused although nothing about it was stale.
    public static let transitHeadroomMs: UInt16 = 250
    /// Memory for recovered Wi-Fi stalls, two windows long (60–120 s). A 6 GHz link stalls for 0.4–1.6 s now and then
    /// while its smoothed RTT decays back within a second, so without this every stall would show "Connection paused".
    /// Only recovered gaps in `stallMinUS ... stallMaxUS` count: a real blackout (2 s and more) never loosens the
    /// lease. Held keys and buttons stay capped at `heldInputMaxAgeMs`.
    public static let stallWindowUS: UInt64 = 60_000_000
    public static let stallMinUS: UInt64 = 400_000
    public static let stallMaxUS: UInt64 = 1_800_000
    public static let stallMaxAgeCeilingMs: UInt16 = 1_650
    public static let stallMarginMs: UInt64 = 100

    /// Admission and recovery timings on the Host's clock (µs), for the log.
    public struct Diagnostics: Equatable, Sendable {
        /// The age from issue of the last admitted INPUT's token.
        public var lastAdmittedTokenAgeUS: UInt64 = 0
        /// The last `INPUT_RESYNC` of the generation then current: when it came, its token's age from issue and that
        /// token's admission limit (nil: never issued, or past the history).
        public var lastResyncAtUS: UInt64?
        public var lastResyncTokenAgeUS: UInt64?
        public var lastResyncTokenLimitUS: UInt64?
        /// The last time the Viewer went silent past the age limit: its last fresh echo before the silence, and the
        /// first after it.
        public var lastSilenceStartUS: UInt64?
        public var lastSilenceEndUS: UInt64?
    }

    /// Why every outstanding token stopped counting, for the caller's log.
    public enum InvalidationReason: Sendable {
        case displaySwitch
        case windowSwitch
        case reconnect
        case wake
        case viewerPaused
    }

    private struct Issued: Sendable {
        var token: UInt32
        var issuedUS: UInt64
        var maxAgeUS: UInt64
    }

    private struct Held: Sendable {
        /// The token the press was stamped with (the first, for a key's auto-repeats).
        var token: UInt32
        var clicks: Int
    }

    /// The current generation (never 0).
    public private(set) var generation: UInt16
    /// The generation is new and nothing is admitted until the Viewer's `INPUT_RESYNC`.
    public private(set) var awaitingResync = true
    /// The lease interval advertised.
    public let heartbeatMs: UInt16
    /// The age limit the next lease carries (`updateLinkEstimate`).
    public private(set) var maxAgeMs: UInt16
    /// `linkExceedsMaxAgeCeiling` for the last link estimate.
    public private(set) var linkTooSlowForLease = false
    /// The position of the last accepted move, button down or button up: where synthetic button ups go.
    public private(set) var lastPointer: (x: Int, y: Int)?
    /// When the Viewer last showed it is reachable (Host clock): a valid `INPUT_LEASE_ACK`, a stamp that passed, or an
    /// accepted resync. Nil until the first.
    public private(set) var lastViewerEchoUS: UInt64?
    public private(set) var diagnostics = Diagnostics()

    /// What a stamped INPUT, resync or menu press is admitted at (for leases issued from now on; each token keeps its
    /// own).
    public var admissionLimitMs: UInt16 { maxAgeMs + Self.transitHeadroomMs }
    /// The silence after which held buttons and keys are let go of (`isHeldInputOverdue`): bounded by the link's own
    /// ceiling, so stall tolerance never leaves a key or drag stuck past 800 ms on a LAN or Wi-Fi.
    public var heldInputMaxAgeMs: UInt16 { min(maxAgeMs, baseCeilingMs) }
    /// Peak recovered Wi-Fi stall remembered (ms; 0 when none).
    public var observedStallMs: UInt16 {
        let peakUS = max(currentStallUS, previousStallUS)
        return peakUS == 0 ? 0 : UInt16(min(UInt64(UInt16.max), (peakUS + 999) / 1000))
    }

    /// The age limit and its ceiling from RTT and jitter alone, before stall memory.
    private var baseMaxAgeMs: UInt16
    private var baseCeilingMs: UInt16
    private var stallWindowStartUS: UInt64 = 0
    private var currentStallUS: UInt64 = 0
    private var previousStallUS: UInt64 = 0
    /// Whether this peer has ever echoed a valid `INPUT_LEASE_ACK`: only then does a silence prove a link stall rather
    /// than a user idle between inputs.
    private var hasSeenLeaseAck = false
    /// The last silence past `maxAgeMs` with heartbeats going unanswered, for `acceptResync`: a recovered
    /// `INPUT_LEASE_ACK` may arrive just ahead of the Viewer's `INPUT_RESYNC`.
    private var lastActiveSilence: (startUS: UInt64, endUS: UInt64)?

    /// This generation's tokens, oldest first, at most `tokenHistory`.
    private var issued: [Issued] = []
    private var nextToken: UInt32
    private var staged: DarkoInputStamp?
    private var buttons: [Int: Held] = [:]
    private var keys: [Int: Held] = [:]
    /// A trackpad scroll gesture this session left open (kind 8), its two parts apart as the Host app keeps them
    /// (Glass Act's `ScrollGestureState`): new fingers can touch while the last flick's momentum still coasts, and that
    /// momentum's end mustn't close them. Each with the token of the INPUT that opened it: a paused Viewer drops their
    /// ends, so the Host ends them with the rest (`release`).
    private var scrollFingersToken: UInt32?
    private var scrollMomentumToken: UInt32?

    /// `heartbeatMs` is clamped to the wire's range; a `generation` or `firstToken` of 0 becomes 1.
    public init(heartbeatMs: UInt16 = HostInputLeaseGate.defaultHeartbeatMs, generation: UInt16 = 1,
                firstToken: UInt32 = 1) {
        let range = DarkoInputLease.heartbeatRange
        self.heartbeatMs = min(range.upperBound, max(range.lowerBound, heartbeatMs))
        self.generation = max(1, generation)
        nextToken = max(1, firstToken)
        baseMaxAgeMs = Self.maxAgeMs(rttUS: 0, jitterUS: 0, heartbeatMs: self.heartbeatMs)
        baseCeilingMs = Self.maxAgeCeilingMs(rttUS: 0, jitterUS: 0, heartbeatMs: self.heartbeatMs)
        maxAgeMs = baseMaxAgeMs
    }

    /// The age limit for a link: `2·heartbeat + 2·RTT + jitter + 50 ms`, rounded up to whole milliseconds and kept
    /// within 350 ms and the link's ceiling (`maxAgeCeilingMs`).
    public static func maxAgeMs(rttUS: UInt64, jitterUS: UInt64, heartbeatMs: UInt16) -> UInt16 {
        let ms = requiredMs(rttUS: rttUS, jitterUS: jitterUS, heartbeatMs: heartbeatMs)
        let ceiling = UInt64(maxAgeCeilingMs(rttUS: rttUS, jitterUS: jitterUS, heartbeatMs: heartbeatMs))
        return UInt16(min(ceiling, max(UInt64(maxAgeBoundsMs.lowerBound), ms)))
    }

    /// The age limit's ceiling for a link: what its base round trip alone needs (`2·heartbeat + 2·base RTT + 50 ms`),
    /// kept within 800 ms (`maxAgeBoundsMs`) and `highLatencyMaxAgeCeilingMs`, so a satellite or a far relay can keep
    /// the lease open. The base round trip is `rttUS - jitterUS` (the Host's estimate is the smoothed RTT and its
    /// excess over the path's minimum): a blackout or a jitter spike inflates both, never the base, so a fast link's
    /// limit, and with it how soon a held button is let go of, stays within 800 ms.
    public static func maxAgeCeilingMs(rttUS: UInt64, jitterUS: UInt64, heartbeatMs: UInt16) -> UInt16 {
        let base = rttUS > jitterUS ? rttUS - jitterUS : 0
        let need = requiredMs(rttUS: base, jitterUS: 0, heartbeatMs: heartbeatMs)
        let low = UInt64(maxAgeBoundsMs.upperBound), high = UInt64(highLatencyMaxAgeCeilingMs)
        return UInt16(min(high, max(low, need)))
    }

    /// The link is too slow for the lease even at `highLatencyMaxAgeCeilingMs`: its base round trip, plus the heartbeat
    /// a Viewer may hold a lease before stamping with it and the scheduling margin, is past the limit, so no lease echo
    /// comes back in time.
    public static func linkExceedsMaxAgeCeiling(rttUS: UInt64, jitterUS: UInt64, heartbeatMs: UInt16) -> Bool {
        let cap: UInt64 = 60_000_000
        let base = min(rttUS > jitterUS ? rttUS - jitterUS : 0, cap)
        return base + UInt64(heartbeatMs) * 1000 + maxAgeMarginMs * 1000 > UInt64(highLatencyMaxAgeCeilingMs) * 1000
    }

    private static func requiredMs(rttUS: UInt64, jitterUS: UInt64, heartbeatMs: UInt16) -> UInt64 {
        let cap: UInt64 = 60_000_000 // no overflow, whatever a bad estimate says
        let us = 2 * UInt64(heartbeatMs) * 1000 + 2 * min(rttUS, cap) + min(jitterUS, cap) + maxAgeMarginMs * 1000
        return (us + 999) / 1000
    }

    /// A new RTT / jitter estimate: leases issued from now on carry the matching age limit. Tokens already issued keep
    /// their own.
    public mutating func updateLinkEstimate(rttUS: UInt64, jitterUS: UInt64) {
        baseMaxAgeMs = Self.maxAgeMs(rttUS: rttUS, jitterUS: jitterUS, heartbeatMs: heartbeatMs)
        baseCeilingMs = Self.maxAgeCeilingMs(rttUS: rttUS, jitterUS: jitterUS, heartbeatMs: heartbeatMs)
        recomputeMaxAge()
        linkTooSlowForLease = Self.linkExceedsMaxAgeCeiling(rttUS: rttUS, jitterUS: jitterUS, heartbeatMs: heartbeatMs)
    }

    /// A new token in the current generation, issued at `nowUS`. Send it to the Viewer as `INPUT_LEASE`.
    public mutating func issueLease(nowUS: UInt64) -> DarkoInputLease {
        advanceStallWindow(nowUS: nowUS)
        recomputeMaxAge()
        let token = nextToken
        nextToken = nextToken == .max ? 1 : nextToken + 1
        let lease = DarkoInputLease(generation: generation, token: token, maxAgeMs: maxAgeMs,
                                    heartbeatMs: heartbeatMs)
        issued.append(Issued(token: token, issuedUS: nowUS, maxAgeUS: lease.maxAgeUS))
        if issued.count > Self.tokenHistory { issued.removeFirst(issued.count - Self.tokenHistory) }
        return lease
    }

    /// Every outstanding token stops counting: the generation moves on, nothing is admitted until the Viewer resyncs,
    /// and every button and key this session still has down is let go of, once, at the last accepted pointer. Inject
    /// the returned releases before acting on whatever made the tokens stale (before the display switches, say), then
    /// send `issueLease(nowUS:)` at once.
    public mutating func invalidateGeneration() -> [SyntheticRelease] {
        let releases = releaseAll()
        generation = generation == .max ? 1 : generation + 1
        issued.removeAll()
        staged = nil
        awaitingResync = true
        lastPointer = nil
        return releases
    }

    /// The `INPUT_STAMP` that came immediately ahead of the next INPUT. A second stamp replaces the first.
    public mutating func stageStamp(_ stamp: DarkoInputStamp) {
        staged = stamp
    }

    /// The INPUT right behind the staged stamp (which it uses up), at `nowUS`.
    public mutating func evaluateInput(kind: UInt8, x: Int, y: Int, a: Int, b: Int,
                                       nowUS: UInt64) -> HostInputDecision {
        let stamp = staged
        staged = nil
        guard let stamp else { return refuse(.missingStamp, stamp: nil) }
        guard stamp.isRelease == DarkoInputKind.isRelease(kind) else { return refuse(.mismatchedStamp, stamp: stamp) }
        if let reason = refusal(stamp.generation, stamp.token, nowUS: nowUS) { return refuse(reason, stamp: stamp) }
        noteEcho(nowUS: nowUS) // a young token of this generation: the Viewer is reachable now
        guard !awaitingResync else { return refuse(.awaitingResync, stamp: stamp) }
        switch DarkoInputKind.base(kind) {
        case DarkoInputKind.move:
            lastPointer = (x, y)
        case DarkoInputKind.buttonDown:
            let button = Self.button(b)
            guard buttons[button] != nil || buttons.count < Self.maxHeldButtons else {
                return .drop(.tooManyHeld, syntheticReleases: [])
            }
            lastPointer = (x, y)
            buttons[button] = Held(token: buttons[button]?.token ?? stamp.token, clicks: max(1, a))
        case DarkoInputKind.buttonUp:
            guard buttons.removeValue(forKey: Self.button(b)) != nil else {
                return .drop(.orphanRelease, syntheticReleases: [])
            }
            lastPointer = (x, y)
        case DarkoInputKind.keyDown:
            if keys[x] == nil {
                guard keys.count < Self.maxHeldKeys else { return .drop(.tooManyHeld, syntheticReleases: []) }
                keys[x] = Held(token: stamp.token, clicks: 0)
            }
        case DarkoInputKind.keyUp:
            guard keys.removeValue(forKey: x) != nil else { return .drop(.orphanRelease, syntheticReleases: []) }
        case DarkoInputKind.phasedScroll:
            noteScrollGesture(b: b, token: stamp.token)
        default:
            break
        }
        diagnostics.lastAdmittedTokenAgeUS = age(of: stamp.token, nowUS: nowUS)?.ageUS ?? 0
        return .allow
    }

    /// The INPUT right behind the staged stamp, from a peer that may only watch (a View Only key): refused before
    /// anything about it is tracked (no held button or key, no pointer, no echo), its stamp used up. Whatever this
    /// session still held from before the peer became View Only is let go of, once. The caller asks this instead of
    /// `evaluateInput`.
    public mutating func refuseViewOnly() -> HostInputDecision {
        staged = nil
        return .drop(.viewOnly, syntheticReleases: releaseAll())
    }

    /// The picture was rebuilt at another size within the session: the last accepted pointer is carried to the same
    /// place in the new picture's pixels, so a release made from now on lands where the press was. A size of 0 forgets
    /// the pointer (releases go at the origin).
    public mutating func remapPointer(fromWidth: Int, fromHeight: Int, toWidth: Int, toHeight: Int) {
        guard let p = lastPointer else { return }
        guard fromWidth > 0, fromHeight > 0, toWidth > 0, toHeight > 0 else {
            lastPointer = nil
            return
        }
        guard fromWidth != toWidth || fromHeight != toHeight else { return }
        func scale(_ v: Int, _ from: Int, _ to: Int) -> Int {
            let scaled = (Double(v) * Double(to) / Double(from)).rounded()
            return Int(min(Double(to - 1), max(0, scaled)))
        }
        lastPointer = (scale(p.x, fromWidth, toWidth), scale(p.y, fromHeight, toHeight))
    }

    /// One `INPUT_RESYNC` that arrived at `nowUS`. The lease the answer carries is issued at `issuingAtUS` (default
    /// `nowUS`): a Host that handles the resync later than it arrived (its engine queue held up by a slow encode tick)
    /// judges the token at its arrival and issues the answer's lease when it actually sends it.
    public mutating func acceptResync(_ resync: DarkoInputResync, nowUS: UInt64,
                                      issuingAtUS: UInt64? = nil) -> HostInputResyncOutcome {
        guard resync.generation == generation, resync.surfacePresentedSeq != 0 else { return HostInputResyncOutcome() }
        let releases = releaseAll()
        let accepted = refusal(resync.generation, resync.token, nowUS: nowUS) == nil
        let token = age(of: resync.token, nowUS: nowUS)
        diagnostics.lastResyncAtUS = nowUS
        diagnostics.lastResyncTokenAgeUS = token?.ageUS
        diagnostics.lastResyncTokenLimitUS = token.map { $0.maxAgeUS + UInt64(Self.transitHeadroomMs) * 1000 }
        // Right after a recovered Wi-Fi stall even a resync that restarts the generation teaches its leases the stall.
        recordResyncStallIfApplicable(nowUS: nowUS)
        if accepted {
            awaitingResync = false
            noteEcho(nowUS: nowUS)
        } else {
            _ = invalidateGeneration()
        }
        return HostInputResyncOutcome(lease: issueLease(nowUS: max(issuingAtUS ?? nowUS, nowUS)),
                                      syntheticReleases: releases,
                                      ack: accepted ? DarkoInputResyncAck(acking: resync) : nil)
    }

    /// One `INPUT_LEASE_ACK` at `nowUS`. It counts (true) only for a token of the current generation still within its
    /// age limit, with no transit headroom: the echo measures the round trip itself.
    @discardableResult
    public mutating func noteLeaseAck(_ ack: DarkoInputLeaseAck, nowUS: UInt64) -> Bool {
        guard refusal(ack.generation, ack.token, nowUS: nowUS, slackMs: 0) == nil else { return false }
        hasSeenLeaseAck = true
        noteEcho(nowUS: nowUS)
        return true
    }

    /// The held-input watchdog's question, on every heartbeat before issuing: this session holds a button or key, and
    /// the Viewer has shown nothing (`lastViewerEchoUS`) for longer than `heldInputMaxAgeMs`, so its own up cannot come
    /// in time. Then `invalidateGeneration()`, inject its releases, and send the new generation's lease in place of the
    /// heartbeat's. Read-only: a Host that looks on one queue and acts on another (its engine queue, where echoes are
    /// handled in arrival order) asks again there, once what arrived before `nowUS` has been handled.
    public func isHeldInputOverdue(nowUS: UInt64) -> Bool {
        guard !buttons.isEmpty || !keys.isEmpty || scrollFingersToken != nil || scrollMomentumToken != nil else {
            return false
        }
        let lastEcho = lastViewerEchoUS ?? 0
        return nowUS > lastEcho && nowUS - lastEcho > UInt64(heldInputMaxAgeMs) * 1000
    }

    /// The button an INPUT's `b` is held as: 1 right, 2 other, anything else left, as the Host posts it (Glass Act's
    /// `HostInputInjector.button`), so a synthetic release names a button the Host holds and it lets go of it.
    public static func button(_ b: Int) -> Int {
        b == 1 ? 1 : b == 2 ? 2 : 0
    }

    /// Lets go of every button and key this session still has down (buttons first, at the last accepted pointer;
    /// then keys, modifiers last). For the session's end; the gate uses it on invalidation and resync.
    public mutating func releaseAll() -> [SyntheticRelease] {
        release { _ in true }
    }

    /// Read-only: whether an action stamped `(generation, token)` would be admitted at `nowUS`. For a Host action
    /// committed later than its message's receipt, like a menu press (`MENUBAR_INVOKE`'s stamp), checked at receipt
    /// and again right before it is made. `generation` is the wire's u32 (`DarkoMenuBarInvoke.leaseGeneration`):
    /// anything past u16, and 0, is never fresh.
    public func isLeaseFresh(generation: UInt32, token: UInt32, nowUS: UInt64) -> Bool {
        guard !awaitingResync, let generation = UInt16(exactly: generation) else { return false }
        return refusal(generation, token, nowUS: nowUS) == nil
    }

    /// Read-only: whether a Host action whose stamp was admitted earlier, in `generation` (`isLeaseFresh` at its
    /// receipt), may still be made at `nowUS`: the generation is still current and resynced, and the Viewer has shown
    /// it is reachable within the age limit. For a menu press made after the Host's own accessibility walk: the walk
    /// ages the stamp, but on a healthy link the lease echoes keep coming, while a blackout, a new generation or a
    /// pending resync still refuse it. `generation` as `isLeaseFresh`'s.
    public func isLeaseLive(generation: UInt32, nowUS: UInt64) -> Bool {
        guard !awaitingResync, let generation = UInt16(exactly: generation), generation == self.generation,
              let lastEcho = lastViewerEchoUS else { return false }
        return nowUS <= lastEcho || nowUS - lastEcho <= UInt64(maxAgeMs) * 1000
    }

    /// For the logs: the `INPUT_STAMP` staged for the next INPUT (nil: none came ahead of it).
    public var stagedStamp: DarkoInputStamp? { staged }

    /// For the logs: how long ago (µs, at `nowUS`) the token `(generation, token)` was issued, while this generation
    /// still remembers it.
    public func tokenAgeUS(generation: UInt16, token: UInt32, nowUS: UInt64) -> UInt64? {
        generation == self.generation ? age(of: token, nowUS: nowUS)?.ageUS : nil
    }

    /// Buttons this session has down, ascending.
    public var heldButtons: [Int] { buttons.keys.sorted() }
    /// Key codes this session has down, ascending.
    public var heldKeys: [Int] { keys.keys.sorted() }

    // MARK: Private

    /// The age from issue of a token this generation still remembers, and the age limit it was issued with.
    private func age(of token: UInt32, nowUS: UInt64) -> (ageUS: UInt64, maxAgeUS: UInt64)? {
        guard let entry = issued.last(where: { $0.token == token }) else { return nil }
        return (nowUS > entry.issuedUS ? nowUS - entry.issuedUS : 0, entry.maxAgeUS)
    }

    /// Why a stamp `(generation, token)` is no good at `nowUS`; nil when it is current and no older than its age limit
    /// plus `slackMs`.
    private func refusal(_ generation: UInt16, _ token: UInt32, nowUS: UInt64,
                         slackMs: UInt16 = HostInputLeaseGate.transitHeadroomMs) -> HostInputDropReason? {
        guard generation == self.generation else { return .staleGeneration }
        guard let (ageUS, maxAgeUS) = age(of: token, nowUS: nowUS) else { return .unknownToken }
        return ageUS <= maxAgeUS + UInt64(slackMs) * 1000 ? nil : .expired
    }

    private var stallThresholdUS: UInt64 { max(Self.stallMinUS, UInt64(heartbeatMs) * 2_000) }

    /// Whether the Host actively issued a lease during `(last, nowUS)` at least one heartbeat before `nowUS`:
    /// separates a real link stall (heartbeats went unanswered) from a synthetic clock jump with no heartbeats.
    private func hadActiveHeartbeat(between last: UInt64, and nowUS: UInt64) -> Bool {
        let minWaitUS = UInt64(heartbeatMs) * 1000
        return issued.contains { $0.issuedUS > last && $0.issuedUS <= nowUS && nowUS - $0.issuedUS >= minWaitUS }
    }

    private mutating func advanceStallWindow(nowUS: UInt64) {
        if stallWindowStartUS == 0 {
            stallWindowStartUS = nowUS
            return
        }
        guard nowUS > stallWindowStartUS else { return }
        let elapsed = nowUS - stallWindowStartUS
        if elapsed >= 2 * Self.stallWindowUS {
            previousStallUS = 0
            currentStallUS = 0
            stallWindowStartUS = nowUS
        } else if elapsed >= Self.stallWindowUS {
            previousStallUS = currentStallUS
            currentStallUS = 0
            stallWindowStartUS += Self.stallWindowUS
        }
    }

    /// A recovered link stall seen at `nowUS`; anything outside `stallMinUS ... stallMaxUS` is ignored.
    mutating func recordStall(durationUS: UInt64, nowUS: UInt64) {
        advanceStallWindow(nowUS: nowUS)
        if (Self.stallMinUS ... Self.stallMaxUS).contains(durationUS) {
            currentStallUS = max(currentStallUS, durationUS)
        }
        recomputeMaxAge()
    }

    private mutating func recomputeMaxAge() {
        let peakUS = max(currentStallUS, previousStallUS)
        guard peakUS > 0 else {
            maxAgeMs = baseMaxAgeMs
            return
        }
        let stallNeedMs = (peakUS + 999) / 1000 + UInt64(heartbeatMs) + Self.stallMarginMs
        maxAgeMs = max(baseMaxAgeMs, UInt16(min(UInt64(Self.stallMaxAgeCeilingMs), stallNeedMs)))
    }

    private mutating func recordResyncStallIfApplicable(nowUS: UInt64) {
        guard hasSeenLeaseAck else { return }
        if let last = lastViewerEchoUS, nowUS > last {
            let gap = nowUS - last
            if gap >= stallThresholdUS, gap <= Self.stallMaxUS, hadActiveHeartbeat(between: last, and: nowUS) {
                recordStall(durationUS: gap, nowUS: nowUS)
                return
            }
        }
        // If a recovered `INPUT_LEASE_ACK` reached the Host just ahead of `INPUT_RESYNC`, `lastViewerEchoUS` was
        // already updated; consume the silence that just ended if it is fresh (within 2 s) and in the stall band.
        if let silence = lastActiveSilence, nowUS >= silence.endUS, nowUS - silence.endUS <= 2_000_000 {
            let gap = silence.endUS - silence.startUS
            lastActiveSilence = nil
            if gap >= stallThresholdUS, gap <= Self.stallMaxUS {
                recordStall(durationUS: gap, nowUS: nowUS)
            }
        }
    }

    /// The Viewer showed it is reachable at `nowUS`; a silence past the age limit before it is noted. While already
    /// tolerating stalls, another recovered one refreshes the memory so tolerance doesn't expire while Wi-Fi keeps
    /// stalling; the first comes only from `acceptResync` (a stall that actually paused the Viewer), so a jitter spike
    /// absorbed by `transitHeadroomMs` never loosens a clean link. Never moves back: an echo judged at an earlier
    /// arrival than one already noted changes nothing.
    private mutating func noteEcho(nowUS: UInt64) {
        if let last = lastViewerEchoUS {
            guard nowUS > last else { return }
            let gap = nowUS - last
            let active = hasSeenLeaseAck && hadActiveHeartbeat(between: last, and: nowUS)
            if gap > UInt64(maxAgeMs) * 1000 {
                diagnostics.lastSilenceStartUS = last
                diagnostics.lastSilenceEndUS = nowUS
                if active { lastActiveSilence = (last, nowUS) }
            }
            if active, observedStallMs > 0, gap >= stallThresholdUS, gap <= Self.stallMaxUS {
                recordStall(durationUS: gap, nowUS: nowUS)
            } else {
                advanceStallWindow(nowUS: nowUS)
                recomputeMaxAge()
            }
        }
        lastViewerEchoUS = nowUS
    }

    /// Drops the INPUT. In the current generation, whatever was pressed under the stamp's token or an earlier one is
    /// let go of (once): the Viewer has fallen behind, and its own ups may never come or may be just as stale. A
    /// press stamped later than the refused input stays down. Another generation's stamp releases nothing: the
    /// invalidation already did. A missing stamp releases everything (a Viewer that stops stamping must not leave
    /// anything stuck).
    private mutating func refuse(_ reason: HostInputDropReason, stamp: DarkoInputStamp?) -> HostInputDecision {
        let releases: [SyntheticRelease]
        if let stamp {
            releases = stamp.generation == generation ? release { Self.isAtOrBefore($0, stamp.token) } : []
        } else {
            releases = releaseAll()
        }
        return .drop(reason, syntheticReleases: releases)
    }

    /// Releases (and forgets) every held press whose token passes `where`.
    private mutating func release(where shouldRelease: (UInt32) -> Bool) -> [SyntheticRelease] {
        let (px, py) = lastPointer ?? (0, 0)
        var out: [SyntheticRelease] = []
        for button in buttons.keys.sorted() {
            guard let held = buttons[button], shouldRelease(held.token) else { continue }
            buttons[button] = nil
            out.append(.buttonUp(button: button, x: px, y: py, clicks: held.clicks))
        }
        // Ordinary keys before modifiers, as fingers leave a shortcut.
        let codes = keys.keys.sorted { (Self.isModifier($0) ? 1 : 0, $0) < (Self.isModifier($1) ? 1 : 0, $1) }
        for code in codes {
            guard let held = keys[code], shouldRelease(held.token) else { continue }
            keys[code] = nil
            out.append(.keyUp(keyCode: code))
        }
        // An open scroll gesture ends where the pointer was, with no delta, each part apart: the fingers' gesture
        // cancelled, then the momentum ended (as the Host app ends one at the session's end).
        if let token = scrollFingersToken, shouldRelease(token) {
            scrollFingersToken = nil
            out.append(.scrollGestureEnd(momentum: false, x: px, y: py))
        }
        if let token = scrollMomentumToken, shouldRelease(token) {
            scrollMomentumToken = nil
            out.append(.scrollGestureEnd(momentum: true, x: px, y: py))
        }
        return out
    }

    /// A kind-8 INPUT's phases (`b`: phase, then momentum, a byte each), each part apart: the fingers open on began,
    /// changed, may begin or stationary and close on ended or cancelled; the momentum opens on began or changed and
    /// closes on ended or cancelled; "none" leaves a part as it was.
    private mutating func noteScrollGesture(b: Int, token: UInt32) {
        switch UInt8(truncatingIfNeeded: b) {
        case 1, 2, 5, 6: scrollFingersToken = scrollFingersToken ?? token
        case 3, 4: scrollFingersToken = nil
        default: break
        }
        switch UInt8(truncatingIfNeeded: b >> 8) {
        case 1, 2: scrollMomentumToken = scrollMomentumToken ?? token
        case 3, 4: scrollMomentumToken = nil
        default: break
        }
    }

    /// `a` was issued no later than `b` (serial-number order on 32 bits).
    static func isAtOrBefore(_ a: UInt32, _ b: UInt32) -> Bool { b &- a < 0x8000_0000 }

    /// ⌘ ⇧ ⇪ ⌥ ⌃ (left and right) and fn: ANSI key codes 54…63.
    static func isModifier(_ keyCode: Int) -> Bool { (54 ... 63).contains(keyCode) }
}

// MARK: - Viewer

/// Why the Viewer's input gate is closed. The raw value is its name in the session logs (`in_drop_<name>`).
public enum ViewerInputPauseReason: String, Sendable {
    /// The session is starting: no lease yet, or no surface presented since it.
    case awaitingFirstLease = "lease_first"
    /// The lease aged out: "Connection paused".
    case leaseExpired = "lease_expired"
    /// The Host invalidated its tokens (display or window switch, wake…): waiting to resync on the new generation.
    case generationChanged = "lease_generation"
}

/// What the Viewer does with one input it just recognised.
public enum ViewerInputLeaseDecision: Equatable, Sendable {
    /// Send `INPUT_STAMP` with this, immediately ahead of the INPUT, and never re-stamp it.
    case stamp(DarkoInputStamp)
    /// Drop it. Nothing is kept for later.
    case drop
}

/// The Viewer's side of the lease. Main-actor: `prepareInput` is called synchronously where a gesture or key is
/// recognised, before any hop to a send queue, and the session feeds leases and presented surfaces on the main actor
/// too.
///
/// Open while the newest lease is younger than its `maxAgeMs` (from receipt) and the Host has acknowledged the Viewer's
/// resync on its generation. The moment the lease ages out, at the next call here, the gate closes and `onPaused` fires
/// once. Closed, every new press, move, drag, scroll, key down or repeat is dropped; ups (button up, key up) still go
/// out, stamped with the last lease, so the Host can let go of what it holds (it injects such an up only if its token
/// is still young; otherwise it releases at the last accepted pointer).
///
/// Reopening takes a fresh lease, a surface presented since it, and the Host's word. The resync then falls due:
/// `onResyncReady` fires, and the session calls `sendReadyResync(nowUS:)` once everything delivered with what made it
/// due has been applied. After a blackout the reliable control stream hands over its whole backlog of leases at once;
/// resyncing in the middle of it would echo a token issued during the blackout, which the Host, measuring from issue,
/// finds expired: a new generation and one more round trip. The gate then waits, still closed, for the
/// `INPUT_RESYNC_ACK` that echoes that very resync, so the first click after `onResumed` always carries a token the
/// Host is admitting. If the resync's token aged out on the way, the Host answers with a new generation's lease
/// instead, and the Viewer resyncs on that once a surface follows it.
///
/// Every `INPUT_LEASE` should also be echoed to the Host at once (`INPUT_LEASE_ACK`), whatever the gate's state: the
/// Host's held-input watchdog lives on it.
@MainActor
public final class ViewerInputLeaseState {
    public enum Status: Equatable, Sendable {
        case open
        case closed(ViewerInputPauseReason)
    }

    public private(set) var status: Status = .closed(.awaitingFirstLease)
    /// The newest lease, and when it arrived (Viewer clock).
    public private(set) var lease: DarkoInputLease?
    public private(set) var leaseReceivedAtUS: UInt64 = 0
    /// The newest presented surface's sequence number.
    public private(set) var lastPresentedSeq: UInt32 = 0

    /// The resync sent (`onNeedsResync`) and not yet acknowledged by the Host. The gate is closed meanwhile.
    public private(set) var awaitingHostConfirmation: DarkoInputResync?

    /// The gate closed, or closed for a new reason. Clear gesture and modifier state.
    public var onPaused: ((ViewerInputPauseReason) -> Void)?
    /// The gate reopened.
    public var onResumed: (() -> Void)?
    /// Send this `INPUT_RESYNC` now.
    public var onNeedsResync: ((DarkoInputResync) -> Void)?
    /// A resync fell due (fires once per wait): call `sendReadyResync(nowUS:)` once what is being delivered now has all
    /// been applied.
    public var onResyncReady: (() -> Void)?

    /// One pause and its recovery, by the Viewer's clock.
    public struct Recovery: Equatable, Sendable {
        public var pausedAtUS: UInt64
        /// The first lease after the pause, and every lease until the gate reopened (a backlog comes at once).
        public var firstLeaseAtUS: UInt64?
        public var leasesReceived = 0
        /// The first surface presented after that lease.
        public var firstSurfaceAtUS: UInt64?
        /// The latest `INPUT_RESYNC` sent, and how many were (more than one: the Host restarted the generation, or the
        /// lease aged out while one waited).
        public var resyncSentAtUS: UInt64?
        public var resyncsSent = 0
        /// The `INPUT_RESYNC_ACK` that reopened the gate.
        public var resumedAtUS: UInt64?

        public var isComplete: Bool { resumedAtUS != nil }
        /// Pause to reopen.
        public var durationUS: UInt64? { resumedAtUS.map { $0 > pausedAtUS ? $0 - pausedAtUS : 0 } }
    }

    /// The pause in progress, or the last one, once it closed after being open (nil before any).
    public private(set) var recovery: Recovery?

    /// A fresh lease has arrived since the gate closed (or since the generation changed).
    private var freshLeaseSinceClose = false
    /// A surface has been presented since that lease.
    private var surfaceSinceLease = false
    /// A due resync waits for `sendReadyResync` (`onResyncReady` fired).
    private var resyncScheduled = false
    /// The Host acknowledged the resync awaited, but the lease had aged out by the time the ack was handled (main
    /// busy, before the gate first opened: `checkExpiry` keeps that wait). The Host has this Viewer resynced on that
    /// generation and answers a resync once, so the next lease of it, fresh as it arrives, reopens the gate
    /// (`receiveLease`). Another generation's lease, a close or a reset drop it.
    private var ackedOnAgedLease: DarkoInputResync?

    public init() {}

    public var isOpen: Bool { status == .open }
    /// Closed because the lease aged out: show "Connection paused".
    public var isPaused: Bool { status == .closed(.leaseExpired) }

    /// An `INPUT_LEASE` arrived at `nowUS`.
    public func receiveLease(_ newLease: DarkoInputLease, nowUS: UInt64) {
        checkExpiry(nowUS: nowUS)
        if let lease, lease.generation != newLease.generation {
            if status == .open {
                close(.generationChanged, nowUS: nowUS)
            } else {
                // The Host has moved on, whether past the resync on its way or because that resync's token had aged
                // out: no ack for it will come. Resync on the new generation, once its surface has been presented.
                awaitingHostConfirmation = nil
                ackedOnAgedLease = nil
                surfaceSinceLease = false
            }
        }
        lease = newLease
        leaseReceivedAtUS = nowUS
        updateRecovery {
            if $0.firstLeaseAtUS == nil { $0.firstLeaseAtUS = nowUS }
            $0.leasesReceived += 1
        }
        // Open, or waiting for the ack of a resync in this generation (the lease only keeps the wait fresh).
        guard status != .open, awaitingHostConfirmation == nil else { return }
        // The Host already acknowledged this generation's resync (late, `receiveResyncAck`): open now.
        if let acked = ackedOnAgedLease, acked.generation == newLease.generation {
            reopen(nowUS: nowUS)
            return
        }
        if !freshLeaseSinceClose {
            freshLeaseSinceClose = true
            surfaceSinceLease = false
        }
        announceResyncIfDue(nowUS: nowUS)
    }

    /// The current surface is on screen at `nowUS`: a newly painted frame, or the ordered checkpoint of an unchanged
    /// desktop. A `seq` of 0 is ignored. Counts toward reopening only when it follows a fresh lease.
    public func noteSurfacePresented(seq: UInt32, nowUS: UInt64) {
        guard seq != 0 else { return }
        lastPresentedSeq = seq
        checkExpiry(nowUS: nowUS)
        guard status != .open, awaitingHostConfirmation == nil, freshLeaseSinceClose else { return }
        surfaceSinceLease = true
        updateRecovery { if $0.firstSurfaceAtUS == nil { $0.firstSurfaceAtUS = nowUS } }
        announceResyncIfDue(nowUS: nowUS)
    }

    /// An `INPUT_RESYNC_ACK` arrived at `nowUS`. The gate reopens (`onResumed`, true) only when it echoes the resync
    /// still awaited, of the current generation, with the lease still fresh; any other ack is ignored (false).
    ///
    /// The awaited resync's ack with the lease aged out (only before the gate first opened, where an aged lease keeps
    /// the wait: `checkExpiry`) is false too, but ends the wait: the next lease of its generation reopens the gate
    /// (`ackedOnAgedLease`). The Host answers a resync once, so refusing the ack and still waiting for it would wedge
    /// the gate for the rest of the generation.
    @discardableResult
    public func receiveResyncAck(_ ack: DarkoInputResyncAck, nowUS: UInt64) -> Bool {
        checkExpiry(nowUS: nowUS) // a lease that aged out meanwhile ends the wait: resync again first
        guard status != .open, let pending = awaitingHostConfirmation, ack.acks(pending), let lease,
              lease.generation == pending.generation else { return false }
        guard !isExpired(nowUS: nowUS) else {
            awaitingHostConfirmation = nil
            ackedOnAgedLease = pending
            return false
        }
        reopen(nowUS: nowUS)
        return true
    }

    /// Sends the resync `onResyncReady` announced (`onNeedsResync`), on the newest lease, if it is still due at
    /// `nowUS`: nothing if the lease aged out, the generation moved on without a surface since, or none is waiting.
    @discardableResult
    public func sendReadyResync(nowUS: UInt64) -> DarkoInputResync? {
        guard resyncScheduled else { return nil }
        resyncScheduled = false
        checkExpiry(nowUS: nowUS)
        guard let lease, isResyncDue(nowUS: nowUS) else { return nil }
        let resync = DarkoInputResync(generation: lease.generation, token: lease.token,
                                      surfacePresentedSeq: lastPresentedSeq)
        awaitingHostConfirmation = resync
        freshLeaseSinceClose = false
        surfaceSinceLease = false
        updateRecovery {
            $0.resyncSentAtUS = nowUS
            $0.resyncsSent += 1
        }
        onNeedsResync?(resync)
        return resync
    }

    /// Call where an input is recognised, before any queue hop; send the stamp ahead of the INPUT.
    public func prepareInput(kind: UInt8, nowUS: UInt64) -> ViewerInputLeaseDecision {
        checkExpiry(nowUS: nowUS)
        guard let lease else { return .drop }
        let isRelease = DarkoInputKind.isRelease(kind)
        guard status == .open || isRelease else { return .drop }
        return .stamp(DarkoInputStamp(generation: lease.generation, token: lease.token, isRelease: isRelease))
    }

    /// The lease an action chosen now would be stamped with (a menu press, `MENUBAR_INVOKE`): the newest lease while
    /// the gate is open, nil while it is closed. An aged-out lease closes the gate here, as at `prepareInput`.
    public func freshLease(nowUS: UInt64) -> DarkoInputLease? {
        checkExpiry(nowUS: nowUS)
        guard status == .open else { return nil }
        return lease
    }

    /// A periodic check (a display-link tick, say) so "Connection paused" shows before the user touches anything.
    /// True while paused for an expired lease.
    @discardableResult
    public func pollExpiry(nowUS: UInt64) -> Bool {
        checkExpiry(nowUS: nowUS)
        return isPaused
    }

    /// A new connection: back to waiting for the first lease (`onPaused` fires if the gate was open).
    public func reset() {
        let wasOpen = isOpen
        status = .closed(.awaitingFirstLease)
        lease = nil
        leaseReceivedAtUS = 0
        lastPresentedSeq = 0
        forgetWait()
        resyncScheduled = false
        recovery = nil
        if wasOpen { onPaused?(.awaitingFirstLease) }
    }

    // MARK: Private

    private func isExpired(nowUS: UInt64) -> Bool {
        guard let lease else { return false }
        return nowUS > leaseReceivedAtUS && nowUS - leaseReceivedAtUS > lease.maxAgeUS
    }

    /// Nothing toward reopening counts any more: a resync awaiting its ack is abandoned (a later ack for it is
    /// ignored), and a fresh lease and a surface after it are needed again.
    private func forgetWait() {
        awaitingHostConfirmation = nil
        ackedOnAgedLease = nil
        freshLeaseSinceClose = false
        surfaceSinceLease = false
    }

    /// An aged-out lease closes an open gate; a closed one starts its wait over.
    ///
    /// Not before the gate has opened at all (`.awaitingFirstLease`, which only `init` and `reset` set): nothing was
    /// admitted yet, so there is no pause to show and nothing to start over. An aged lease there only can't carry a
    /// resync (`isResyncDue`) or take an ack (`receiveResyncAck`) until the next one arrives, a heartbeat later, and
    /// the lease, surface and resync already under way all count: a slow first picture must not turn into "Connection
    /// paused" and a second wait. A resync sent there is answered either way (`HostInputLeaseGate.acceptResync`).
    private func checkExpiry(nowUS: UInt64) {
        guard isExpired(nowUS: nowUS), status != .closed(.awaitingFirstLease) else { return }
        forgetWait()
        if status != .closed(.leaseExpired) { close(.leaseExpired, nowUS: nowUS) }
    }

    /// The Host acknowledged this generation's resync: the gate opens.
    private func reopen(nowUS: UInt64) {
        status = .open
        forgetWait()
        updateRecovery { $0.resumedAtUS = nowUS }
        onResumed?()
    }

    private func close(_ reason: ViewerInputPauseReason, nowUS: UInt64) {
        status = .closed(reason)
        forgetWait()
        // A pause that closes again before reopening (an expiry while resyncing) is still the same recovery.
        if recovery?.isComplete ?? true { recovery = Recovery(pausedAtUS: nowUS) }
        onPaused?(reason)
    }

    private func updateRecovery(_ body: (inout Recovery) -> Void) {
        guard var current = recovery, !current.isComplete else { return }
        body(&current)
        recovery = current
    }

    private func isResyncDue(nowUS: UInt64) -> Bool {
        status != .open && awaitingHostConfirmation == nil && freshLeaseSinceClose && surfaceSinceLease
            && lease != nil && !isExpired(nowUS: nowUS)
    }

    private func announceResyncIfDue(nowUS: UInt64) {
        guard !resyncScheduled, isResyncDue(nowUS: nowUS) else { return }
        resyncScheduled = true
        onResyncReady?()
    }
}
