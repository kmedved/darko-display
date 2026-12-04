// Copyright 2026 darko-display contributors. Licensed under the Apache License 2.0.
// SPDX-License-Identifier: Apache-2.0
//
// Everything per-window Aa asks of the Mac, behind one protocol so WindowAaResizer, WindowStage and
// WindowLedgerStore run unchanged over a stand-in Mac in the tests. AXWindowAaSystem is the real one:
// Accessibility through WindowSizer (Sill-derived), the window server, the process table, the boot
// session and the displays. System frameworks only.

#if os(macOS)
public import AppKit
import ApplicationServices
public import CoreGraphics
import Darwin
import Foundation

/// Who a window belongs to, as the ledger keeps it: enough to tell at the next launch whether the
/// process that owns the window ID is still the one that did. Never the title itself.
public struct WindowIdentity: Equatable, Codable, Sendable {
    public var pid: Int32
    /// The process's start time in microseconds since 1970 (`proc_pidinfo(PROC_PIDTBSDINFO)`); 0 unknown.
    public var pidStartTime: UInt64
    public var appName: String
    /// `WindowTitleHash.hash` of the window's title.
    public var titleHash: String

    public init(pid: Int32, pidStartTime: UInt64, appName: String, titleHash: String) {
        self.pid = pid
        self.pidStartTime = pidStartTime
        self.appName = appName
        self.titleHash = titleHash
    }
}

/// The Mac as per-window Aa sees it: WindowRestore's reads and writes (`Access`, `W` one window's
/// handle) plus the permissions, the window server, the processes, the displays, the cursor and the
/// clock. A reference type, so the orchestrator, its stage and the ledger share one.
public protocol WindowAaSystem: AnyObject, WindowRestore.Access {
    // MARK: Permissions and the session
    /// Accessibility is granted (`AXIsProcessTrusted`).
    func isTrusted() -> Bool
    /// The console session reads locked (`CGSSessionScreenIsLocked`).
    func isScreenLocked() -> Bool

    // MARK: Windows
    /// The handle for a window the window server lists (its Accessibility element, matched once; see
    /// `AXWindowMatch`); nil when it cannot be matched to exactly one.
    func handle(for windowID: CGWindowID) -> W?
    /// The window server's listing of one window; nil once it is closed.
    func listedWindow(_ id: CGWindowID) -> ListedWindow?
    /// Every on-screen window, front to back (the stage's eviction scan).
    func onScreenWindows() -> [ListedWindow]
    /// Whether the window's size may be written at all (`AXUIElementIsAttributeSettable`).
    func isSizeSettable(_ w: W) -> Bool
    func identity(of w: W) -> WindowIdentity
    /// The one window of `pid` at `frame`, a tie broken by `titleHash`; nil when none or ambiguous.
    func matchWindow(windowID: CGWindowID, pid: pid_t, frame: CGRect, titleHash: String?) -> W?
    /// Position, size, position, wherever `frame` is (the stage's placement: no clamping).
    func move(_ w: W, to frame: CGRect) -> WindowRestore.Write
    /// This process (its windows are never evicted from the stage).
    func ownProcessID() -> pid_t

    // MARK: Processes and the boot
    /// A live process's start time in microseconds since 1970; nil when no such process.
    func processStartTime(pid: pid_t) -> UInt64?
    /// `kern.bootsessionuuid`: changes at every boot.
    func bootSessionUUID() -> String?

    // MARK: Displays
    /// The UUID (`CGDisplayCreateUUIDFromDisplayID`) of the display holding most of `frame`: display
    /// IDs are not stable across replugs and reboots, UUIDs are.
    func displayUUID(around frame: CGRect) -> String?
    func displayExists(uuid: String) -> Bool
    func mainDisplayBounds() -> CGRect
    /// The main display's visible frame (menu bar and Dock excluded), CG global points.
    func mainVisibleArea() -> CGRect?
    func displayBounds(_ id: CGDirectDisplayID) -> CGRect
    /// A display's area below its menu bar (CG global); nil until AppKit knows the screen.
    func usableArea(ofDisplay id: CGDirectDisplayID) -> CGRect?
    /// Points to pixels of the display holding most of `frame` (the stage is made at its home's).
    func backingScale(around frame: CGRect) -> CGFloat

