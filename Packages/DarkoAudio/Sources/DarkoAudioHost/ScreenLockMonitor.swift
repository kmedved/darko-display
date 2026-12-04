// DarkoAudio — the Mac's screen lock, from the session dictionary, re-read at loginwindow's distributed notifications.
//
// Derived in part from Sill (https://github.com/Saffsanity/sill @16a7d44): Sources/SillHost/LockPolicy.swift
// (the notification names and the reading of CGSessionCopyCurrentDictionary). Copyright 2026 Noah Saffer.
// Licensed under the Apache License, Version 2.0 (see LICENSE and NOTICE). Modifications Copyright 2026
// darko-display contributors, under the same license.
//
// Changes from Sill (Apache-2.0 §4(b)):
// - A small main-actor monitor (Sill's LockPolicy is a full multi-witness gate for every stream): locked while
//   the screen is locked or the session is off the console, unlocked otherwise, with the three states told
//   apart (`ScreenLockState`: unlocked, locked, off console).
// - No notification is believed for what it says: any local process may post loginwindow's names, and
//   `sessionDidMoveOnConsole` (Fast User Switching back) can land on a login window still locked. Each only
//   makes the monitor read CGSessionCopyCurrentDictionary again, at once and every 100 ms for up to 2 s while
//   the dictionary has yet to show what the notification claims (it can lag the notification by tens of
//   milliseconds); only a change of that reading is reported.
// - The pure reading (`ScreenLockReading`, `ScreenLockState`) builds for every platform; the monitor is macOS
//   only. Its session dictionary and its clock can be injected (tests).

#if os(macOS)
public import Foundation
#else
import Foundation
#endif

/// The Mac's console as the session dictionary has it.
public enum ScreenLockState: Equatable, Hashable, Sendable {
    /// On the console, the screen unlocked: someone can use this Mac.
    case unlocked
    /// On the console, the lock screen up (or no session dictionary for this process: fail-closed).
    case locked
    /// The session is off the console (Fast User Switching: another user's, or the login window's).
    case offConsole

    /// Locked or off the console: nobody of this session can use the Mac's screen.
    public var isLocked: Bool { self != .unlocked }
    /// This session owns the console (locked or not).
    public var isOnConsole: Bool { self != .offConsole }
}

/// The pure part: what the session dictionary says, and what each notification claims. Builds everywhere.
public enum ScreenLockReading {
    /// What one of loginwindow's notifications claims. Never taken as the state: it only says what the
    /// session dictionary is expected to show soon, so the monitor knows when to stop re-reading it.
    public enum Claim: Equatable, Hashable, Sendable {
        /// `com.apple.screenIsLocked`: the lock screen is up (off the console counts too).
        case locked
        /// `com.apple.screenIsUnlocked`: on the console and unlocked.
        case unlocked
        /// `com.apple.sessionDidMoveOffConsole`: the session left the console.
        case offConsole
        /// `com.apple.sessionDidMoveOnConsole`: the session is back on the console, locked or not. Fast User
        /// Switching back lands on the login window, the screen still locked: this is never an unlock.
        case onConsole

        /// Whether `state` shows what this claims.
        public func isMet(by state: ScreenLockState) -> Bool {
            switch self {
            case .locked: state.isLocked
            case .unlocked: state == .unlocked
            case .offConsole: state == .offConsole
            case .onConsole: state.isOnConsole
            }
        }
    }

    /// loginwindow's distributed notifications (registered with `.deliverImmediately`, so none waits while
    /// the Host is not the active app), and what each claims. Each only makes the monitor read the session
    /// dictionary again.
    public static let claims: [String: Claim] = [
        "com.apple.screenIsLocked": .locked,
        "com.apple.screenIsUnlocked": .unlocked,
        "com.apple.sessionDidMoveOffConsole": .offConsole,
        "com.apple.sessionDidMoveOnConsole": .onConsole,
    ]

    /// The session dictionary's keys: `kCGSessionOnConsoleKey`, and the screen lock's (not in the SDK).
    public static let onConsoleKey = "kCGSSessionOnConsoleKey"
    public static let screenIsLockedKey = "CGSSessionScreenIsLocked"

