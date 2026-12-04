// The input freshness lease's two state machines (`DarkoFeatures.inputLease`; wire in DarkoWireInputLease.swift).
// Pure and deterministic: every clock reading is passed in (`nowUS`, the caller's monotonic microsecond clock; the
// Host's and the Viewer's clocks are never compared), and nothing here imports GlassAct or UIKit.
//
// Host: `HostInputLeaseGate` issues tokens, and at the shared input boundary, before anything is injected, refuses
// every INPUT whose stamp is missing, of another generation, unknown, or older than its lease's age limit by the
// Host's clock, even when a newer token has been issued since. It tracks exactly which buttons and keys this session
// injected, so a refusal or an invalidation lets go of those (once, at the last accepted pointer) and of nothing
// else, and an up whose down was refused is never injected. While it holds any, a Viewer that has echoed nothing
// fresh (`INPUT_LEASE_ACK`, or a valid stamp) for the age limit is gone: the gate lets go of them itself and moves to
// a new generation (`checkHeldInputDeadline`), instead of leaving a drag or a key down for the rest of a blackout.
//
// Viewer: `ViewerInputLeaseState` stamps at recognition time while its lease is fresh, closes ("Connection paused")
// the moment the lease ages out, and reopens only after a fresh lease, a surface presented since it
// (`INPUT_RESYNC`), and the Host's acknowledgement of that very resync (`INPUT_RESYNC_ACK`). Nothing is buffered for
// later.

/// Glass Act INPUT kinds (DESIGN §3.8) as the lease sees them: the low 7 bits (0x80 marks agent input). Key events
/// carry the key code in `x` and CGEventFlags in `a`; button events the click count in `a` and the button in `b`.
public enum DarkoInputKind {
    public static let move: UInt8 = 1
    public static let buttonDown: UInt8 = 2
    public static let buttonUp: UInt8 = 3
    public static let scrollLines: UInt8 = 4
    public static let keyDown: UInt8 = 5
    public static let keyUp: UInt8 = 6
    public static let scrollPoints: UInt8 = 7
    public static let agentFlag: UInt8 = 0x80

    /// The kind without the agent flag.
    public static func base(_ kind: UInt8) -> UInt8 { kind & ~agentFlag }
    /// A button up or a key up (`INPUT_STAMP.isRelease`).
    public static func isRelease(_ kind: UInt8) -> Bool {
        let k = base(kind)
        return k == buttonUp || k == keyUp
    }
}

/// An INPUT the Host makes up to let go of something this session pressed: a button up at the last accepted pointer
/// position (`a` = the press's click count, `b` = button) or a key up (`x` = key code, flags 0). The caller injects
/// these, in order, exactly as it would an accepted INPUT.
public struct SyntheticRelease: Equatable, Sendable, CustomStringConvertible {
    public var kind: UInt8
    public var x: Int
    public var y: Int
    public var a: Int
    public var b: Int

    public init(kind: UInt8, x: Int, y: Int, a: Int, b: Int) {
        self.kind = kind
        self.x = x
        self.y = y
        self.a = a
        self.b = b
    }

    public static func buttonUp(button: Int, x: Int, y: Int, clicks: Int) -> SyntheticRelease {
        SyntheticRelease(kind: DarkoInputKind.buttonUp, x: x, y: y, a: clicks, b: button)
    }

    public static func keyUp(keyCode: Int) -> SyntheticRelease {
        SyntheticRelease(kind: DarkoInputKind.keyUp, x: keyCode, y: 0, a: 0, b: 0)
    }

    public var description: String { "k\(kind)(\(x),\(y),\(a),\(b))" }
}

// MARK: - Host

/// Why the Host refused an INPUT.
public enum HostInputDropReason: Equatable, Sendable, CaseIterable {
    /// No `INPUT_STAMP` came ahead of it.
    case missingStamp
    /// The stamp's `isRelease` disagrees with the INPUT's kind.
    case mismatchedStamp
    /// Stamped in a generation the Host has since invalidated (or never issued).
    case staleGeneration
    /// A token this generation never issued, or one so old it has left the history.
    case unknownToken
    /// Older than its lease's `maxAgeMs` by the Host's clock, measured from issue.
    case expired
    /// The generation is new and the Viewer has not resynced on it yet.
    case awaitingResync
    /// A valid stamp, but an up for a button or key this session never pressed (or already let go of).
    case orphanRelease
}

