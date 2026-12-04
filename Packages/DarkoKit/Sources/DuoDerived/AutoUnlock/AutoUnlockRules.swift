// Adapted from Duo Desktop app/DuoDesktop/AutoUnlock.swift (`AutoUnlockRules`, `AutoUnlockFailures`) at 8249be0.
// MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes (extras blueprint §2.2, §2.3): per Host key fingerprint instead of a Mac id; the decision
// reads darko's `LOCK_STATE` (lock epoch, `canUnlock` and its reason) instead of Duo's "available" message; two more
// reasons not to send, `.relayPath` (until the relayed path is fixed, `allowOnRelay = false`) and `.pinMismatch` (the
// password goes only to the exact key it was saved for); one request per lock epoch; `stopAfter` tightened from 2 to
// 1 and counting only a confirmed `wrongPassword` (a timeout or "not ready" typed nothing, or proves nothing);
// `unlockWait` 14 s (longer than the Host's own 12 s check, Fable review §2); darko's local keys; pure notice texts.
import DarkoCore
import Foundation

/// The rules, pure. Per Host: whether to send the saved password, and what an answer means.
public enum AutoUnlockRules {
    /// How long a locked Mac's Host has to send `LOCK_STATE` (after upstream's "screen locked" notice) before the app
    /// says it cannot unlock.
    public static let hostAnswerWait: TimeInterval = 3
    /// From sending to the Host's `typed` (it first waits up to 10 s for the lock screen to be ready). If no `typed`
    /// comes in this long, the wait for the outcome starts anyway.
    public static let typedWait: TimeInterval = 12
    /// From `typed` to `unlocked` / `wrongPassword`: longer than the Host's own 12 s check
    /// (`HostUnlockService.checkMarks`), so a slow but correct unlock is never cut short here.
    public static let unlockWait: TimeInterval = 14
    /// Auto-unlock over a relayed path stays off until the relayed path's fix lands (blueprint §2.1).
    public static let allowOnRelay = false

    /// How this session reaches the Host.
    public enum Path: Equatable, Sendable {
        /// LAN or Tailscale, or ICE host/srflx candidates.
        case direct
        /// Through a TURN relay.
        case relayed
    }

    /// Why the password was NOT sent to a locked Mac whose Unlock Automatically is on. Each is said in a notice.
    public enum NotSent: Equatable, Sendable {
        /// The Host doesn't do auto-unlock (no `.autoUnlock` feature, or no `LOCK_STATE` in time).
        case hostCannotUnlock
        /// The Host said it can't now (`LOCK_STATE.canUnlock == false`), and why.
        case hostRefused(UnlockUnavailableReason)
        /// A confirmed wrong password: nothing is typed again until the password is saved again.
        case stopped
        /// The app lock is off, so the saved password cannot be read.
        case appLockOff
        /// The setting is on but this device has no saved password for this Host (a restored or new device).
        case noSavedPassword
        /// The saved password is there but could not be read.
        case unreadable
        /// The saved password can't be typed (`UnlockPasswordRules`).
        case invalidPassword
        /// The session is relayed and auto-unlock over a relay is off.
        case relayPath
        /// The session's Host key is not the one the password was saved for (or was trusted on first use, or a
        /// "Key changed" alert is up).
        case pinMismatch
    }

    /// What to do now. `quiet`: nothing to do or say (not locked, setting off, a try in flight, this lock already
    /// tried); `wait`: not yet (the app lock is up and will try when passed).
    public enum Decision: Equatable, Sendable {
        case send, wait, quiet
        case notSent(NotSent)
    }

    /// The decision for one Host now.
    /// - lock: the last `LOCK_STATE` (nil: none yet).
    /// - stopped: `AutoUnlockFailures.isStopped` for this Host.
    /// - hostFeature: the features in force (both `EXT_HELLO`s) include `.autoUnlock`.
    /// - pinMatches: `pinMatches(observed:saved:trustOnFirstUse:)`.
    /// - triedEpoch: the lock epoch already sent for on this connection (one request per lock).
    public static func decide(lock: DarkoLockState?, settingOn: Bool, inFlight: Bool, stopped: Bool, appLockOn: Bool,
                              appUnlocked: Bool, hostFeature: Bool, path: Path, pinMatches: Bool,
                              triedEpoch: UInt16? = nil, allowRelay: Bool = allowOnRelay) -> Decision {
        guard settingOn, !inFlight, let lock, lock.state != .unlocked else { return .quiet }
        if triedEpoch == lock.epoch { return .quiet }
        if stopped { return .notSent(.stopped) }
        if !pinMatches { return .notSent(.pinMismatch) }
        if path == .relayed && !allowRelay { return .notSent(.relayPath) }
        if !appLockOn { return .notSent(.appLockOff) }
        if !hostFeature { return .notSent(.hostCannotUnlock) }
        if lock.state == .offConsole {
            return .notSent(.hostRefused(lock.reason == .none ? .offConsole : lock.reason))
        }
        if !lock.canUnlock { return .notSent(.hostRefused(lock.reason)) }
        if !appUnlocked { return .wait }
        return .send
    }

    /// Whether the cover screen should expect the Mac to unlock by itself (it then opens on the dialog spot with the
    /// keyboard down): the same rules as `decide` without "locked" and "in flight".
    public static func expected(settingOn: Bool, stopped: Bool, appUnlocked: Bool, hostFeature: Bool,
                                canUnlock: Bool?, path: Path, pinMatches: Bool,
                                allowRelay: Bool = allowOnRelay) -> Bool {
        settingOn && !stopped && appUnlocked && hostFeature && canUnlock != false && pinMatches
            && (path == .direct || allowRelay)
    }