    /// CGSessionCopyCurrentDictionary's reading: none (no GUI session for this process) counts as locked;
    /// off the console unless `kCGSSessionOnConsoleKey` is true; locked with `CGSSessionScreenIsLocked`
    /// anything but false. Off the console wins over locked.
    public static func state(onConsole: Bool?, screenIsLocked: Bool?, hasDictionary: Bool) -> ScreenLockState {
        guard hasDictionary else { return .locked }
        guard onConsole == true else { return .offConsole }
        if let screenIsLocked { return screenIsLocked ? .locked : .unlocked }
        return .unlocked
    }

    /// `state(onConsole:screenIsLocked:hasDictionary:)` of a session dictionary as CGSessionCopyCurrentDictionary
    /// gives it (nil: none). A console key that is no Bool is off the console; a lock key that is no Bool is
    /// locked.
    public static func state(sessionDictionary d: [String: Any]?) -> ScreenLockState {
        guard let d else { return state(onConsole: nil, screenIsLocked: nil, hasDictionary: false) }
        let onConsole = bool(d[onConsoleKey])
        let screen: Bool? = d[screenIsLockedKey].map { bool($0) ?? true }
        return state(onConsole: onConsole, screenIsLocked: screen, hasDictionary: true)
    }

    /// `state(…).isLocked`: locked or off the console.
    public static func locked(onConsole: Bool?, screenIsLocked: Bool?, hasDictionary: Bool) -> Bool {
        state(onConsole: onConsole, screenIsLocked: screenIsLocked, hasDictionary: hasDictionary).isLocked
    }

    /// A CFBoolean / NSNumber (the dictionary's) or a Swift Bool (a test's).
    private static func bool(_ value: Any?) -> Bool? {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.boolValue }
        return nil
    }
}

#if os(macOS)
import CoreGraphics

/// Whether the Mac's screen is locked (or its session off the console). The Host stops the audio pipeline
/// while locked (`follow(.none, reason: "the screen is locked")`, `AUDIO_STATE` 4 locked) and follows the
/// wanted source again at the unlock; the Privacy Curtain reads `state` (locked and off console told apart).
///
/// The session dictionary (CGSessionCopyCurrentDictionary) is the only authority. loginwindow's
/// notifications are a prompt to read it again, never a reading: any local process can post them, and Fast
/// User Switching back (`sessionDidMoveOnConsole`) lands on a login window still locked. The dictionary can
/// lag a real notification by tens of milliseconds, so a notification whose claim the dictionary does not
/// show yet starts a bounded recheck (`recheckInterval` × `recheckLimit`: every 100 ms for up to 2 s), over
/// as soon as it does, at the next notification, or at `stop`. Only a change of the dictionary's reading is
/// reported.
///
///     let lock = ScreenLockMonitor()
///     lock.onChange = { locked in locked ? pipeline.follow(.none, reason: "the screen is locked", make: make)
///                                         : pipeline.follow(wantedKey(), make: make) }
///     lock.onStateChange = { state in curtain.screenLock(state) }
///     lock.start()
@MainActor
public final class ScreenLockMonitor: NSObject {
    /// Reads the session dictionary (CGSessionCopyCurrentDictionary; nil: none for this process).
    public typealias SessionDictionaryReader = @MainActor () -> [String: Any]?
    /// Runs `body` once on the main actor after `seconds`; the closure it returns cancels it (nothing once
    /// it has run).
    public typealias Schedule = @MainActor (_ seconds: Double, _ body: @escaping @MainActor @Sendable () -> Void)
        -> @MainActor () -> Void

    /// The recheck's spacing and its most reads: 100 ms × 20, 2 s at most after a notification.
    public static let recheckInterval: Double = 0.1
    public static let recheckLimit = 20

    /// The console as last read: from the session dictionary at `start`, then at every notification and
    /// recheck.
    public private(set) var state: ScreenLockState = .unlocked
    /// Locked or off the console, as last read (`state.isLocked`).
    public var isLocked: Bool { state.isLocked }
    /// The session owns the console, as last read (`state.isOnConsole`).
    public var isOnConsole: Bool { state.isOnConsole }
    /// Every change of `isLocked`, on the main actor (`state` already reads the new value).
    public var onChange: ((Bool) -> Void)?
    /// Every change of `state` (locked and off console told apart), on the main actor, after `onChange`.
    public var onStateChange: ((ScreenLockState) -> Void)?

    /// The claim of the notification a recheck is under way for (nil: none), the reads it has left, and
    /// its generation (a cancelled read that runs all the same is ignored).
    public private(set) var recheckClaim: ScreenLockReading.Claim?
    private var recheckLeft = 0
    private var recheckGeneration = 0
    private var cancelRecheck: (@MainActor () -> Void)?

