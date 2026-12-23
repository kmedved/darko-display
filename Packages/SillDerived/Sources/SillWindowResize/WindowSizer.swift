// Derived from Sill (github.com/Saffsanity/sill) Sources/SillHost/WindowSizer.swift at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display.
// SPDX-License-Identifier: Apache-2.0

#if os(macOS)
import AppKit
public import ApplicationServices
public import CoreGraphics
import Foundation

/// One window as the window server lists it (`CGWindowListCopyWindowInfo`). `title` is the window server's
/// name, which macOS gives only to a process with Screen Recording (nil otherwise); the Host has it for capture.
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
    init?(info: [String: Any]) {
        guard let id = info[kCGWindowNumber as String] as? CGWindowID,
              let pid = info[kCGWindowOwnerPID as String] as? pid_t,
              let b = info[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: b as CFDictionary) else { return nil }
        self.init(windowID: id, pid: pid, ownerName: (info[kCGWindowOwnerName as String] as? String) ?? "?",
                  title: info[kCGWindowName as String] as? String, bounds: rect,
                  layer: (info[kCGWindowLayer as String] as? Int) ?? 0, alpha: (info[kCGWindowAlpha as String] as? Double) ?? 1)
    }
}

/// Which of an app's Accessibility windows is the one the window server lists, over what was read of each
/// candidate. Pure.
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
    static let tolerance: CGFloat = 4

    public struct Candidate: Equatable, Sendable {
        public var title: String?
        public var frame: CGRect?
        public init(title: String?, frame: CGRect?) {
            self.title = title
            self.frame = frame
        }
    }

    private static func close(_ f: CGRect, _ rect: CGRect) -> Bool {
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

/// The Accessibility side of per-window Aa: finds a window's element, reads its frame, moves and sizes it.
///
/// Main actor, like the orchestrator that calls it (NSScreen is main-actor). The AX calls are
/// synchronous IPC into the target app, so each app element *and* the matched window element get a
/// short messaging timeout (a timeout set on one element covers that element only, per AXUIElement.h).
/// A move is three writes and a restore at most two moves and a nudge, so one wedged window holds the main
/// actor under 2 s, inside WindowAaShutdown's 3 s watchdog.
@MainActor
public final class WindowSizer {
    /// The messaging timeout on a matched window's element (seconds): every later read and write goes
    /// through it, on the main actor, so a beachballing app stalls the Host this long per call (it returns
    /// kAXErrorCannotComplete, `WindowRestore.Write.timedOut`).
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

    /// A window the Host has taken hold of through Accessibility. The element is resolved once: matching by
    /// title/frame again after a move would fail (the frame changed) and the element stays valid as long as the
    /// window exists.
    public struct Placement {
        public let windowID: CGWindowID
        let pid: pid_t
        let element: AXUIElement
        let appName: String
        let title: String
    }

    /// A frame of `size` centred below the menu bar of a main display at `main`: home for a window whose real
    /// home is unknown or was itself on the stage display.
    public nonisolated static func homeFrame(size: CGSize, main: CGRect) -> CGRect {
        let menuBar: CGFloat = 33
        let w = min(size.width, main.width), h = min(size.height, main.height - menuBar)
        return CGRect(x: (main.midX - w / 2).rounded(), y: (main.minY + menuBar + (main.height - menuBar - h) / 2).rounded(), width: w, height: h)
    }

    /// Whether the window is in a full-screen Space (the AXFullScreen attribute AppKit windows expose).
    nonisolated static func isFullScreen(_ element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXFullScreen" as CFString, &value) == .success else { return false }
        return (value as? Bool) ?? false
    }

    /// Whether the window's size may be written at all (a fixed-size panel, a sheet, a window the app
    /// will not resize say no): checked before anything is written, so such a window is refused
    /// without a nudge to undo.
    nonisolated static func isSizeSettable(_ element: AXUIElement) -> Bool {
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(element, kAXSizeAttribute as CFString, &settable) == .success else { return false }
        return settable.boolValue
    }

    /// Resolves `window` to its AX element, without moving it. Nil if Accessibility is off or the window
    /// cannot be matched (see `AXWindowMatch`).
    func placement(for window: ListedWindow) -> Placement? {
        guard AXIsProcessTrusted() else {
            if !warnedUntrusted {
                warnedUntrusted = true
                log("Window sizing needs Accessibility permission (the same one input needs); leaving windows at their size.")
            }
            return nil
        }
        let (elements, read) = Self.candidates(pid: window.pid, readingTitles: true)
        let bounds = Self.liveBounds(of: window.windowID) ?? window.bounds
        guard let ax = AXWindowMatch.pick(read, title: window.title, bounds: bounds).map({ elements[$0] }) else {
            log("Window sizing: no single Accessibility window of \(window.ownerName) matches window \(window.windowID); not touching it.")
            return nil
        }
        AXUIElementSetMessagingTimeout(ax, Self.windowMessagingTimeout)
        return Placement(windowID: window.windowID, pid: window.pid, element: ax, appName: window.ownerName,
                         title: window.title ?? Self.string(of: ax, kAXTitleAttribute) ?? "")
    }

    /// Moves and resizes the window to `frame`, wherever that is: no on-screen clamping here, the
    /// destination may be the stage display. Position, size, position: an app that clamps the size may
    /// shift the origin. Returns the first AX error.
    nonisolated static func move(_ element: AXUIElement, to frame: CGRect) -> AXError {
        let writes = [set(element, position: frame.origin), set(element, size: frame.size), set(element, position: frame.origin)]
        return writes.first { $0 != .success } ?? .success
    }

    /// Puts the window at `frame`. True when it is there, or there is nothing left to restore (window closed,
    /// app quit). Never leaves a live window off every real display: if its original display has gone
    /// meanwhile, it is nudged onto the main one.
    func restore(_ p: Placement, to frame: CGRect) -> Bool {
        var err = Self.move(p.element, to: frame)
        if err == .invalidUIElement { return true }   // gone: nothing to restore
        if err == .cannotComplete {
            // Also what a messaging timeout returns, so ask the window server whether the window still
            // exists before treating it as gone; a busy app gets one more try.
            guard Self.liveBounds(of: p.windowID) != nil else { return true }
            err = Self.move(p.element, to: frame)
        }
        if let live = Self.liveBounds(of: p.windowID), !Self.onAnyScreen(live),
           let area = Self.visibleArea(around: CGDisplayBounds(CGMainDisplayID())) {
            let origin = WindowRestore.keep(live, in: area)
            _ = Self.set(p.element, position: origin)
            log("Window placement: \(p.appName)'s original display is gone; moved it onto the main display at \(Int(origin.x)),\(Int(origin.y)).")
        }
        return err == .success
    }

    /// Does `rect` touch any display NSScreen knows? The stage display counts while it exists, which is what
    /// `restore` wants: a stale read of the window still on it is not "off every screen".
    private static func onAnyScreen(_ rect: CGRect) -> Bool {
        NSScreen.screens.isEmpty || NSScreen.screens.contains { global($0.frame).intersects(rect) }
    }

    // MARK: Finding the AX window

    /// The Accessibility window of `pid` whose frame is `rect` (a stranger found on the stage through
    /// the window list, a window the ledger kept), a tie broken by `titleHash`; nil when none or more
    /// than one matches.
    nonisolated static func axWindow(pid: pid_t, frame rect: CGRect, titleHash: String?) -> AXUIElement? {
        let (elements, read) = candidates(pid: pid, readingTitles: titleHash != nil)
        return AXWindowMatch.pick(read, frame: rect, titleHash: titleHash).map { elements[$0] }
    }

    /// An app's Accessibility windows, and what each is matched by.
    private nonisolated static func candidates(pid: pid_t, readingTitles: Bool) -> (elements: [AXUIElement], read: [AXWindowMatch.Candidate]) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, lookupMessagingTimeout)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let elements = value as? [AXUIElement] else { return ([], []) }
        // The timeout on `app` does not carry over to its windows: a busy app would otherwise hold the
        // main thread for the ~1.5 s default per candidate.
        for element in elements { AXUIElementSetMessagingTimeout(element, lookupMessagingTimeout) }
        return (elements, elements.map {
            AXWindowMatch.Candidate(title: readingTitles ? string(of: $0, kAXTitleAttribute) : nil, frame: frame(of: $0))
        })
    }

    /// The window server's current bounds (CG global, top-left origin, the same space AX uses).
    nonisolated static func liveBounds(of id: CGWindowID) -> CGRect? {
        listedWindow(id)?.bounds
    }

    /// The window server's listing of one window, on screen or not; nil once it is closed.
    nonisolated static func listedWindow(_ id: CGWindowID) -> ListedWindow? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
              let info = list.first else { return nil }
        return ListedWindow(info: info)
    }

    /// Every on-screen window but the desktop's, front to back.
    nonisolated static func onScreenWindows() -> [ListedWindow] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap(ListedWindow.init(info:))
    }

    // MARK: The displays

    /// The active displays (the stage display's while it exists).
    nonisolated static func activeDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    /// An NSScreen rectangle (bottom-left origin, on the primary display) in CG global points.
    private static func global(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: (NSScreen.screens.first?.frame.height ?? 0) - r.maxY, width: r.width, height: r.height)
    }

    /// The visible frame (menu bar and Dock excluded) of the display holding most of `rect`.
    static func visibleArea(around rect: CGRect) -> CGRect? {
        let overlap = { (area: CGRect) -> CGFloat in
            let i = area.intersection(rect)
            return i.isNull ? 0 : i.width * i.height
        }
        return NSScreen.screens.map { global($0.visibleFrame) }.max { overlap($0) < overlap($1) }
    }

    /// The NSScreen for a display ID. Nil until AppKit has noticed the display (it learns about it
    /// through the run loop).
    static func screen(for id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == id }
    }

    /// A display's area below its menu bar; nil until AppKit knows it.
    static func usableArea(of id: CGDirectDisplayID) -> CGRect? {
        screen(for: id).map { global($0.visibleFrame) }
    }

    // MARK: AX attribute plumbing

    nonisolated static func string(of element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    /// The window's AX frame (CG global points). It reads a move as soon as the app accepted it, before
    /// the window list shows it (the stage's settle loop and eviction scan rely on that).
    nonisolated static func frame(of element: AXUIElement) -> CGRect? {
        var origin = CGPoint.zero, size = CGSize.zero
        guard let position = axValue(of: element, kAXPositionAttribute), AXValueGetValue(position, .cgPoint, &origin),
              let extent = axValue(of: element, kAXSizeAttribute), AXValueGetValue(extent, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private nonisolated static func axValue(of element: AXUIElement, _ attribute: String) -> AXValue? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return (value as! AXValue)
    }

    nonisolated static func set(_ element: AXUIElement, position: CGPoint) -> AXError {
        var point = position
        guard let value = AXValueCreate(.cgPoint, &point) else { return .failure }
        return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value)
    }

    nonisolated static func set(_ element: AXUIElement, size: CGSize) -> AXError {
        var s = size
        guard let value = AXValueCreate(.cgSize, &s) else { return .failure }
        return AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value)
    }
}
#endif