    /// The password goes only to the exact key it was saved for: the session's observed Host key equals the item's
    /// account, and the dial was not trust-on-first-use.
    public static func pinMatches(observed: String?, saved: String, trustOnFirstUse: Bool) -> Bool {
        guard !trustOnFirstUse, let observed else { return false }
        let o = HostFingerprint.canonical(observed)
        return !o.isEmpty && o == HostFingerprint.canonical(saved)
    }

    // MARK: Local settings (non-secret)

    public static let keyPrefix = "darko.autoUnlock."

    /// The per-Host switch: `darko.autoUnlock.on.<fp>`.
    public static func settingKey(_ fingerprint: String) -> String {
        keyPrefix + "on." + HostFingerprint.canonical(fingerprint)
    }

    /// Confirmed wrong passwords in a row: `darko.autoUnlock.stopped.<fp>`.
    public static func stoppedKey(_ fingerprint: String) -> String {
        keyPrefix + "stopped." + HostFingerprint.canonical(fingerprint)
    }

    public static func isOn(_ fingerprint: String, in d: UserDefaults) -> Bool {
        d.bool(forKey: settingKey(fingerprint))
    }

    public static func setOn(_ on: Bool, fingerprint: String, in d: UserDefaults) {
        if on { d.set(true, forKey: settingKey(fingerprint)) } else { d.removeObject(forKey: settingKey(fingerprint)) }
    }

    // MARK: Words

    /// The notice for a reason not to send. `method`: the device's unlock method (`UnlockMethod.current`).
    public static func notice(_ reason: NotSent, method: UnlockMethod) -> String {
        switch reason {
        case .hostCannotUnlock: "This Mac’s Host can’t unlock it. Update Darko Host on the Mac."
        case let .hostRefused(why): refusedNotice(why)
        case .stopped: stoppedNotice
        case .appLockOff: "Not unlocking: \(method.settingOffText)"
        case .noSavedPassword: "No saved password for this Mac on this device. Turn on Unlock Automatically again."
        case .unreadable: "Couldn’t read this Mac’s saved password. Lock \(UnlockMethod.appName), open it again, then reconnect."
        case .invalidPassword: invalidPasswordNotice
        case .relayPath: "Not unlocking over the internet relay. Connect on the same network or Tailscale to unlock."
        case .pinMismatch: "Not unlocking: this Mac’s key isn’t the one the password was saved for."
        }
    }

    static func refusedNotice(_ why: UnlockUnavailableReason) -> String {
        switch why {
        case .none: "This Mac’s Host can’t unlock it right now."
        case .disabledOnHost: "Unlocking from Darko devices is turned off on this Mac."
        case .noAccessibility: "Darko Host needs Accessibility on the Mac to unlock it."
        case .viewOnly: "This device can only view this Mac, so it can’t unlock it."
        case .agent: "Agents can’t unlock this Mac."
        case .rateLimited: "The Mac isn’t taking more unlock tries for now. Unlock it another way."
        case .offConsole: "Someone else is using this Mac’s screen."
        }
    }

    /// After a confirmed wrong password (no more tries until the password is saved again).
    public static let stoppedNotice =
        "The saved password didn’t unlock the Mac. It won’t be tried again until you save it again in this Mac’s settings."
    public static let invalidPasswordNotice =
        "The saved password has characters that can’t be typed. Save the password again in this Mac’s settings."
    /// No outcome in time (not a miss: nothing proves the password wrong).
    public static let unconfirmedNotice = "Couldn’t tell whether the Mac unlocked. Nothing more will be tried for this lock."

    /// The notice for a final `UNLOCK_RESULT` (nil: nothing to say).
    public static func notice(for result: UnlockResultCode) -> String? {
        switch result {
        case .unlocked, .typed, .notLocked, .staleEpoch: nil
        case .wrongPassword: stoppedNotice
        case .rateLimited: refusedNotice(.rateLimited)
        case .unavailable: refusedNotice(.none)
        case .notReady: "The Mac’s lock screen wasn’t ready, so nothing was typed."
        case .busy: "The Mac is already unlocking."
        case .invalidPassword: invalidPasswordNotice
        }
    }
}

/// One Host's non-secret miss count: confirmed wrong passwords in a row (`UNLOCK_RESULT.wrongPassword`, the only code
/// that counts). After `stopAfter` (1) nothing is typed until the password is saved again, because macOS locks
/// accounts out after repeated wrong passwords. A successful unlock, saving the password again, or turning the
/// setting off clears it.
public enum AutoUnlockFailures {
    public static let stopAfter = 1

    public static func misses(_ fingerprint: String, in d: UserDefaults) -> Int {
        max(0, d.integer(forKey: AutoUnlockRules.stoppedKey(fingerprint)))
    }

    public static func isStopped(_ fingerprint: String, in d: UserDefaults) -> Bool {
        misses(fingerprint, in: d) >= stopAfter
    }

    /// A final result for this Host: `wrongPassword` adds a miss, `unlocked` clears them, anything else changes
    /// nothing. Returns whether the Host is now stopped.
    @discardableResult
    public static func record(_ result: UnlockResultCode, fingerprint: String, in d: UserDefaults) -> Bool {
        if result.countsAsMiss {
            d.set(misses(fingerprint, in: d) + 1, forKey: AutoUnlockRules.stoppedKey(fingerprint))
        } else if result == .unlocked {
            clear(fingerprint, in: d)
        }
        return isStopped(fingerprint, in: d)
    }

    public static func clear(_ fingerprint: String, in d: UserDefaults) {
        d.removeObject(forKey: AutoUnlockRules.stoppedKey(fingerprint))
    }
}