    // MARK: The cursor
    func cursorLocation() -> CGPoint?
    func warpCursor(to point: CGPoint)

    // MARK: Last resort at exit
    /// The staged window's way home, for `atexit` (WindowAaEmergency) on any thread.
    func armEmergencyRestore(_ w: W, to frame: CGRect)
    /// Forgets that way home. WindowStage calls it *before* its own restore write, so a write that
    /// hangs in a wedged app never meets a second round of writes into the same app at `exit`
    /// (WindowLedgerStore puts the window back at the next launch instead).
    func disarmEmergencyRestore()

    // MARK: Time
    /// Monotonic seconds.
    func now() -> Double
    @MainActor func sleep(seconds: Double) async
}

/// The process table, the boot session, the console lock and the displays' identities. Pure reads of
/// Darwin and CoreGraphics; any thread.
public enum MacSystemProbe {
    /// `sysctl kern.bootsessionuuid`: a UUID the kernel makes at each boot.
    public static func bootSessionUUID() -> String? {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let uuid = String(decoding: bytes, as: UTF8.self)
        return uuid.isEmpty ? nil : uuid
    }

    /// A live process's start time (`proc_pidinfo(PROC_PIDTBSDINFO)`), microseconds since 1970; nil
    /// when there is no such process (or it is not ours to read).
    public static func processStartTime(pid: pid_t) -> UInt64? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_start_tvsec &* 1_000_000 &+ info.pbi_start_tvusec
    }

    /// The console session reads locked.
    public static func isScreenLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (session["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    /// A display's UUID string; nil for an ID with none.
    public static func displayUUID(_ id: CGDirectDisplayID) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String?
    }

    /// The online displays (asleep and mirrored ones included).
    public static func onlineDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    /// The active display holding most of `frame`; nil when it touches none.
    public static func display(around frame: CGRect) -> CGDirectDisplayID? {
        var best: (id: CGDirectDisplayID, area: CGFloat)?
        for id in WindowSizer.activeDisplays() {
            let i = CGDisplayBounds(id).intersection(frame)
            guard !i.isNull, i.width > 0, i.height > 0 else { continue }
            let area = i.width * i.height
            if best.map({ area > $0.area }) ?? true { best = (id, area) }
        }
        return best?.id
    }
}

/// The real Mac: Accessibility through `WindowSizer` (its `Placement` is the handle), the window
/// server, the process table and the displays. Main actor (NSScreen); `@MainActor`-isolated
/// conformance, so it is used from the main actor only, as `WindowAaResizer` is.
@MainActor
public final class AXWindowAaSystem: @MainActor WindowAaSystem {
    public typealias W = WindowSizer.Placement

    public let sizer: WindowSizer
    private var windows: WindowSizer.AXWindows { WindowSizer.AXWindows(sizer: sizer) }

    public init(sizer: WindowSizer = WindowSizer()) {
        self.sizer = sizer
    }

    // MARK: WindowRestore.Access

    public func frame(_ w: W) -> CGRect? { windows.frame(w) }
    public func isFullScreen(_ w: W) -> Bool { windows.isFullScreen(w) }
    public func isListed(_ w: W) -> Bool { windows.isListed(w) }
    public func visibleArea(around r: CGRect) -> CGRect? { windows.visibleArea(around: r) }
    public func setPosition(_ w: W, _ p: CGPoint) -> WindowRestore.Write { windows.setPosition(w, p) }
    public func setSize(_ w: W, _ s: CGSize) -> WindowRestore.Write { windows.setSize(w, s) }
    public func put(_ w: W, at frame: CGRect) -> Bool { windows.put(w, at: frame) }
    public func name(_ w: W) -> String { windows.name(w) }

