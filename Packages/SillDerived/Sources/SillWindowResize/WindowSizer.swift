// Derived from Sill (github.com/Saffsanity/sill) Sources/SillHost/WindowSizer.swift at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display: wrapped in #if os(macOS) and made public; no ScreenCaptureKit or StreamProtocol (Sill's SCWindow is replaced by ListedWindow, read from the window server's CGWindowList, and WindowCommand's perform/raise/makeKey and the Virtual Desktop's DesktopWindows are dropped); print is replaced by an injected log; the AX-only helpers are nonisolated; axWindow(matching:in:) and axWindow(pid:frame:) return nil when more than one window matches (Sill took the first) and pick through the pure AXWindowMatch; axWindow(pid:frame:titleHash:) breaks a frame tie by title hash; set(_:position:) and set(_:size:) are public; new isSizeSettable (AXUIElementIsAttributeSettable), listedWindow(_:), onScreenWindows(), homeFrame(size:main:) and onAnyScreen(_:screens:); the messaging timeouts are named constants: windowMessagingTimeout, 0.25 s instead of Sill's 1 s, on a matched window's element (every later read and write into a hung app stalls the main actor a quarter second), and lookupMessagingTimeout, 0.5 s, on the app and its candidates during a lookup (placement(for:)'s app element had 1 s).
// SPDX-License-Identifier: Apache-2.0

#if os(macOS)
public import AppKit
public import ApplicationServices
public import CoreGraphics
import Foundation

/// One window as the window server lists it (`CGWindowListCopyWindowInfo`): what Sill read from
/// ScreenCaptureKit's `SCWindow`, without ScreenCaptureKit. `title` is the window server's name, which
/// macOS gives only to a process with Screen Recording (nil otherwise); the Host has it for capture.
public struct ListedWindow: Equatable, Sendable {
    public let windowID: CGWindowID
    public let pid: pid_t
    public let ownerName: String
    public let title: String?
    /// CG global points, top-left origin (the space Accessibility uses).
    public let bounds: CGRect
    public let layer: Int
    public let alpha: Double

    public init(windowID: CGWindowID, pid: pid_t, ownerName: String, title: String?, bounds: CGRect, layer: Int = 0, alpha: Double = 1) {
        self.windowID = windowID
        self.pid = pid
        self.ownerName = ownerName
        self.title = title
        self.bounds = bounds
        self.layer = layer
        self.alpha = alpha
    }

    /// One entry of `CGWindowListCopyWindowInfo`; nil without an ID, an owner or bounds.
    public init?(info: [String: Any]) {
        guard let id = info[kCGWindowNumber as String] as? CGWindowID,
              let pid = info[kCGWindowOwnerPID as String] as? pid_t,
              let b = info[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: b as CFDictionary) else { return nil }
        self.init(windowID: id, pid: pid, ownerName: (info[kCGWindowOwnerName as String] as? String) ?? "?",
                  title: info[kCGWindowName as String] as? String, bounds: rect,
                  layer: (info[kCGWindowLayer as String] as? Int) ?? 0, alpha: (info[kCGWindowAlpha as String] as? Double) ?? 1)
    }
}

/// Which of an app's Accessibility windows is the one the window server lists (Sill's
/// `axWindow(matching:in:)` and `axWindow(pid:frame:)`), over what was read of each candidate. Pure.
///
/// There is no public way to go from a CGWindowID to its AXUIElement (`_AXUIElementGetWindow` is
/// private), so match on what both APIs can see:
///
/// 1. Title. If exactly one of the app's windows has the listed title, that is it: the title is live
///    on both sides, while a listed frame can be stale.
/// 2. Frame. With several windows sharing the title ("Untitled", a browser's two windows on the same
///    page) or none matching (an empty title, or it changed since), the one whose origin and size are
///    within `tolerance` of the window's live bounds, among the title matches if there were any, else
///    among all of the app's windows.
/// 3. Otherwise, or when more than one is that close, nil: resizing the wrong window is worse than not
///    resizing.
public enum AXWindowMatch {
    /// How far apart (in points) the listed frame and an AX window's frame may be and still be the
    /// same window. Covers rounding between the two APIs, not a window that moved.
    public static let tolerance: CGFloat = 4

