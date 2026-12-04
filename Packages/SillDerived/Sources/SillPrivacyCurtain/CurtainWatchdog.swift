// Derived from Sill (github.com/Saffsanity/sill) Sources/SillHost/PrivacyWatchdog.swift at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display: wrapped in #if os(macOS); public; the clock, the wall clock, the hard exit, the relaunch, the record's place, the backup exit's delay, the log and its flush are injectable (Hooks), so tests run the watchdog's look (`check`) with a stand-in for `_exit` and `open`; the record is ~/Library/Application Support/Darko Host/curtain-watchdog; the decisions are CurtainPolicy's (watchdogFires, reopens, reopenCommand); Stats and HostLog are replaced by the injected log and flush.
// SPDX-License-Identifier: Apache-2.0

#if os(macOS)
public import Foundation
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
/// in case the line or the log are what is stuck. The black windows go with the process. A dry run (the
/// CLI, a test host) only says so, nothing quits, and the count starts again.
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

        public init(now: @escaping @Sendable () -> Double = CurtainWatchdog.uptime,
                    wallClock: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 },
                    hardExit: @escaping @Sendable (Int32) -> Void = { _exit($0) },
                    launch: @escaping @Sendable ([String]) -> Void = CurtainWatchdog.run,
                    recordURL: URL? = CurtainWatchdog.defaultRecordURL,
                    backupExitDelay: Double = 2,
                    log: @escaping @Sendable (String) -> Void = { _ in },
                    flush: @escaping @Sendable () -> Void = {}) {
            self.now = now; self.wallClock = wallClock; self.hardExit = hardExit; self.launch = launch
            self.recordURL = recordURL; self.backupExitDelay = backupExitDelay; self.log = log; self.flush = flush
        }
    }

    private struct Beats: Sendable {
        var armed = false
        var last: Double = 0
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

    /// The curtain is up: the beats count from now, and the timer looks once a second.
    public func arm(timer runsTimer: Bool = true) {
        let now = hooks.now()
        beats.withLock { $0 = Beats(armed: true, last: now) }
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

    /// The Host only: says why, opens the Host again unless it did within `relaunchSpacing`, and ends this
    /// process now.
    private func end(bundlePath: String) {
        let hardExit = hooks.hardExit
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + hooks.backupExitDelay) { hardExit(70) }
        let wall = hooks.wallClock()
        let command = CurtainPolicy.reopens(lastReopen: Self.lastReopen(at: hooks.recordURL), now: wall)
            ? CurtainPolicy.reopenCommand(bundlePath: bundlePath) : nil
        hooks.log(command != nil ? CurtainPolicy.Words.watchdog : CurtainPolicy.Words.watchdogNoReopen)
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
#endif
