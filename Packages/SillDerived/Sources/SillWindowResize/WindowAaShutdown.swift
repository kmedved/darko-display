// Derived from Sill (github.com/Saffsanity/sill) Sources/SillHost/HostShutdown.swift at 16a7d44 (and VirtualStage.swift's EmergencySnapshot and emergencyRestore). Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display: wrapped in #if os(macOS); a main-actor class instead of a package enum, holding the restore closure (WindowAaResizer.restoreAll) where Sill held its StreamCoordinator, with the watchdog's length, the exit and the watchdog's hard exit injectable (tests); the watchdog ends the process with _exit (hardExit), not exit, so no atexit handler (the emergency restore writing into the same wedged app, stdio's locks) can run on its thread and hang it; the quit path's watchdog is cancelled once the restore returns, and its work item is made off the main actor; installKeyRelease and the key-release path are dropped; print is replaced by an injected log; EmergencySnapshot is the public WindowAaEmergency with arm/disarm/restore, its atexit handler installed once (it runs at an orderly exit, never from the watchdog).
// SPDX-License-Identifier: Apache-2.0

#if os(macOS)
public import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

/// Orderly exit for per-window Aa: a Ctrl-C, `kill` or hangup must put every window the Host moved
/// back before the process dies. Without this the window server dumps a staged window somewhere on a
/// real display when the stage vanishes with the process, and a window resized in place keeps the
/// device's size.
///
/// The app's Quit (NSApp.terminate: the menu, logout, "Quit & Reopen"; `willTerminateNotification`)
/// comes through `releaseForQuit` instead, and AppKit does the exit. A crash, SIGKILL or power loss
/// cannot be caught: `WindowLedgerStore.recoverAtLaunch` undoes those at the next launch.
///
/// Threading: the signal sources fire on the main queue, i.e. on the main thread at a point where no
/// main-actor code is mid-statement, so the orchestrator's state is consistent and the restore can run
/// synchronously. A watchdog on a global queue ends the process anyway if an Accessibility call into a
/// wedged app never returns, with `_exit`: `exit` would run the `atexit` handlers on the watchdog's
/// thread, and one stuck there (WindowAaEmergency writing into the same app) would hang the watchdog
/// too. What the restore never reached, WindowLedgerStore puts back at the next launch.
@MainActor
public final class WindowAaShutdown {
    /// How long the restore may take before the process exits anyway.
    public static let defaultWatchdog: Double = 3
    /// The signals an orderly exit is made for.
    public static let signals: [Int32] = [SIGINT, SIGTERM, SIGHUP]

    /// The exit status a signal's default disposition gives (`128 + sig`).
    public nonisolated static func exitCode(for signal: Int32) -> Int32 { 128 + signal }

    public private(set) var began = false
    /// Kept for the life of the process: a released DispatchSourceSignal stops delivering.
    private var sources: [any DispatchSourceSignal] = []
    private let restore: @MainActor () -> Void
    private let exit: @Sendable (Int32) -> Void
    private let hardExit: @Sendable (Int32) -> Void
    private let watchdog: Double
    private let log: @MainActor (String) -> Void

    /// `restore` puts every window back synchronously (`WindowAaResizer.restoreAll`). `exit` ends the
    /// process after a signal's restore (Darwin's `exit`: the `atexit` handlers run; never returns
    /// there). `hardExit` is the watchdog's, from a global queue while the main thread is stuck
    /// (Darwin's `_exit`: no `atexit` handlers, no stdio flush; never returns there).
    public init(watchdog: Double = WindowAaShutdown.defaultWatchdog,
                log: @escaping @MainActor (String) -> Void = { _ in },
                exit: @escaping @Sendable (Int32) -> Void = { Darwin.exit($0) },
                hardExit: @escaping @Sendable (Int32) -> Void = { Darwin._exit($0) },
                restore: @escaping @MainActor () -> Void) {
        self.watchdog = watchdog
        self.log = log
        self.exit = exit
        self.hardExit = hardExit
        self.restore = restore
    }