    public struct Candidate: Equatable, Sendable {
        public var title: String?
        public var frame: CGRect?
        public init(title: String?, frame: CGRect?) {
            self.title = title
            self.frame = frame
        }
    }

    public static func close(_ f: CGRect, _ rect: CGRect) -> Bool {
        abs(f.minX - rect.minX) <= tolerance && abs(f.minY - rect.minY) <= tolerance
            && abs(f.width - rect.width) <= tolerance && abs(f.height - rect.height) <= tolerance
    }

    /// The index of the listed window among `candidates` (title, then frame), or nil.
    public static func pick(_ candidates: [Candidate], title: String?, bounds: CGRect) -> Int? {
        let title = title ?? ""
        let titled = title.isEmpty ? [] : candidates.indices.filter { candidates[$0].title == title }
        if titled.count == 1 { return titled[0] }
        let pool = titled.isEmpty ? Array(candidates.indices) : titled
        let hits = pool.filter { i in candidates[i].frame.map { close($0, bounds) } ?? false }
        return hits.count == 1 ? hits[0] : nil
    }

    /// The index of the one window at `frame` (a stranger on the stage, a window the ledger kept), a
    /// tie broken by `titleHash` (`WindowTitleHash`), or nil.
    public static func pick(_ candidates: [Candidate], frame: CGRect, titleHash: String?) -> Int? {
        let hits = candidates.indices.filter { i in candidates[i].frame.map { close($0, frame) } ?? false }
        if hits.count == 1 { return hits[0] }
        guard hits.count > 1, let titleHash else { return nil }
        let named = hits.filter { candidates[$0].title.map(WindowTitleHash.hash) == titleHash }
        return named.count == 1 ? named[0] : nil
    }
}

/// Per-window Aa's fallback scaling and the stage's moves: resize the real window through
/// Accessibility so it fits the client's panel at the text scale the client asked for, and put it back.
///
/// Main actor, like the orchestrator that calls it (NSScreen is main-actor). The AX calls are
/// synchronous IPC into the target app, so each app element *and* the matched window element get a
/// short messaging timeout (a timeout set on one element covers that element only, per AXUIElement.h):
/// a hung app costs `lookupMessagingTimeout` per call while its window is found and
/// `windowMessagingTimeout` per read or write after, not the Host. A move is three writes and a
/// restore at most two moves and a nudge, so one wedged window holds the main actor under 2 s, inside
/// WindowAaShutdown's 3 s watchdog.
@MainActor
public final class WindowSizer {
    /// The messaging timeout on a matched window's element (seconds): every later read and write
    /// (move, restore, the stage's settle reads, the atexit emergency restore) goes through it, on the
    /// main actor, so a beachballing app stalls the Host this long per call (it returns
    /// kAXErrorCannotComplete, `WindowRestore.Write.timedOut`), not the second Sill gave it.
    public nonisolated static let windowMessagingTimeout: Float = 0.25
    /// The messaging timeout while a window is looked up (seconds): the app element's window list and
    /// each candidate's title and frame. Longer than a window's: an app with many windows answers the
    /// list more slowly, and a lookup happens once per window, not per write.
    public nonisolated static let lookupMessagingTimeout: Float = 0.5

    /// AX refuses everything while the Host is untrusted; say so once, not on every request.
    private var warnedUntrusted = false
    private let log: @MainActor (String) -> Void

    public init(log: @escaping @MainActor (String) -> Void = { _ in }) {
        self.log = log
    }

    /// What `resize` did, for the window's way back (WindowRestore): the window's element, matched
    /// once, with the frame it had before this resize (`placement.originalFrame`), and the frame the
    /// app took (Accessibility's, read back: an app enforces a minimum, snaps to a grid).
    public struct Fit {
        public let placement: Placement
        public let after: CGRect
        public var before: CGRect { placement.originalFrame }
    }

