// Derived from Sill (github.com/Saffsanity/sill) Sources/SillHost/PrivacyWatchdog.swift at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display: wrapped in #if os(macOS); public; the clock, the wall clock, the hard exit, the relaunch, the record's place, the backup exit's delay, the log and its flush are injectable (Hooks), so tests run the watchdog's look (`check`) with a stand-in for `_exit` and `open`; the record is ~/Library/Application Support/Darko Host/curtain-watchdog; the decisions are CurtainPolicy's (watchdogFires, reopens, reopenCommand); Stats and HostLog are replaced by the injected log and flush; with "Lock This Mac When the Curtain Lifts" (`locksOnEnd`) the end locks this Mac first (the injected `lock`, bounded by `lockWait` and the backup exit), and CurtainScreenLock is that lock (login.framework's SACLockScreenImmediate, ⌃⌘Q as the fallback, the session's own reading awaited), which the glue's Quit uses too.
// SPDX-License-Identifier: Apache-2.0

#if os(macOS)
public import Foundation
import CoreGraphics
import Darwin
import os

/// A hung Host must not leave this Mac's screens black. Sill's probe G0 saw a stopped process keep its
/// black window for as long as it was stopped, and a killed one's go within 16 ms: only the end of the
/// process lifts a hung Host's black. So while the curtain is up (`arm` … `disarm`) the main actor beats
/// once a second (`beat`, every `CurtainPolicy.beat`), and a timer on this watchdog's own queue looks once
/// a second (`check`). Beats stopped for `CurtainPolicy.hangLimit` (10 s, on CLOCK_UPTIME_RAW, which stops
/// while the Mac sleeps, so a sleep is no hang) end the Host at once: its line, the log flushed, the Host
/// opened again (`open -n -g` on its bundle, at most once in `CurtainPolicy.relaunchSpacing`, remembered
/// in a file written before the end, which the next launch reads for flags.recoveredByWatchdog), then
/// `_exit(70)`, with no atexit handler that could wait on the stuck thread, and a second `_exit` 2 s later
/// in case the line or the log are what is stuck. The black windows go with the process; with "Lock This
/// Mac When the Curtain Lifts" (`locksOnEnd`) this Mac is locked first (`Hooks.lock`, at most `lockWait`),
/// so the end never bares an unlocked Mac. A dry run (the CLI, a test host) only says so, nothing quits,
/// nothing locks, and the count starts again.
///
/// A SIGSTOP or a debugger's breakpoint stops this watchdog too: not recoverable, which is why a DEBUG
/// build being traced never curtains (CurtainDebug).
public final class CurtainWatchdog: @unchecked Sendable {
    public enum Mode: Equatable, Sendable {
        /// The Host's own `.app`, and where its bundle is.
        case real(bundlePath: String)
        case dry
    }

    /// What the watchdog calls out to, injectable for tests.
    public struct Hooks: Sendable {
        /// Seconds on a clock that stops while the Mac sleeps.
        public var now: @Sendable () -> Double
        /// Seconds since 1970, for the record.
        public var wallClock: @Sendable () -> Double
        /// Ends the process now (`_exit`).
        public var hardExit: @Sendable (Int32) -> Void
        /// Runs a command (`open -n -g …`) without waiting for it.
        public var launch: @Sendable ([String]) -> Void
        /// Where the last reopening is remembered.
        public var recordURL: URL?
        /// The second `_exit`'s delay.
        public var backupExitDelay: Double
        /// One log line, and the log flushed before the end.
        public var log: @Sendable (String) -> Void
        public var flush: @Sendable () -> Void
        /// Locks this Mac now, waiting at most the seconds given for the lock to show; whether it showed. Called
        /// off the main thread, before the end, only while `locksOnEnd`. No lock by default: the glue passes
        /// `CurtainScreenLock.lockNow` (so a test never locks the Mac it runs on).
        public var lock: @Sendable (Double) -> Bool
        /// The longest the end waits for the lock to show (held under half the backup exit's delay).
        public var lockWait: Double