    /// Installs the SIGINT, SIGTERM and SIGHUP sources (and, once per process, the `atexit` emergency
    /// restore of a staged window).
    public func install(signals: [Int32] = WindowAaShutdown.signals) {
        for sig in signals {
            // The default disposition would kill the process before the source fires.
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.handleSignal(sig) }
            }
            source.resume()
            sources.append(source)
        }
        WindowAaEmergency.installAtExit()
    }

    /// The app's Quit: every window home, once, with the same watchdog (exit status 0 if it fires),
    /// but no exit: the caller returns to AppKit, which ends the process.
    public func releaseForQuit() {
        guard !began else { return }
        began = true
        log("Shutting down: putting every window per-window Aa moved back.")
        let dog = arm(code: 0)
        restore()
        dog.cancel()
    }

    /// A signal: every window home, then the exit a signal's default disposition gives. A second signal
    /// leaves at once; the watchdog leaves if the restore hangs.
    public func handleSignal(_ sig: Int32) {
        let code = Self.exitCode(for: sig)
        if began { exit(code); return }   // a second Ctrl-C leaves at once
        began = true
        log("Shutting down on signal \(sig): putting every window per-window Aa moved back.")
        // Off the main queue, so a stuck AX call cannot hold the exit hostage. It `_exit`s: no atexit
        // restore into the app that is already stuck; the ledger has the window for the next launch.
        let dog = arm(code: code)
        restore()
        dog.cancel()
        exit(code)
    }

    private func arm(code: Int32) -> DispatchWorkItem { Self.arm(after: watchdog, code: code, exit: hardExit) }

    /// Nonisolated on purpose: a work item made in a main-actor method would inherit the main actor,
    /// and Swift 6's executor check would trap when it fires on the global queue (no exit, no atexit).
    private nonisolated static func arm(after seconds: Double, code: Int32, exit: @escaping @Sendable (Int32) -> Void) -> DispatchWorkItem {
        let item = DispatchWorkItem { exit(code) }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: item)
        return item
    }
}

/// The staged window's way home, readable from any thread at exit. Not on the main actor on purpose:
/// `atexit` handlers run wherever `exit` was called. Last resort only: the element and frame were
/// snapshotted when the window was staged, and the stage display dies with the process. WindowStage
/// disarms it before its own put, and the shutdown watchdog `_exit`s past it, so it never writes into
/// an app a restore is already stuck in.
public enum WindowAaEmergency {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var value: (element: AXUIElement, frame: CGRect)?
    nonisolated(unsafe) private static var installed = false

    public static func arm(_ element: AXUIElement, frame: CGRect) { lock.lock(); value = (element, frame); lock.unlock() }
    public static func disarm() { lock.lock(); value = nil; lock.unlock() }
    public static var isArmed: Bool { lock.lock(); defer { lock.unlock() }; return value != nil }

    static func take() -> (element: AXUIElement, frame: CGRect)? {
        lock.lock()
        defer { value = nil; lock.unlock() }
        return value
    }

    /// Position, size, position from the snapshot, once; nothing when nothing is staged.
    public static func restore() {
        guard let snapshot = take() else { return }
        var origin = snapshot.frame.origin, size = snapshot.frame.size
        guard let pos = AXValueCreate(.cgPoint, &origin), let sz = AXValueCreate(.cgSize, &size) else { return }
        AXUIElementSetAttributeValue(snapshot.element, kAXPositionAttribute as CFString, pos)
        AXUIElementSetAttributeValue(snapshot.element, kAXSizeAttribute as CFString, sz)
        AXUIElementSetAttributeValue(snapshot.element, kAXPositionAttribute as CFString, pos)
    }

    /// `restore` at `exit()` (a failed start, an exit with a window still staged): once per process.
    /// Not at the watchdog's `_exit`.
    public static func installAtExit() {
        lock.lock()
        let first = !installed
        installed = true
        lock.unlock()
        guard first else { return }
        atexit { WindowAaEmergency.restore() }
    }
}
#endif