/// What the Host does with one INPUT.
public enum HostInputDecision: Equatable, Sendable {
    /// Inject it.
    case allow
    /// Drop it; inject `syntheticReleases` (often none) in its place.
    case drop(HostInputDropReason, syntheticReleases: [SyntheticRelease])

    public var isAllowed: Bool { self == .allow }

    public var syntheticReleases: [SyntheticRelease] {
        if case let .drop(_, releases) = self { releases } else { [] }
    }

    public var dropReason: HostInputDropReason? {
        if case let .drop(reason, _) = self { reason } else { nil }
    }
}

/// What the Host does with one `INPUT_RESYNC`. The Viewer cleared its own gesture and key state when its gate closed,
/// so it holds nothing: every button and key this session still has down is let go of first (`syntheticReleases`).
public enum HostInputResyncOutcome: Equatable, Sendable {
    /// In step: input is admitted again. Send `lease` now, then `ack` (`INPUT_RESYNC_ACK`, echoing the resync): the
    /// Viewer reopens on it.
    case accepted(lease: DarkoInputLease, syntheticReleases: [SyntheticRelease], ack: DarkoInputResyncAck)
    /// The resync's token had already aged out (or was never issued): the generation moves on so the Viewer resyncs
    /// again on a token it can still use. Send `lease` (the new generation's) now, and no ack: the Viewer stays
    /// closed until it has resynced on the new generation.
    case restarted(lease: DarkoInputLease, syntheticReleases: [SyntheticRelease])
    /// Nothing to do: an older generation's resync (a newer lease is already on its way), or one without a
    /// presented surface.
    case ignored(IgnoreReason)

    public enum IgnoreReason: Equatable, Sendable {
        case staleGeneration
        case noSurface
    }

    /// The lease to send now, if any.
    public var lease: DarkoInputLease? {
        switch self {
        case let .accepted(lease, _, _), let .restarted(lease, _): lease
        case .ignored: nil
        }
    }

    public var syntheticReleases: [SyntheticRelease] {
        switch self {
        case let .accepted(_, releases, _), let .restarted(_, releases): releases
        case .ignored: []
        }
    }

    /// The `INPUT_RESYNC_ACK` to send after `lease` (accepted only).
    public var ack: DarkoInputResyncAck? {
        if case let .accepted(_, _, ack) = self { ack } else { nil }
    }

    public var isAccepted: Bool {
        if case .accepted = self { true } else { false }
    }
}

/// The Host's side of the lease, at the shared input boundary before injection. A value type with no locks: keep it
/// confined to the one serial queue that sees the control stream's `INPUT_STAMP`, `INPUT`, `INPUT_RESYNC` and
/// `INPUT_LEASE_ACK` in order, and runs the heartbeat (the type is `Sendable` so it can be handed to that queue).
///
/// Per session: `issueLease(nowUS:)` every `heartbeatMs` (unchanged desktops included), and at once after
/// `invalidateGeneration(reason:)` or an accepted resync; `stageStamp(_:)` for each `INPUT_STAMP`, then
/// `evaluateInput(...)` for the INPUT right behind it; `acceptResync(_:nowUS:)` for each `INPUT_RESYNC` (send the
/// outcome's lease, then its ack); `noteLeaseAck(_:nowUS:)` for each `INPUT_LEASE_ACK`; and on every heartbeat,
/// before issuing, `checkHeldInputDeadline(nowUS:)` (when it fires, inject its releases and send its lease instead).
/// A new gate starts awaiting the Viewer's first resync. Tokens count up from `firstToken`, so later tokens compare
/// greater (serial-number order on 32 bits).
public struct HostInputLeaseGate: Sendable {
    /// Tokens remembered (at the default heartbeat, 4 s: far beyond the largest age limit).
    public static let tokenHistory = 32
    public static let defaultHeartbeatMs: UInt16 = 125
    /// The adaptive age limit stays within these bounds.
    public static let maxAgeBoundsMs: ClosedRange<UInt16> = 350 ... 800
    /// Slack added to the age limit for scheduling.
    public static let maxAgeMarginMs: UInt64 = 50