        public init(now: @escaping @Sendable () -> Double = CurtainWatchdog.uptime,
                    wallClock: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 },
                    hardExit: @escaping @Sendable (Int32) -> Void = { _exit($0) },
                    launch: @escaping @Sendable ([String]) -> Void = CurtainWatchdog.run,
                    recordURL: URL? = CurtainWatchdog.defaultRecordURL,
                    backupExitDelay: Double = 2,
                    log: @escaping @Sendable (String) -> Void = { _ in },
                    flush: @escaping @Sendable () -> Void = {},
                    lock: @escaping @Sendable (Double) -> Bool = { _ in false },
                    lockWait: Double = 0.9) {
            self.now = now; self.wallClock = wallClock; self.hardExit = hardExit; self.launch = launch
            self.recordURL = recordURL; self.backupExitDelay = backupExitDelay; self.log = log; self.flush = flush
            self.lock = lock; self.lockWait = lockWait
        }
    }

    private struct Beats: Sendable {
        var armed = false
        var last: Double = 0
        /// "Lock This Mac When the Curtain Lifts": the end locks first.
        var locksOnEnd = false
    }

    public let mode: Mode
    private let hooks: Hooks
    private let queue = DispatchQueue(label: "darko.curtain.watchdog", qos: .userInteractive)
    private let beats = OSAllocatedUnfairLock(initialState: Beats())
    /// Touched on `queue` only.
    private var timer: (any DispatchSourceTimer)?

    public init(mode: Mode, hooks: Hooks = Hooks()) {
        self.mode = mode
        self.hooks = hooks
    }

    /// The curtain is up: the beats count from now, and the timer looks once a second. `locksOnEnd`: "Lock
    /// This Mac When the Curtain Lifts" (kept current with `setLocksOnEnd`).
    public func arm(timer runsTimer: Bool = true, locksOnEnd: Bool = false) {
        let now = hooks.now()
        beats.withLock { $0 = Beats(armed: true, last: now, locksOnEnd: locksOnEnd) }
        guard runsTimer else { return }
        queue.async { [self] in
            guard timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + CurtainPolicy.beat, repeating: CurtainPolicy.beat, leeway: .milliseconds(100))
            t.setEventHandler { [weak self] in _ = self?.check() }
            t.resume()
            timer = t
        }
    }

    /// The main actor answered.
    public func beat() {
        let now = hooks.now()
        beats.withLock { if $0.armed { $0.last = now } }
    }

    /// The curtain is down: nothing to watch.
    public func disarm() {
        beats.withLock { $0.armed = false }
        queue.async { [self] in
            timer?.cancel()
            timer = nil
        }
    }

    public var armed: Bool { beats.withLock { $0.armed } }

    /// "Lock This Mac When the Curtain Lifts" changed (or the curtain's reading of it): the end follows it.
    public func setLocksOnEnd(_ locks: Bool) {
        beats.withLock { $0.locksOnEnd = locks }
    }

    public var locksOnEnd: Bool { beats.withLock { $0.locksOnEnd } }

    /// One look (the timer's, once a second): true when the beats stopped for `hangLimit` while armed. A
    /// real watchdog then ends the process (through `hooks.hardExit`); a dry one says so, and the count
    /// starts again.
    @discardableResult
    public func check() -> Bool {
        let now = hooks.now()
        let fires = beats.withLock { (b: inout Beats) -> Bool in
            guard CurtainPolicy.watchdogFires(lastBeat: b.last, now: now, armed: b.armed) else { return false }
            b.last = now        // the dry run's count starts again
            return true
        }
        guard fires else { return false }
        switch mode {
        case .dry:
            hooks.log(CurtainPolicy.Words.dryWatchdog)
        case .real(let bundlePath):
            end(bundlePath: bundlePath)
        }
        return true
    }

    /// The Host only: locks this Mac first (`locksOnEnd`), says why, opens the Host again unless it did within
    /// `relaunchSpacing`, and ends this process now.
    private func end(bundlePath: String) {
        let hardExit = hooks.hardExit
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + hooks.backupExitDelay) { hardExit(70) }
        // Before anything else: the black goes with the process, and an unlocked Mac must not be what's left.
        var lockLine: String?
        if beats.withLock({ $0.locksOnEnd }) {
            let locked = hooks.lock(max(0, min(hooks.lockWait, hooks.backupExitDelay / 2)))
            lockLine = locked ? CurtainPolicy.Words.watchdogLocked : CurtainPolicy.Words.watchdogLockFailed
        }
        let wall = hooks.wallClock()
        let command = CurtainPolicy.reopens(lastReopen: Self.lastReopen(at: hooks.recordURL), now: wall)
            ? CurtainPolicy.reopenCommand(bundlePath: bundlePath) : nil
        hooks.log(command != nil ? CurtainPolicy.Words.watchdog : CurtainPolicy.Words.watchdogNoReopen)
        if let lockLine { hooks.log(lockLine) }
        hooks.flush()
        if let command {
            Self.record(wall, at: hooks.recordURL)
            hooks.launch(command)
        }
        hardExit(70)
    }

    // MARK: The clock, the record, the relaunch

    /// Seconds on CLOCK_UPTIME_RAW: a clock that stops while the Mac sleeps.
    public static func uptime() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }

    /// ~/Library/Application Support/Darko Host/curtain-watchdog.
    public static var defaultRecordURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Darko Host", isDirectory: true).appendingPathComponent("curtain-watchdog")
    }

    /// When the watchdog last opened the Host again (seconds since 1970); nil for never. Read at launch
    /// for flags.recoveredByWatchdog (`CurtainPolicy.followsWatchdog`).
    public static func lastReopen(at url: URL? = defaultRecordURL) -> Double? {
        guard let url, let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Written and synced before the end, so the next launch and the next watchdog read it.
    public static func record(_ wall: Double, at url: URL? = defaultRecordURL) {
        guard let url else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: url.path, contents: Data(String(format: "%.3f\n", wall).utf8)),
              let handle = FileHandle(forWritingAtPath: url.path) else { return }
        try? handle.synchronize()
        try? handle.close()
    }

    /// Runs `command` (its first element the executable) without waiting.
    public static func run(_ command: [String]) {
        guard let first = command.first else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: first)
        p.arguments = Array(command.dropFirst())
        try? p.run()
    }
}