    private let readDictionary: SessionDictionaryReader
    private let schedule: Schedule
    private let listens: Bool
    private var started = false

    /// The live monitor: CGSessionCopyCurrentDictionary, a main-actor timer, loginwindow's notifications.
    public override convenience init() {
        self.init(sessionDictionary: ScreenLockMonitor.liveSessionDictionary, schedule: ScreenLockMonitor.liveSchedule)
    }

    /// `sessionDictionary` reads the session dictionary; `schedule` runs the recheck's reads; `listens`
    /// registers for loginwindow's notifications at `start` (tests pass false and call `notificationReceived`).
    public init(sessionDictionary: @escaping SessionDictionaryReader, schedule: @escaping Schedule,
                listens: Bool = true) {
        readDictionary = sessionDictionary
        self.schedule = schedule
        self.listens = listens
        super.init()
    }

    deinit {
        DistributedNotificationCenter.default().removeObserver(self)
    }

    /// Reads the current state (no callback) and starts listening. Idempotent.
    public func start() {
        guard !started else { return }
        started = true
        state = read()
        guard listens else { return }
        let center = DistributedNotificationCenter.default()
        for name in ScreenLockReading.claims.keys {
            center.addObserver(self, selector: #selector(note(_:)), name: Notification.Name(name), object: nil,
                               suspensionBehavior: .deliverImmediately)
        }
    }

    /// Stops listening, and any recheck. Idempotent.
    public func stop() {
        guard started else { return }
        started = false
        endRecheck()
        if listens { DistributedNotificationCenter.default().removeObserver(self) }
    }

    /// One of loginwindow's notifications, by name (the observer's, and tests'): the session dictionary is
    /// read now, and again every `recheckInterval` until it shows the notification's claim, `recheckLimit`
    /// reads at most. A name that is not loginwindow's, or a monitor not started, does nothing.
    public func notificationReceived(_ name: String) {
        guard started, let claim = ScreenLockReading.claims[name] else { return }
        endRecheck()
        let now = read()
        apply(now)
        guard !claim.isMet(by: now) else { return }
        recheckClaim = claim
        recheckLeft = Self.recheckLimit
        scheduleRecheck()
    }

    @objc private func note(_ notification: Notification) {
        let name = notification.name.rawValue
        // Delivered on the thread that registered: the main thread.
        MainActor.assumeIsolated { notificationReceived(name) }
    }

    private func scheduleRecheck() {
        recheckGeneration &+= 1
        let generation = recheckGeneration
        cancelRecheck = schedule(Self.recheckInterval) { [weak self] in self?.recheck(generation) }
    }

    /// One of the recheck's reads: reported if it changed; over once it shows the claim or its reads run out.
    private func recheck(_ generation: Int) {
        guard started, generation == recheckGeneration, let claim = recheckClaim else { return }
        cancelRecheck = nil
        recheckLeft -= 1
        let now = read()
        apply(now)
        if claim.isMet(by: now) || recheckLeft <= 0 {
            endRecheck()
        } else {
            scheduleRecheck()
        }
    }

    private func endRecheck() {
        recheckGeneration &+= 1
        cancelRecheck?()
        cancelRecheck = nil
        recheckClaim = nil
        recheckLeft = 0
    }

    private func read() -> ScreenLockState { ScreenLockReading.state(sessionDictionary: readDictionary()) }

    private func apply(_ new: ScreenLockState) {
        guard new != state else { return }
        let wasLocked = state.isLocked
        state = new
        if new.isLocked != wasLocked { onChange?(new.isLocked) }
        onStateChange?(new)
    }

    // MARK: The live Mac

    /// CGSessionCopyCurrentDictionary.
    public nonisolated static func liveSessionDictionary() -> [String: Any]? {
        CGSessionCopyCurrentDictionary() as? [String: Any]
    }

    /// A main-actor task that sleeps, then runs the body unless cancelled.
    public static let liveSchedule: Schedule = { seconds, body in
        let task = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            body()
        }
        return { task.cancel() }
    }

    /// The session dictionary's reading now (`ScreenLockReading.state(sessionDictionary:)`).
    public nonisolated static func currentState() -> ScreenLockState {
        ScreenLockReading.state(sessionDictionary: liveSessionDictionary())
    }

    /// Locked or off the console now (`currentState().isLocked`).
    public nonisolated static func currentlyLocked() -> Bool { currentState().isLocked }
}
#endif