    /// Resizes `window` to `size` in Mac points (top-left anchored), nudging it back onto its display
    /// if the new size would hang off the edge (WindowRestore.fit, the sequence). Nil if Accessibility
    /// is off, the window cannot be matched, it is in full screen, or the app refused the size; a nudge
    /// made for a refused or unanswered size is put back at once.
    public func resize(window: ListedWindow, to size: CGSize) -> Fit? {
        guard let p = placement(for: window) else { return nil }
        var windows = AXWindows(sizer: self)
        switch WindowRestore.fit(p, to: size, fallback: Self.liveBounds(of: window.windowID) ?? window.bounds, on: &windows) {
        case .fullScreen:
            log("Window sizing: \(windows.name(p)) is full screen; not resizing.")
            return nil
        case .refused(let code):
            log("Window sizing: AX refused the size (error \(code)).")
            return nil
        case .fitted(let before, let after, let timedOut):
            if timedOut { log("Window sizing: \(windows.name(p)) did not answer the size in time; if it takes it later, it still goes back.") }
            return Fit(placement: p.homed(at: before), after: after)
        }
    }

    /// WindowRestore's reads and writes through Accessibility (a fit, a fitted window's way back), on
    /// the element a placement holds. The window server says whether the window is still listed.
    @MainActor public struct AXWindows: @MainActor WindowRestore.Access {
        public let sizer: WindowSizer
        public init(sizer: WindowSizer) { self.sizer = sizer }
        public func frame(_ p: Placement) -> CGRect? { WindowSizer.frame(of: p.element) }
        public func isFullScreen(_ p: Placement) -> Bool { WindowSizer.isFullScreen(p.element) }
        public func isListed(_ p: Placement) -> Bool { WindowSizer.liveBounds(of: p.windowID) != nil }
        public func visibleArea(around r: CGRect) -> CGRect? { WindowSizer.visibleArea(around: r) }
        public func setPosition(_ p: Placement, _ origin: CGPoint) -> WindowRestore.Write { WindowSizer.write(WindowSizer.set(p.element, position: origin)) }
        public func setSize(_ p: Placement, _ size: CGSize) -> WindowRestore.Write { WindowSizer.write(WindowSizer.set(p.element, size: size)) }
        public func put(_ p: Placement, at frame: CGRect) -> Bool { sizer.restore(p.homed(at: frame)) }
        public func name(_ p: Placement) -> String { WindowRestore.name(app: p.appName, title: p.title) }
    }

    /// An Accessibility write's answer as WindowRestore takes it: cannotComplete is what a messaging
    /// timeout returns (a busy app, which may still apply the write).
    public nonisolated static func write(_ e: AXError) -> WindowRestore.Write {
        switch e {
        case .success: return .done
        case .cannotComplete: return .timedOut
        default: return .refused(e.rawValue)
        }
    }

    // MARK: Placing a window

    /// A window the Host has taken hold of through Accessibility, with where it came from. The element
    /// is resolved once, at placement time: matching by title/frame again after the move would fail
    /// (the frame changed) and the element stays valid as long as the window exists.
    public struct Placement {
        public let windowID: CGWindowID
        public let pid: pid_t
        public let element: AXUIElement
        /// Where the window was before the Host touched it (CG global points).
        public let originalFrame: CGRect
        public let appName: String
        public let title: String

        public init(windowID: CGWindowID, pid: pid_t, element: AXUIElement, originalFrame: CGRect, appName: String, title: String) {
            self.windowID = windowID
            self.pid = pid
            self.element = element
            self.originalFrame = originalFrame
            self.appName = appName
            self.title = title
        }

        /// The same window with `frame` as its way home: the stage staging a window the Host had
        /// fitted, and a fitted window going back (WindowRestore).
        public func homed(at frame: CGRect) -> Placement {
            Placement(windowID: windowID, pid: pid, element: element, originalFrame: frame, appName: appName, title: title)
        }
    }