/// This Mac's lock, synchronously, for the ends that cannot wait for an answer on the main actor: Quit and the
/// signals (the glue, on the main thread, before the black lifts) and the watchdog (its own queue, before
/// `_exit`). login.framework's `SACLockScreenImmediate` (what the Apple menu's Lock Screen calls; private, looked
/// up at run time), ⌃⌘Q posted where it is missing or hasn't locked by half the wait; then the session's own
/// reading (`CGSessionCopyCurrentDictionary`'s `CGSSessionScreenIsLocked`) awaited, never a notification.
public enum CurtainScreenLock {
    /// The session's screen is locked now.
    public static func isLocked() -> Bool {
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (info["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    /// Locks this Mac and waits at most `wait` seconds for the lock to show; whether it did. Blocks the
    /// calling thread (polling every 50 ms); returns at once when already locked.
    public static func lockNow(waitingUpTo wait: Double) -> Bool {
        if isLocked() { return true }
        let start = CurtainWatchdog.uptime()
        var shortcutPosted = false
        if let immediate = lockScreenImmediate() {
            _ = immediate()
        } else {
            postShortcut()
            shortcutPosted = true
        }
        while CurtainWatchdog.uptime() - start < wait {
            if isLocked() { return true }
            if !shortcutPosted, CurtainWatchdog.uptime() - start >= wait / 2 {
                postShortcut()
                shortcutPosted = true
            }
            usleep(50_000)
        }
        return isLocked()
    }

    /// login.framework's `SACLockScreenImmediate`; nil if a macOS release drops it.
    private static func lockScreenImmediate() -> (@convention(c) () -> Int32)? {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
              let symbol = dlsym(handle, "SACLockScreenImmediate") else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) () -> Int32).self)
    }

    /// ⌃⌘Q, macOS's own Lock Screen shortcut, posted as keystrokes (Q's key code).
    private static func postShortcut() {
        let q: CGKeyCode = 12
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: q, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: q, keyDown: false) else { return }
        down.flags = [.maskControl, .maskCommand]
        up.flags = [.maskControl, .maskCommand]
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}
#endif
