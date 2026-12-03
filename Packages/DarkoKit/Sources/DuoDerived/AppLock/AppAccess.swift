// Adapted from Duo Desktop app/DuoDesktop/AppAccess.swift at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes: public API; the lock-guarded static made Swift 6 safe (a locked box instead of
// `nonisolated(unsafe)`); the notification renamed.
import Foundation

/// What the app lock allows right now, for work that isn't under the lock's overlay: a foreground redial, the host
/// directory sync, background reconnects. Every such start asks this first, and they resume through the same
/// successful unlock (no second prompt). Readable from any thread; whoever owns the lock feeds it, as `AppLock`'s
/// `onAccessChange` reports. Closed until then.
public enum AppAccess {
    public enum State: Equatable, Sendable {
        /// Unlocked and in front: sessions may connect, retry and take input.
        case open
        /// In the background, or back but the lock has not yet decided: nothing new starts.
        case away
        /// Locked: nothing starts until the unlock succeeds.
        case locked
    }

    public static let changed = Notification.Name("DarkoAppAccessChanged")

    private final class Box: @unchecked Sendable {
        let lock = NSLock()
        var current: State = .locked
    }

    private static let box = Box()

    public static var state: State { box.lock.withLock { box.current } }
    public static var isOpen: Bool { state == .open }

    /// Main thread. Posts `changed` (object: the new State) when it changes.
    @MainActor
    public static func set(_ new: State) {
        let changed = box.lock.withLock { () -> Bool in
            guard box.current != new else { return false }
            box.current = new
            return true
        }
        if changed { NotificationCenter.default.post(name: Self.changed, object: new) }
    }
}
