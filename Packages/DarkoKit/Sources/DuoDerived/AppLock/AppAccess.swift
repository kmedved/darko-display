// Adapted from Duo Desktop app/DuoDesktop/AppAccess.swift at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes: only the state; `AppLock` reports it (`access`, `onAccessChange`) instead of a global.

/// What the app lock allows right now, for work that isn't under the lock's overlay: a foreground redial, the host
/// directory sync, background reconnects. Every such start asks this first, and they resume through the same
/// successful unlock (no second prompt).
public enum AppAccess {
    public enum State: Equatable, Sendable {
        /// Unlocked and in front: sessions may connect, retry and take input.
        case open
        /// In the background, or back but the lock has not yet decided: nothing new starts.
        case away
        /// Locked: nothing starts until the unlock succeeds.
        case locked
    }
}