    /// Why every outstanding token stopped counting.
    public enum InvalidationReason: Equatable, Sendable, CaseIterable {
        case displaySwitch
        case windowSwitch
        case reconnect
        case wake
        /// The link went silent past the age limit.
        case blackoutExpired
        /// A resync arrived on a token that had already aged out (`acceptResync`).
        case staleResync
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
    public private(set) var lastInvalidation: InvalidationReason?
    /// The position of the last accepted move, button down or button up: where synthetic button ups go.
    public private(set) var lastPointer: (x: Int, y: Int)?
    /// When the Viewer last showed it is reachable (Host clock): a valid `INPUT_LEASE_ACK`, a stamp that passed, or an
    /// accepted resync. Nil until the first.
    public private(set) var lastViewerEchoUS: UInt64?

    /// This generation's tokens, oldest first, at most `tokenHistory`.
    private var issued: [Issued] = []
    private var nextToken: UInt32
    private var staged: DarkoInputStamp?
    private var buttons: [Int: Held] = [:]
    private var keys: [Int: Held] = [:]

    /// `heartbeatMs` is clamped to the wire's range; a `generation` or `firstToken` of 0 becomes 1.
    public init(heartbeatMs: UInt16 = HostInputLeaseGate.defaultHeartbeatMs, generation: UInt16 = 1,
                firstToken: UInt32 = 1) {
        let range = DarkoInputLease.heartbeatRange
        self.heartbeatMs = min(range.upperBound, max(range.lowerBound, heartbeatMs))
        self.generation = max(1, generation)
        nextToken = max(1, firstToken)
        maxAgeMs = Self.maxAgeMs(rttUS: 0, jitterUS: 0, heartbeatMs: self.heartbeatMs)
    }

    /// The age limit for a link: `2·heartbeat + 2·RTT + jitter + 50 ms`, rounded up to whole milliseconds and kept
    /// within 350…800 ms.
    public static func maxAgeMs(rttUS: UInt64, jitterUS: UInt64, heartbeatMs: UInt16) -> UInt16 {
        let cap: UInt64 = 60_000_000 // no overflow, whatever a bad estimate says
        let us = 2 * UInt64(heartbeatMs) * 1000 + 2 * min(rttUS, cap) + min(jitterUS, cap) + maxAgeMarginMs * 1000
        let ms = (us + 999) / 1000
        let bounds = maxAgeBoundsMs
        return UInt16(min(UInt64(bounds.upperBound), max(UInt64(bounds.lowerBound), ms)))
    }

    /// A new RTT / jitter estimate: leases issued from now on carry the matching age limit. Tokens already issued
    /// keep their own.
    public mutating func updateLinkEstimate(rttUS: UInt64, jitterUS: UInt64) {
        maxAgeMs = Self.maxAgeMs(rttUS: rttUS, jitterUS: jitterUS, heartbeatMs: heartbeatMs)
    }

    /// A new token in the current generation, issued at `nowUS`. Send it to the Viewer as `INPUT_LEASE`.
    public mutating func issueLease(nowUS: UInt64) -> DarkoInputLease {
        let token = nextToken
        nextToken = nextToken == .max ? 1 : nextToken + 1
        let lease = DarkoInputLease(generation: generation, token: token, maxAgeMs: maxAgeMs,
                                    heartbeatMs: heartbeatMs)
        issued.append(Issued(token: token, issuedUS: nowUS, maxAgeUS: lease.maxAgeUS))
        if issued.count > Self.tokenHistory { issued.removeFirst(issued.count - Self.tokenHistory) }
        return lease
    }

    /// Every outstanding token stops counting: the generation moves on, nothing is admitted until the Viewer
    /// resyncs, and every button and key this session still has down is let go of, once, at the last accepted
    /// pointer. Inject the returned releases before acting on `reason` (before the display switches, say), then send
    /// `issueLease(nowUS:)` at once.
    public mutating func invalidateGeneration(reason: InvalidationReason) -> [SyntheticRelease] {
        let releases = releaseAll()
        generation = generation == .max ? 1 : generation + 1
        issued.removeAll()
        staged = nil
        awaitingResync = true
        lastInvalidation = reason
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
        if let reason = tokenProblem(stamp.generation, stamp.token, nowUS: nowUS) {
            return refuse(reason, stamp: stamp)
        }
        lastViewerEchoUS = nowUS // a young token of this generation: the Viewer is reachable now
        guard !awaitingResync else { return refuse(.awaitingResync, stamp: stamp) }
        switch DarkoInputKind.base(kind) {
        case DarkoInputKind.move:
            lastPointer = (x, y)
        case DarkoInputKind.buttonDown:
            lastPointer = (x, y)
            buttons[b] = Held(token: buttons[b]?.token ?? stamp.token, clicks: max(1, a))
        case DarkoInputKind.buttonUp:
            guard buttons.removeValue(forKey: b) != nil else { return .drop(.orphanRelease, syntheticReleases: []) }
            lastPointer = (x, y)
        case DarkoInputKind.keyDown:
            if keys[x] == nil { keys[x] = Held(token: stamp.token, clicks: 0) }
        case DarkoInputKind.keyUp:
            guard keys.removeValue(forKey: x) != nil else { return .drop(.orphanRelease, syntheticReleases: []) }
        default:
            break // scrolls and kinds the gate doesn't track
        }
        return .allow
    }

