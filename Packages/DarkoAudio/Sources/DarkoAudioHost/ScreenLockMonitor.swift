// DarkoAudio — the Mac's screen lock, from loginwindow's distributed notifications and the session dictionary.
//
// Derived in part from Sill (https://github.com/Saffsanity/sill @16a7d44): Sources/SillHost/LockPolicy.swift
// (the notification names and the reading of CGSessionCopyCurrentDictionary). Copyright 2026 Noah Saffer.
// Licensed under the Apache License, Version 2.0 (see LICENSE and NOTICE). Modifications Copyright 2026
// darko-display contributors, under the same license.
//
// Changes from Sill (Apache-2.0 §4(b)):
// - A small main-actor monitor for audio only (Sill's LockPolicy is a full multi-witness gate for every
//   stream): locked while the screen is locked or the session is off the console, unlocked otherwise.
// - The pure reading (`ScreenLockReading`) builds for every platform; the monitor is macOS only.

/// The pure part: what a notification or the session dictionary says. Builds everywhere.
public enum ScreenLockReading {
    /// loginwindow's distributed notifications (registered with `.deliverImmediately`, so none waits while
    /// the Host is not the active app), and whether each means locked.
    public static let notifications: [String: Bool] = [
        "com.apple.screenIsLocked": true,
        "com.apple.screenIsUnlocked": false,
        "com.apple.sessionDidMoveOffConsole": true,
        "com.apple.sessionDidMoveOnConsole": false,
    ]

    /// CGSessionCopyCurrentDictionary's reading: none (no GUI session for this process) counts as locked;
    /// off the console unless `kCGSSessionOnConsoleKey` is true; locked with `CGSSessionScreenIsLocked`
    /// anything but false.
    public static func locked(onConsole: Bool?, screenIsLocked: Bool?, hasDictionary: Bool) -> Bool {
        guard hasDictionary else { return true }
        guard onConsole == true else { return true }
        if let screenIsLocked { return screenIsLocked }
        return false
    }
}

#if os(macOS)
import CoreGraphics
public import Foundation

/// Whether the Mac's screen is locked (or its session off the console), for audio: the Host stops the
/// audio pipeline while locked (`follow(.none, reason: "the screen is locked")`, `AUDIO_STATE` 4 locked)
/// and follows the wanted source again at the unlock.
///
///     let lock = ScreenLockMonitor()
///     lock.onChange = { locked in locked ? pipeline.follow(.none, reason: "the screen is locked", make: make)
///                                         : pipeline.follow(wantedKey(), make: make) }
///     lock.start()
@MainActor
public final class ScreenLockMonitor: NSObject {
    /// Locked as last read. Read from the session dictionary at `start`, then from the notifications.
    public private(set) var isLocked = false
    /// Every change of `isLocked`, on the main actor.
    public var onChange: ((Bool) -> Void)?
    private var started = false

    public override init() {
        super.init()
    }

    deinit {
        DistributedNotificationCenter.default().removeObserver(self)
    }

    /// Reads the current state and starts listening. Idempotent.
    public func start() {
        guard !started else { return }
        started = true
        isLocked = Self.currentlyLocked()
        let center = DistributedNotificationCenter.default()
        for name in ScreenLockReading.notifications.keys {
            center.addObserver(self, selector: #selector(note(_:)), name: Notification.Name(name), object: nil,
                               suspensionBehavior: .deliverImmediately)
        }
    }

    /// Stops listening. Idempotent.
    public func stop() {
        guard started else { return }
        started = false
        DistributedNotificationCenter.default().removeObserver(self)
    }

    @objc private func note(_ notification: Notification) {
        guard let locked = ScreenLockReading.notifications[notification.name.rawValue] else { return }
        // Delivered on the thread that registered: the main thread.
        MainActor.assumeIsolated { set(locked) }
    }

    private func set(_ locked: Bool) {
        guard locked != isLocked else { return }
        isLocked = locked
        onChange?(locked)
    }

    /// The session dictionary's reading now (`ScreenLockReading.locked`).
    public nonisolated static func currentlyLocked() -> Bool {
        guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return ScreenLockReading.locked(onConsole: nil, screenIsLocked: nil, hasDictionary: false)
        }
        let onConsole = (d["kCGSSessionOnConsoleKey"] as? NSNumber)?.boolValue
        let screen: Bool? = d["CGSSessionScreenIsLocked"].map { ($0 as? NSNumber)?.boolValue ?? true }
        return ScreenLockReading.locked(onConsole: onConsole, screenIsLocked: screen, hasDictionary: true)
    }
}
#endif
