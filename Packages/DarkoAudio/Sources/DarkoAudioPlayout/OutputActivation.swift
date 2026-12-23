// DarkoAudio — whether the Viewer's output may start its engine after a start was refused. Pure (Swift only),
// every platform.
//
// Copyright 2026 darko-display contributors. Licensed under the Apache License, Version 2.0 (see LICENSE).

/// Whether the Viewer's output may start its engine. If the system refuses a start (no output device, a
/// device another app holds, a HAL error; on iOS a call that has the audio session), later starts are blocked
/// for a while, so a refusal is not retried on every packet: it is tried again after `retryAfter`, the wait
/// doubling up to `retryMax` while it keeps failing. It is also tried at once when something says a start may
/// work (`clear`). An iOS interruption blocks until such an event, with no retry (`interrupted`).
///
/// A start that works (`started`) puts the wait back to `retryAfter`. AudioOutput keeps one on its queue;
/// times are its monotonic seconds.
public struct OutputActivation: Equatable, Sendable {
    /// The first wait after a refusal, and the longest.
    public static let retryAfter = 1.0
    public static let retryMax = 30.0

    /// A start was refused, or the session was interrupted, and nothing has cleared it.
    public private(set) var blocked = false
    /// When a refused start is tried again by itself. Nil means only `clear` unblocks it.
    public private(set) var retryAt: Double?
    /// The wait after the next refusal.
    public private(set) var wait = Self.retryAfter

    public init() {}

    /// A start refused at `now`: tried again after the wait, which then doubles.
    public mutating func refused(at now: Double) {
        blocked = true
        retryAt = now + wait
        wait = min(wait * 2, Self.retryMax)
    }

    /// iOS: the system deactivated the session. No start until `clear`.
    public mutating func interrupted() {
        blocked = true
        retryAt = nil
    }

    /// Something that may let a start work: unmuting; iOS: the app active again, an interruption's end that
    /// says resume; macOS: the default output device changing, a new session. The next packet tries again.
    public mutating func clear() {
        blocked = false
        retryAt = nil
    }

    /// The engine started: nothing is blocked, and the next refusal waits `retryAfter` again.
    public mutating func started() {
        clear()
        wait = Self.retryAfter
    }

    /// Whether a refused start is due to be tried again at `now`. True clears the block (the wait stays as
    /// it is, so a start that is refused again waits longer).
    public mutating func retry(at now: Double) -> Bool {
        guard blocked, let at = retryAt, now >= at else { return false }
        clear()
        return true
    }
}
