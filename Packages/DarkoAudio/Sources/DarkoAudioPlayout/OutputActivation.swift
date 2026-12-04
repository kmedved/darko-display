// DarkoAudio — whether the Viewer's output may start its engine after a start was refused. Pure (Swift only),
// every platform.
//
// Copyright 2026 darko-display contributors. Licensed under the Apache License, Version 2.0 (see LICENSE).

/// Whether the Viewer's output may start its engine. If the system refuses a start, later starts are
/// blocked until something says one may work again, so a refusal is not retried on every packet.
///
/// - iOS: the app becoming active again, an interruption's end that says "should resume", or unmuting
///   (`clear`). An interruption blocks until then (`interrupted`).
/// - macOS has no audio session and no interruptions, so none of those come. A refused start (no output
///   device, a device another app holds, a HAL error) is tried again by itself after `retryAfter`, the
///   wait doubling up to `retryMax` while it keeps failing. It is also tried again at once when the
///   default output device changes, a session starts, or the person unmutes (`clear`). Before this
///   value, one refusal left a Mac Viewer silent until a mute and unmute.
///
/// A start that works (`started`) puts the wait back to `retryAfter`. AudioOutput keeps one on its queue;
/// times are its monotonic seconds.
public struct OutputActivation: Equatable, Sendable {
    /// macOS: the first wait after a refusal, and the longest.
    public static let retryAfter = 1.0
    public static let retryMax = 30.0

    /// A start was refused, or the session was interrupted, and nothing has cleared it.
    public private(set) var blocked = false
    /// When a refused start is tried again by itself (macOS). Nil means only `clear` unblocks it.
    public private(set) var retryAt: Double?
    /// The wait after the next refusal.
    public private(set) var wait = Self.retryAfter

    public init() {}

    /// A start refused at `now`. With `retries` (macOS), it is tried again after the wait, which then
    /// doubles. Without (iOS), it stays blocked until `clear`.
    public mutating func refused(at now: Double, retries: Bool) {
        blocked = true
        if retries {
            retryAt = now + wait
            wait = min(wait * 2, Self.retryMax)
        } else {
            retryAt = nil
        }
    }

    /// iOS: the system deactivated the session. No start until `clear`.
    public mutating func interrupted() {
        blocked = true
        retryAt = nil
    }

    /// Something that may let a start work: unmuting, the app active again, an interruption's end that
    /// says resume, the default output device changing, a new session. The next packet tries again.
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