    /// One `INPUT_RESYNC` at `nowUS`. Accepted, it carries the `INPUT_RESYNC_ACK` that reopens the Viewer; a resync
    /// whose token aged out on the way restarts the generation instead, with no ack.
    public mutating func acceptResync(_ resync: DarkoInputResync, nowUS: UInt64) -> HostInputResyncOutcome {
        guard resync.generation == generation else { return .ignored(.staleGeneration) }
        guard resync.surfacePresentedSeq != 0 else { return .ignored(.noSurface) }
        let releases = releaseAll()
        guard tokenProblem(resync.generation, resync.token, nowUS: nowUS) == nil else {
            _ = invalidateGeneration(reason: .staleResync)
            return .restarted(lease: issueLease(nowUS: nowUS), syntheticReleases: releases)
        }
        awaitingResync = false
        lastViewerEchoUS = nowUS
        return .accepted(lease: issueLease(nowUS: nowUS), syntheticReleases: releases,
                         ack: DarkoInputResyncAck(acking: resync))
    }

    /// One `INPUT_LEASE_ACK` at `nowUS`. It counts (true) only for a token of the current generation still within its
    /// age limit: a round trip that came back in time. An echo of an older generation, or one that took longer than
    /// the age limit, says nothing about now.
    @discardableResult
    public mutating func noteLeaseAck(_ ack: DarkoInputLeaseAck, nowUS: UInt64) -> Bool {
        guard tokenProblem(ack.generation, ack.token, nowUS: nowUS) == nil else { return false }
        lastViewerEchoUS = nowUS
        return true
    }

    /// The held-input watchdog, on every heartbeat (before issuing). While this session holds any button or key and
    /// the Viewer has shown nothing for longer than the age limit (`lastViewerEchoUS`), its own up cannot reach the
    /// Mac in time: the generation expires (`.blackoutExpired`), what this session held is let go of once, at the
    /// last accepted pointer, and the new generation's lease is issued. Inject `syntheticReleases`, then send `lease`
    /// in place of the heartbeat's. Nil while nothing is held or the Viewer is in touch.
    public mutating func checkHeldInputDeadline(nowUS: UInt64)
        -> (lease: DarkoInputLease, syntheticReleases: [SyntheticRelease])? {
        guard !buttons.isEmpty || !keys.isEmpty else { return nil }
        let lastEcho = lastViewerEchoUS ?? 0
        guard nowUS > lastEcho, nowUS - lastEcho > UInt64(maxAgeMs) * 1000 else { return nil }
        let releases = invalidateGeneration(reason: .blackoutExpired)
        return (issueLease(nowUS: nowUS), releases)
    }

    /// Lets go of every button and key this session still has down (buttons first, at the last accepted pointer;
    /// then keys, modifiers last). For the session's end; the gate uses it on invalidation and resync.
    public mutating func releaseAll() -> [SyntheticRelease] {
        release { _ in true }
    }

    /// Read-only: whether an action stamped `(generation, token)` would be admitted at `nowUS`. True only when the
    /// generation is current and resynced (`awaitingResync` off), the token is one this generation issued and still
    /// remembers, and it is within its age limit by the Host's clock, measured from issue. For a Host action
    /// committed later than its message's receipt, like a menu press (`MENUBAR_INVOKE`'s stamp), checked at receipt
    /// and again right before it is made. `generation` is the wire's u32 (`DarkoMenuBarInvoke.leaseGeneration`):
    /// anything past u16, and 0, is never fresh. Nothing changes: no echo is noted, nothing is released.
    public func isLeaseFresh(generation: UInt32, token: UInt32, nowUS: UInt64) -> Bool {
        guard !awaitingResync, let generation = UInt16(exactly: generation) else { return false }
        return tokenProblem(generation, token, nowUS: nowUS) == nil
    }

