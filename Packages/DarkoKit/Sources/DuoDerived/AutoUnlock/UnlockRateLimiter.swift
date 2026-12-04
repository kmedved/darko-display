// Adapted from Duo Desktop app/DuoDesktop/AutoUnlock.swift (`AutoUnlockFailures`: stop after misses in a row) at
// 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes (extras blueprint §2.3): moved to the Host side and made independent of any one Viewer, so a
// stale saved password can't lock the Mac's account (macOS and MDM lock accounts out after 5–10 wrong passwords):
// - per Viewer key, in memory: one typed attempt per lock epoch, and a 15-minute cooldown after a wrong password;
// - global, persisted (`darko.unlock.consecutiveWrong`): after 2 wrong passwords in a row from any keys, everything is
//   refused until the Mac is unlocked some other way (any observed unlock clears it);
// - global, in memory: at most 3 typed attempts in any 10 minutes.
// Worst case: 2 wrong passwords between real unlocks. Pure apart from the one UserDefaults counter; the clock (a
// monotonic uptime) is injected.
import DarkoCore
import Foundation

public final class UnlockRateLimiter {
    public static let cooldownAfterWrong: TimeInterval = 15 * 60
    public static let hardStopAfter = 2
    public static let windowCap = 3
    public static let window: TimeInterval = 10 * 60
    public static let consecutiveWrongKey = "darko.unlock.consecutiveWrong"

    public enum Verdict: Equatable, Sendable {
        case allowed
        /// This key already had its typed attempt for this lock.
        case alreadyTriedThisEpoch
        /// This key typed a wrong password less than 15 minutes ago.
        case coolingDown(retryAfter: TimeInterval)
        /// Two wrong passwords in a row: nothing until the Mac is unlocked another way.
        case stoppedUntilUnlocked
        /// Three typed attempts in the last 10 minutes.
        case capReached(retryAfter: TimeInterval)

        public var isAllowed: Bool { self == .allowed }

        /// For `LOCK_STATE.retryAfterSec` / `UNLOCK_RESULT.retryAfterSec`: whole seconds, rounded up; 0 when there is
        /// no known time (allowed, or until an unlock).
        public var retryAfterSec: UInt16 {
            switch self {
            case let .coolingDown(t), let .capReached(t): UInt16(min(Double(UInt16.max), max(0, t.rounded(.up))))
            case .allowed, .alreadyTriedThisEpoch, .stoppedUntilUnlocked: 0
            }
        }
    }

    private let defaults: UserDefaults
    private let clock: () -> TimeInterval
    private var triedEpoch: [String: UInt16] = [:]
    private var cooldownUntil: [String: TimeInterval] = [:]
    private var typedAt: [TimeInterval] = []

    /// `clock`: monotonic seconds (`ProcessInfo.systemUptime` on the Host).
    public init(defaults: UserDefaults = .standard, clock: @escaping () -> TimeInterval) {
        self.defaults = defaults
        self.clock = clock
    }

    /// Wrong passwords in a row, from any keys, since the last observed unlock (persisted).
    public var consecutiveWrong: Int { max(0, defaults.integer(forKey: Self.consecutiveWrongKey)) }

    /// May `key` (the Viewer's key fingerprint) have something typed for lock `epoch` now? Changes nothing.
    public func check(key: String, epoch: UInt16) -> Verdict {
        let key = HostFingerprint.canonical(key)
        let now = clock()
        if consecutiveWrong >= Self.hardStopAfter { return .stoppedUntilUnlocked }
        if let until = cooldownUntil[key], now < until { return .coolingDown(retryAfter: until - now) }
        if triedEpoch[key] == epoch { return .alreadyTriedThisEpoch }
        let recent = typedAt.filter { now - $0 < Self.window }
        if recent.count >= Self.windowCap, let oldest = recent.min() {
            return .capReached(retryAfter: oldest + Self.window - now)
        }
        return .allowed
    }

    /// The Host is typing for `key` now (after the typing gate said ready): the epoch's attempt and a slot in the
    /// 10-minute cap are used. Requests that typed nothing (not ready, not locked, invalid) never get here.
    public func recordTyped(key: String, epoch: UInt16) {
        let now = clock()
        triedEpoch[HostFingerprint.canonical(key)] = epoch
        typedAt = typedAt.filter { now - $0 < Self.window } + [now]
    }

    /// The typed attempt's outcome. Only `wrongPassword` counts: it starts the key's cooldown and adds to the global
    /// run; `unlocked` clears the run.
    public func recordResult(_ result: UnlockResultCode, key: String) {
        switch result {
        case .wrongPassword:
            cooldownUntil[HostFingerprint.canonical(key)] = clock() + Self.cooldownAfterWrong
            defaults.set(consecutiveWrong + 1, forKey: Self.consecutiveWrongKey)
        case .unlocked:
            observedUnlock()
        default:
            break
        }
    }

    /// The Mac was unlocked, by any means (`ScreenLockMonitor`): the global run of wrong passwords is over. Per-key
    /// cooldowns stay: that key's saved password is still the wrong one.
    public func observedUnlock() {
        defaults.removeObject(forKey: Self.consecutiveWrongKey)
    }

    /// `key`'s last `wrongPassword` was no miss after all: the Mac unlocked moments after the Host gave up on it (a
    /// slow but correct unlock). Its cooldown ends, and it leaves the global run (when still counted there). The
    /// epoch's one attempt stays used.
    public func retractWrong(key: String) {
        cooldownUntil[HostFingerprint.canonical(key)] = nil
        let run = consecutiveWrong
        if run > 1 {
            defaults.set(run - 1, forKey: Self.consecutiveWrongKey)
        } else {
            defaults.removeObject(forKey: Self.consecutiveWrongKey)
        }
    }
}
