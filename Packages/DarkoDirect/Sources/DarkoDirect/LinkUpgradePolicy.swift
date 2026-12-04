// darko-display (MIT). When a Viewer session on another path moves up to the USB cable (M3 blueprint §2.6).
//
// The plug-in signal is `DirectLinks` listing the Host on a wired interface (not the path monitor: a link-local-only
// NCM interface may not show in the default path). The move ends the session (CONNECTION_CLOSE goes over the
// still-working path) and reconnects with USB first: one handshake at about 1 ms RTT plus a repaint, inside the
// Host's lock grace. It happens only when every one of these holds:
// - the cable has been listed for `cableSettle`;
// - `pathHysteresis` has passed since the last move up;
// - after failed moves, the backoff `upWait(f) = min(5·2^f, 60) s` has expired;
// - the listing isn't refused (its handshake failed lately: `DirectLinks.refuse`).
// A session already on USB never moves.
public import GlassActTransport

public struct LinkUpgradePolicy: Sendable, Equatable {
    public static let cableSettle: Duration = .seconds(2)
    public static let pathHysteresis: Duration = .seconds(5)
    public static let maxUpWait: Duration = .seconds(60)

    /// The backoff after `f + 1` consecutive failed moves: 5, 10, 20, 40, then 60 s.
    public static func upWait(_ f: Int) -> Duration {
        let seconds = 5 << min(max(f, 0), 4)
        return min(.seconds(seconds), maxUpWait)
    }

    public enum Decision: Sendable, Equatable {
        /// Nothing to do (no cable, already on USB, not connected, or the listing is refused).
        case stay
        /// Not yet: decide again at this time.
        case wait(until: ContinuousClock.Instant)
        /// End the session (keeping the window choice) and reconnect with USB first.
        case moveUp
    }

    public private(set) var lastMoveUp: ContinuousClock.Instant?
    public private(set) var failures = 0
    public private(set) var lastFailure: ContinuousClock.Instant?

    public init() {}

    /// - Parameters:
    ///   - current: the live session's path kind (nil: not connected; the selector already puts USB first).
    ///   - cableListedSince: when `DirectLinks` first listed the Host on a wired interface (nil: not listed).
    ///   - refused: that listing is refused.
    public func decide(current: PacketPathInfo.Kind?, cableListedSince: ContinuousClock.Instant?, refused: Bool,
                       now: ContinuousClock.Instant) -> Decision {
        guard let current, current != .usb, let listedSince = cableListedSince, !refused else { return .stay }
        var due = listedSince + Self.cableSettle
        if let lastMoveUp { due = max(due, lastMoveUp + Self.pathHysteresis) }
        if failures > 0, let lastFailure { due = max(due, lastFailure + Self.upWait(failures - 1)) }
        return now >= due ? .moveUp : .wait(until: due)
    }

    /// A move up started now.
    public mutating func didMoveUp(at now: ContinuousClock.Instant) {
        lastMoveUp = now
    }

    /// The move up failed (the USB handshake didn't complete): back off.
    public mutating func moveFailed(at now: ContinuousClock.Instant) {
        failures += 1
        lastFailure = now
    }

    /// The session reached ready over USB: the backoff resets.
    public mutating func moveSucceeded() {
        failures = 0
        lastFailure = nil
    }
}