    /// Buttons this session has down, ascending.
    public var heldButtons: [Int] { buttons.keys.sorted() }
    /// Key codes this session has down, ascending.
    public var heldKeys: [Int] { keys.keys.sorted() }
    /// Tokens of this generation still remembered.
    public var rememberedTokenCount: Int { issued.count }

    // MARK: Private

    /// Nil when `(generation, token)` is current and young enough at `nowUS`.
    private func tokenProblem(_ generation: UInt16, _ token: UInt32, nowUS: UInt64) -> HostInputDropReason? {
        guard generation == self.generation else { return .staleGeneration }
        guard let entry = issued.last(where: { $0.token == token }) else { return .unknownToken }
        guard nowUS <= entry.issuedUS || nowUS - entry.issuedUS <= entry.maxAgeUS else { return .expired }
        return nil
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
        return out
    }

    /// `a` was issued no later than `b` (serial-number order on 32 bits).
    static func isAtOrBefore(_ a: UInt32, _ b: UInt32) -> Bool { b &- a < 0x8000_0000 }

    /// ⌘ ⇧ ⇪ ⌥ ⌃ (left and right) and fn: ANSI key codes 54…63.
    static func isModifier(_ keyCode: Int) -> Bool { (54 ... 63).contains(keyCode) }
}

// MARK: - Viewer

/// Why the Viewer's input gate is closed.
public enum ViewerInputPauseReason: Equatable, Sendable {
    /// The session is starting: no lease yet, or no surface presented since it.
    case awaitingFirstLease
    /// The lease aged out: "Connection paused".
    case leaseExpired
    /// The Host invalidated its tokens (display or window switch, wake…): waiting to resync on the new generation.
    case generationChanged
}

/// What the Viewer does with one input it just recognised.
public enum ViewerInputLeaseDecision: Equatable, Sendable {
    /// Send `INPUT_STAMP` with this, immediately ahead of the INPUT, and never re-stamp it.
    case stamp(DarkoInputStamp)
    /// Drop it. Nothing is kept for later.
    case drop

    public var stamp: DarkoInputStamp? {
        if case let .stamp(s) = self { s } else { nil }
    }
}

/// The Viewer's side of the lease. Main-actor: `prepareInput` is called synchronously where a gesture or key is
/// recognised, before any hop to a send queue, and the session feeds leases and presented surfaces on the main actor
/// too.
///
/// Open while the newest lease is younger than its `maxAgeMs` (from receipt) and the Host has acknowledged the
/// Viewer's resync on its generation. The moment the lease ages out, at the next `prepareInput`, `pollExpiry` or `receiveLease`, the gate
/// closes and `onPaused` fires once (clear gesture and modifier state; show "Connection paused" for
/// `.leaseExpired`). Closed, every new press, move, drag, scroll, key down or repeat is dropped; ups (button up, key
/// up) still go out, stamped with the last lease, so the Host can let go of what it holds (it injects such an up only
/// if its token is still young; otherwise it releases at the last accepted pointer). Once a fresh lease has arrived
/// and a surface has been presented since then, `onNeedsResync` fires (send that `INPUT_RESYNC` now) and the gate
/// waits, still closed, for the Host's word (`awaitingHostConfirmation`). It reopens, and `onResumed` fires, only on
/// the `INPUT_RESYNC_ACK` that echoes that very resync (`receiveResyncAck`) while its generation is current and the
/// lease fresh. If the resync's token aged out on the way, the Host answers with a new generation's lease instead:
/// the wait ends, still closed, and the Viewer resyncs on the new generation once a surface follows it. Any other
/// ack (an earlier resync's, an older generation's) is ignored. So the first click after `onResumed` always carries a
/// token the Host is admitting.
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
    /// The gate reopened: the Host acknowledged the resync (`receiveResyncAck`).
    public var onResumed: (() -> Void)?
    /// Send this `INPUT_RESYNC` now. The gate stays closed until its `INPUT_RESYNC_ACK` arrives.
    public var onNeedsResync: ((DarkoInputResync) -> Void)?

    /// A fresh lease has arrived since the gate closed (or since the generation changed).
    private var freshLeaseSinceClose = false
    /// A surface has been presented since that lease.
    private var surfaceSinceLease = false

    public init() {}

