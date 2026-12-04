// Adapted from Duo Desktop patches/glassact-auto-unlock.patch (Sources/GlassActCore/UnlockTypingGate.swift) at
// 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes (extras blueprint §2.4): moved into DuoDerived for the Host's `HostUnlockService`; the lock
// screen reading gains `onConsole`, and a session that is not on the console (fast user switching: another user has
// the screen) answers `.notLocked`, so nothing is ever typed into another user's lock screen. Fable review §2: no more
// typing without the field signal (Duo's `fallbackSettle`): a password typed blind may land in whatever has the
// keyboard, so a lock screen that never shows its field is `.notReady` at the deadline.
//
// WHEN the Host types the Mac password. Typing the moment the request arrives is too early when the Mac has just
// locked: the lock screen's password field doesn't exist yet. The gate waits until the lock screen can take the
// password: still locked and on the console, the display awake (asleep: the Host wakes it), and the password field
// holding the keyboard (secure keyboard entry on, or the lock screen's window on screen) for a short settle time. If
// the field signal never shows, nothing is typed: the gate answers `.notReady` at its deadline.
// Pure and step-driven, so it is tested without a lock screen. It never sees the password.

/// What the Host can see of the lock screen right now (no new permission needed for any of it).
public struct UnlockLockScreen: Equatable, Sendable {
    /// The session reports the screen locked.
    public var locked: Bool
    /// This user's session has the console (`kCGSessionOnConsoleKey`).
    public var onConsole: Bool
    /// The main display is awake.
    public var displayAwake: Bool
    /// The lock screen's password field has the keyboard (secure keyboard entry on) or its window is on screen.
    public var fieldReady: Bool

    public init(locked: Bool, onConsole: Bool = true, displayAwake: Bool, fieldReady: Bool) {
        self.locked = locked
        self.onConsole = onConsole
        self.displayAwake = displayAwake
        self.fieldReady = fieldReady
    }
}

public struct UnlockTypingGate: Sendable {
    public enum Step: Equatable, Sendable {
        /// Not ready yet: look again shortly.
        case wait
        /// The display is asleep: wake it (and look again).
        case wakeDisplay
        /// Ready: type the password and Return now. Given once, and only on the field signal (`fieldSeen` is always
        /// true; kept for source compatibility).
        case type(fieldSeen: Bool)
        /// The screen is no longer locked, or no longer this user's: type nothing.
        case notLocked
        /// The lock screen never became ready in time: type nothing.
        case notReady
        /// The gate already gave its answer.
        case finished
    }

    /// How often the Host looks.
    public static let interval: Double = 0.1
    /// The ready state must hold this long before typing.
    public static let settle: Double = 0.4
    /// Duo's fallback: awake and locked this long with no field signal counted as ready. No longer used (nothing is
    /// typed without the field signal); kept for source compatibility.
    public static let fallbackSettle: Double = 2.5
    /// Give up (type nothing) after this long.
    public static let deadline: Double = 10
    /// While the display stays asleep, wake it again this often.
    public static let wakeEvery: Double = 2

    private let start: Double
    private var awakeSince: Double?
    private var fieldSince: Double?
    private var lastWake: Double?
    public private(set) var finished = false

    public init(now: Double) { start = now }

    public mutating func step(now: Double, _ s: UnlockLockScreen) -> Step {
        guard !finished else { return .finished }
        guard s.locked else { finished = true; return .notLocked }
        guard s.onConsole else { finished = true; return .notLocked }
        guard s.displayAwake else {
            awakeSince = nil
            fieldSince = nil
            if now - start >= Self.deadline { finished = true; return .notReady }
            if let w = lastWake, now - w < Self.wakeEvery { return .wait }
            lastWake = now
            return .wakeDisplay
        }
        if awakeSince == nil { awakeSince = now }
        if s.fieldReady {
            if fieldSince == nil { fieldSince = now }
        } else {
            fieldSince = nil
        }
        if let f = fieldSince, now - f >= Self.settle { finished = true; return .type(fieldSeen: true) }
        // No positive field signal yet: never type blind, however long the display has been awake and locked.
        if now - start >= Self.deadline { finished = true; return .notReady }
        return .wait
    }
}