    /// The Accessibility window of `pid` whose frame is `rect` (a stranger found on the stage through
    /// the window list, a window the ledger kept), a tie broken by `titleHash`; nil when none or more
    /// than one matches.
    public nonisolated static func axWindow(pid: pid_t, frame rect: CGRect, titleHash: String? = nil) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, lookupMessagingTimeout)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let candidates = value as? [AXUIElement], !candidates.isEmpty else { return nil }
        for c in candidates { AXUIElementSetMessagingTimeout(c, lookupMessagingTimeout) }
        let read = candidates.map { AXWindowMatch.Candidate(title: titleHash == nil ? nil : string(of: $0, kAXTitleAttribute), frame: frame(of: $0)) }
        return AXWindowMatch.pick(read, frame: rect, titleHash: titleHash).map { candidates[$0] }
    }

    /// Moves a window's top-left corner (CG global points).
    public nonisolated static func setPosition(_ element: AXUIElement, _ origin: CGPoint) -> AXError { set(element, position: origin) }

    /// A frame of `size` centred below the main display's menu bar: home for a window whose real home
    /// is unknown or was itself on the stage display.
    public static func homeFrame(size: CGSize) -> CGRect { homeFrame(size: size, main: CGDisplayBounds(CGMainDisplayID())) }

    /// `homeFrame(size:)` for a main display at `main` (pure).
    public nonisolated static func homeFrame(size: CGSize, main: CGRect) -> CGRect {
        let menuBar: CGFloat = 33
        let w = min(size.width, main.width), h = min(size.height, main.height - menuBar)
        return CGRect(x: (main.midX - w / 2).rounded(), y: (main.minY + menuBar + (main.height - menuBar - h) / 2).rounded(), width: w, height: h)
    }

    /// Whether the window is in a full-screen Space (the AXFullScreen attribute AppKit windows expose).
    public nonisolated static func isFullScreen(_ element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXFullScreen" as CFString, &value) == .success else { return false }
        return (value as? Bool) ?? false
    }

    /// Whether the window's size may be written at all (a fixed-size panel, a sheet, a window the app
    /// will not resize say no): checked before anything is written, so such a window is refused
    /// without a nudge to undo.
    public nonisolated static func isSizeSettable(_ element: AXUIElement) -> Bool {
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(element, kAXSizeAttribute as CFString, &settable) == .success else { return false }
        return settable.boolValue
    }

    /// Resolves `window` to its AX element and records its current frame, without moving it. Nil if
    /// Accessibility is off or the window cannot be matched (see `AXWindowMatch`).
    public func placement(for window: ListedWindow) -> Placement? {
        guard AXIsProcessTrusted() else {
            if !warnedUntrusted {
                warnedUntrusted = true
                log("Window sizing needs Accessibility permission (the same one input needs); leaving windows at their size.")
            }
            return nil
        }
        let app = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(app, Self.lookupMessagingTimeout)
        guard let ax = Self.axWindow(matching: window, in: app) else {
            log("Window sizing: no single Accessibility window of \(window.ownerName) matches window \(window.windowID); not touching it.")
            return nil
        }
        // Every later move and restore (and the atexit emergency restore) goes through this element:
        // the short timeout bounds each of those calls into a hung app.
        AXUIElementSetMessagingTimeout(ax, Self.windowMessagingTimeout)
        // The AX frame is live; the listed one can be stale.
        let original = Self.frame(of: ax) ?? Self.liveBounds(of: window.windowID) ?? window.bounds
        let title = window.title ?? Self.string(of: ax, kAXTitleAttribute) ?? ""
        return Placement(windowID: window.windowID, pid: window.pid, element: ax, originalFrame: original,
                         appName: window.ownerName, title: title)
    }

    /// Moves and resizes the window to `frame`, wherever that is: no on-screen clamping here, the
    /// destination may be the stage display. Position, size, position: an app that clamps the size may
    /// shift the origin. Returns the first AX error.
    @discardableResult
    public nonisolated static func move(_ element: AXUIElement, to frame: CGRect) -> AXError {
        var first = AXError.success
        func note(_ e: AXError) { if first == .success, e != .success { first = e } }
        note(set(element, position: frame.origin))
        note(set(element, size: frame.size))
        note(set(element, position: frame.origin))
        return first
    }

    /// `move` for a placement.
    @discardableResult
    public func move(_ p: Placement, to frame: CGRect) -> AXError { Self.move(p.element, to: frame) }

    /// Puts the window back at `p.originalFrame`. True when it is back, or there is nothing left to
    /// restore (window closed, app quit). Never leaves a live window off every real display: if its
    /// original display has gone meanwhile, it is nudged onto the main one.
    @discardableResult
    public func restore(_ p: Placement) -> Bool {
        var err = move(p, to: p.originalFrame)
        if err == .invalidUIElement { return true }   // gone: nothing to restore
        if err == .cannotComplete {
            // Also what a messaging timeout returns, so ask the window server whether the window still
            // exists before treating it as gone; a busy app gets one more try.
            guard Self.liveBounds(of: p.windowID) != nil else { return true }
            err = move(p, to: p.originalFrame)
        }
        if let live = Self.liveBounds(of: p.windowID), !Self.onAnyScreen(live),
           let area = Self.visibleArea(around: CGDisplayBounds(CGMainDisplayID())) {
            // The original display was unplugged while the window was away: keep it reachable.
            let origin = WindowRestore.keep(live, in: area)
            _ = Self.set(p.element, position: origin)
            log("Window placement: \(p.appName)'s original display is gone; moved it onto the main display at \(Int(origin.x)),\(Int(origin.y)).")
        }
        return err == .success
    }

    /// AXError for the log.
    public nonisolated static func axErrorName(_ e: AXError) -> String {
        switch e {
        case .success: return "success"
        case .apiDisabled: return "apiDisabled (Accessibility not granted)"
        case .cannotComplete: return "cannotComplete"
        case .attributeUnsupported: return "attributeUnsupported"
        case .illegalArgument: return "illegalArgument"
        case .invalidUIElement: return "invalidUIElement"
        case .notImplemented: return "notImplemented"
        case .failure: return "failure"
        default: return "AXError \(e.rawValue)"
        }
    }

    /// Does `rect` touch any display NSScreen knows (CG coordinates)? The stage display counts while
    /// it exists, which is what `restore` wants: a stale read of the window still on it is not "off
    /// every screen".
    public static func onAnyScreen(_ rect: CGRect) -> Bool {
        onAnyScreen(rect, screens: NSScreen.screens.map(\.frame))
    }

    /// `onAnyScreen` for NSScreen frames (bottom-left origin, the first the primary display's). Pure.
    public nonisolated static func onAnyScreen(_ rect: CGRect, screens: [CGRect]) -> Bool {
        guard let primaryHeight = screens.first?.height else { return true }
        return screens.contains { f in
            CGRect(x: f.minX, y: primaryHeight - f.maxY, width: f.width, height: f.height).intersects(rect)
        }
    }

    // MARK: Finding the AX window

    /// The AX window of `window`'s app that is `window` (see `AXWindowMatch`), or nil.
    public nonisolated static func axWindow(matching window: ListedWindow, in app: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let candidates = value as? [AXUIElement], !candidates.isEmpty else { return nil }
        // The timeout on `app` does not carry over to its windows: a busy app would otherwise hold the
        // main thread for the ~1.5 s default per candidate.
        for c in candidates { AXUIElementSetMessagingTimeout(c, lookupMessagingTimeout) }
        let read = candidates.map { AXWindowMatch.Candidate(title: string(of: $0, kAXTitleAttribute), frame: frame(of: $0)) }
        let bounds = liveBounds(of: window.windowID) ?? window.bounds
        return AXWindowMatch.pick(read, title: window.title, bounds: bounds).map { candidates[$0] }
    }

    /// The window server's current bounds (CG global, top-left origin, the same space AX uses).
    public nonisolated static func liveBounds(of id: CGWindowID) -> CGRect? {
        listedWindow(id)?.bounds
    }

    /// The window server's listing of one window, on screen or not; nil once it is closed.
    public nonisolated static func listedWindow(_ id: CGWindowID) -> ListedWindow? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
              let info = list.first else { return nil }
        return ListedWindow(info: info)
    }

    /// Every on-screen window but the desktop's, front to back (the stage's eviction scan).
    public nonisolated static func onScreenWindows() -> [ListedWindow] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap(ListedWindow.init(info:))
    }

    // MARK: Staying on screen

    /// The active displays' frames (CG global points, the stage display's while it exists).
    public nonisolated static func displayFrames() -> [CGRect] {
        activeDisplays().map { CGDisplayBounds($0) }
    }

    /// The active displays (the stage display's while it exists).
    public nonisolated static func activeDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    /// The visible frame (menu bar and Dock excluded) of the display holding most of `rect`, in CG
    /// global coordinates. NSScreen is bottom-left based on the primary display; flip it.
    public static func visibleArea(around rect: CGRect) -> CGRect? {
        guard let primaryHeight = NSScreen.screens.first?.frame.height else { return nil }
        let areas = NSScreen.screens.map { screen -> CGRect in
            let v = screen.visibleFrame
            return CGRect(x: v.minX, y: primaryHeight - v.maxY, width: v.width, height: v.height)
        }
        let overlap = { (area: CGRect) -> CGFloat in
            let i = area.intersection(rect)
            return i.isNull ? 0 : i.width * i.height
        }
        return areas.max { overlap($0) < overlap($1) }
    }

    /// The NSScreen for a display ID. Nil until AppKit has noticed the display (it learns about it
    /// through the run loop).
    public static func screen(for id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == id }
    }

    /// A display's area below its menu bar in CG (top-left) coordinates; nil until AppKit knows it.
    public static func usableArea(of id: CGDirectDisplayID) -> CGRect? {
        guard let screen = screen(for: id), let primaryHeight = NSScreen.screens.first?.frame.height else { return nil }
        let v = screen.visibleFrame
        return CGRect(x: v.minX, y: primaryHeight - v.maxY, width: v.width, height: v.height)
    }

    // MARK: AX attribute plumbing

    nonisolated static func string(of element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private nonisolated static func position(of element: AXUIElement) -> CGPoint? {
        var point = CGPoint.zero
        guard let value = axValue(of: element, kAXPositionAttribute),
              AXValueGetValue(value, .cgPoint, &point) else { return nil }
        return point
    }

    private nonisolated static func size(of element: AXUIElement) -> CGSize? {
        var size = CGSize.zero
        guard let value = axValue(of: element, kAXSizeAttribute),
              AXValueGetValue(value, .cgSize, &size) else { return nil }
        return size
    }

    /// The window's AX frame (CG global points). It reads a move as soon as the app accepted it, before
    /// the window list shows it (the stage's settle loop and eviction scan rely on that).
    public nonisolated static func frame(of element: AXUIElement) -> CGRect? {
        guard let origin = position(of: element), let size = size(of: element) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private nonisolated static func axValue(of element: AXUIElement, _ attribute: String) -> AXValue? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return (value as! AXValue)
    }

    public nonisolated static func set(_ element: AXUIElement, position: CGPoint) -> AXError {
        var point = position
        guard let value = AXValueCreate(.cgPoint, &point) else { return .failure }
        return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value)
    }

    public nonisolated static func set(_ element: AXUIElement, size: CGSize) -> AXError {
        var s = size
        guard let value = AXValueCreate(.cgSize, &s) else { return .failure }
        return AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value)
    }
}
#endif