    public var isOpen: Bool { status == .open }
    /// Closed because the lease aged out: show "Connection paused".
    public var isPaused: Bool { status == .closed(.leaseExpired) }

    /// An `INPUT_LEASE` arrived at `nowUS`. (Echo it to the Host as `INPUT_LEASE_ACK` too.)
    public func receiveLease(_ newLease: DarkoInputLease, nowUS: UInt64) {
        checkExpiry(nowUS: nowUS)
        if let lease, lease.generation != newLease.generation {
            if status == .open {
                close(.generationChanged)
            } else {
                // The Host has moved on, whether past the resync on its way or because that resync's token had aged
                // out: no ack for it will come. Resync on the new generation, once its surface has been presented.
                awaitingHostConfirmation = nil
                surfaceSinceLease = false
            }
        }
        lease = newLease
        leaseReceivedAtUS = nowUS
        // Open, or waiting for the ack of a resync in this generation (the lease only keeps the wait fresh).
        guard status != .open, awaitingHostConfirmation == nil else { return }
        if !freshLeaseSinceClose {
            freshLeaseSinceClose = true
            surfaceSinceLease = false
        }
        completeIfReady(nowUS: nowUS)
    }

    /// The current surface is on screen at `nowUS`: a newly painted frame, or the ordered checkpoint of an unchanged
    /// desktop. A `seq` of 0 is ignored. Counts toward reopening only when it follows a fresh lease.
    public func noteSurfacePresented(seq: UInt32, nowUS: UInt64) {
        guard seq != 0 else { return }
        lastPresentedSeq = seq
        checkExpiry(nowUS: nowUS)
        guard status != .open, awaitingHostConfirmation == nil, freshLeaseSinceClose else { return }
        surfaceSinceLease = true
        completeIfReady(nowUS: nowUS)
    }

    /// An `INPUT_RESYNC_ACK` arrived at `nowUS`. The gate reopens (`onResumed`, true) only when it echoes the resync
    /// still awaited, of the current generation, with the lease still fresh; any other ack is ignored (false).
    @discardableResult
    public func receiveResyncAck(_ ack: DarkoInputResyncAck, nowUS: UInt64) -> Bool {
        checkExpiry(nowUS: nowUS) // a lease that aged out meanwhile ends the wait: resync again first
        guard status != .open, let pending = awaitingHostConfirmation, ack.acks(pending), let lease,
              lease.generation == pending.generation, !isExpired(nowUS: nowUS) else { return false }
        awaitingHostConfirmation = nil
        status = .open
        freshLeaseSinceClose = false
        surfaceSinceLease = false
        onResumed?()
        return true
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
        awaitingHostConfirmation = nil
        freshLeaseSinceClose = false
        surfaceSinceLease = false
        if wasOpen { onPaused?(.awaitingFirstLease) }
    }

    // MARK: Private

    private func isExpired(nowUS: UInt64) -> Bool {
        guard let lease else { return false }
        return nowUS > leaseReceivedAtUS && nowUS - leaseReceivedAtUS > lease.maxAgeUS
    }

    /// An aged-out lease closes an open gate; a closed one needs a fresh lease (and a surface after it) again, and a
    /// resync awaiting its ack is abandoned (a later ack for it is ignored).
    private func checkExpiry(nowUS: UInt64) {
        guard isExpired(nowUS: nowUS) else { return }
        awaitingHostConfirmation = nil
        freshLeaseSinceClose = false
        surfaceSinceLease = false
        if status != .closed(.leaseExpired) { close(.leaseExpired) }
    }

    private func close(_ reason: ViewerInputPauseReason) {
        status = .closed(reason)
        awaitingHostConfirmation = nil
        freshLeaseSinceClose = false
        surfaceSinceLease = false
        onPaused?(reason)
    }

    /// A fresh lease and a surface presented since: send the resync, and wait (closed) for the Host's ack of it.
    private func completeIfReady(nowUS: UInt64) {
        guard status != .open, awaitingHostConfirmation == nil, freshLeaseSinceClose, surfaceSinceLease, let lease,
              !isExpired(nowUS: nowUS) else {
            return
        }
        let resync = DarkoInputResync(generation: lease.generation, token: lease.token,
                                      surfacePresentedSeq: lastPresentedSeq)
        awaitingHostConfirmation = resync
        freshLeaseSinceClose = false
        surfaceSinceLease = false
        onNeedsResync?(resync)
    }
}