    // MARK: WindowAaSystem

    public func isTrusted() -> Bool { AXIsProcessTrusted() }
    public func isScreenLocked() -> Bool { MacSystemProbe.isScreenLocked() }

    public func handle(for windowID: CGWindowID) -> W? {
        guard let listed = WindowSizer.listedWindow(windowID) else { return nil }
        return sizer.placement(for: listed)
    }

    public func listedWindow(_ id: CGWindowID) -> ListedWindow? { WindowSizer.listedWindow(id) }
    public func onScreenWindows() -> [ListedWindow] { WindowSizer.onScreenWindows() }
    public func isSizeSettable(_ w: W) -> Bool { WindowSizer.isSizeSettable(w.element) }

    public func identity(of w: W) -> WindowIdentity {
        WindowIdentity(pid: w.pid, pidStartTime: MacSystemProbe.processStartTime(pid: w.pid) ?? 0,
                       appName: w.appName, titleHash: WindowTitleHash.hash(w.title))
    }

    public func matchWindow(windowID: CGWindowID, pid: pid_t, frame: CGRect, titleHash: String?) -> W? {
        guard let element = WindowSizer.axWindow(pid: pid, frame: frame, titleHash: titleHash) else { return nil }
        // As `WindowSizer.placement(for:)`: every later read and write through this handle is bounded.
        AXUIElementSetMessagingTimeout(element, WindowSizer.windowMessagingTimeout)
        let listed = WindowSizer.listedWindow(windowID)
        let title = WindowSizer.string(of: element, kAXTitleAttribute) ?? listed?.title ?? ""
        return WindowSizer.Placement(windowID: windowID, pid: pid, element: element,
                                     originalFrame: WindowSizer.frame(of: element) ?? frame,
                                     appName: listed?.ownerName ?? NSRunningApplication(processIdentifier: pid)?.localizedName ?? "?",
                                     title: title)
    }

    public func move(_ w: W, to frame: CGRect) -> WindowRestore.Write { WindowSizer.write(WindowSizer.move(w.element, to: frame)) }
    public func ownProcessID() -> pid_t { getpid() }

    public func processStartTime(pid: pid_t) -> UInt64? { MacSystemProbe.processStartTime(pid: pid) }
    public func bootSessionUUID() -> String? { MacSystemProbe.bootSessionUUID() }

    public func displayUUID(around frame: CGRect) -> String? {
        MacSystemProbe.display(around: frame).flatMap(MacSystemProbe.displayUUID)
    }

    public func displayExists(uuid: String) -> Bool {
        MacSystemProbe.onlineDisplays().contains { MacSystemProbe.displayUUID($0) == uuid }
    }

    public func mainDisplayBounds() -> CGRect { CGDisplayBounds(CGMainDisplayID()) }
    public func mainVisibleArea() -> CGRect? { WindowSizer.visibleArea(around: mainDisplayBounds()) }
    public func displayBounds(_ id: CGDirectDisplayID) -> CGRect { CGDisplayBounds(id) }
    public func usableArea(ofDisplay id: CGDirectDisplayID) -> CGRect? { WindowSizer.usableArea(of: id) }

    public func backingScale(around frame: CGRect) -> CGFloat {
        guard let id = MacSystemProbe.display(around: frame), let screen = WindowSizer.screen(for: id) else { return 2 }
        return screen.backingScaleFactor
    }

    public func cursorLocation() -> CGPoint? { CGEvent(source: nil)?.location }
    public func warpCursor(to point: CGPoint) { CGWarpMouseCursorPosition(point) }

    public func armEmergencyRestore(_ w: W, to frame: CGRect) { WindowAaEmergency.arm(w.element, frame: frame) }
    public func disarmEmergencyRestore() { WindowAaEmergency.disarm() }

    public func now() -> Double { ProcessInfo.processInfo.systemUptime }
    public func sleep(seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }
}
#endif
