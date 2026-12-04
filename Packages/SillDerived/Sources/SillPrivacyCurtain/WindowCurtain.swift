// Derived from Sill (github.com/Saffsanity/sill) Sources/SillHost/PrivacyCurtain.swift at 16a7d44 (WindowCurtain and CurtainView, lines 20–185). Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display: wrapped in #if os(macOS); public and main-actor; raising is two steps, `prepare` (windows ordered in at alpha 0, so the capture lists them and their CGWindowIDs can be excluded; a window added while the others show waits at alpha 0 too) and `show` (full black, or CurtainPolicy.debugAlpha in a DEBUG build), with `drop` for the screens that went, so nothing shows before the exclusion is confirmed; a DEBUG build being traced by a debugger (sysctl P_TRACED) prepares nothing (CurtainDebug); `liftNow` is the synchronous lift a quit or a signal handler calls first; `perform` carries out CurtainPolicy's window, pointer and hint actions; the pointer hider is injected; the hint's words are CurtainPolicy.Words; the `.left` hint and the previews are left out.
// SPDX-License-Identifier: Apache-2.0

#if os(macOS)
public import AppKit
import CoreGraphics
import Darwin

/// The black windows: one per covered screen, borderless, black, opaque, no shadow, ignoring the mouse
/// (clicks reach what is under them), on every Space and beside full-screen windows, stationary (Mission
/// Control and Show Desktop leave them in place), out of the window cycle and the Window menu, never
/// hidden with the Host (Hide Others in another app leaves them up), ordered in without activating the
/// Host and without animation, at `CurtainPolicy.windowLevel`: above everything but the lock screen, so a
/// lock shows over them. They go with the process when the Host ends (Sill's G0: 14 and 16 ms).
///
/// Nothing here touches gamma or calls `CGDisplayRestoreColorSyncSettings()`.
@MainActor
public final class WindowCurtain {
    private var windows: [UInt32: NSWindow] = [:]
    private var shown = false
    /// The hint's wording and when it fades: a window made meanwhile (a screen plugged in) shows it too.
    private var hint: CurtainPolicy.Hint = .lock
    private var hintUntil: Date?
    private var fading: Task<Void, Never>?
    /// The pointer over the black.
    public let pointer: PointerHider
    /// While shown: the Mac's wake, at which the pointer's hide is made again.
    private var wakeObservers: [any NSObjectProtocol] = []

    public init(pointer: PointerHider = PointerHider()) {
        self.pointer = pointer
    }

    /// The screens with a window now.
    public var screens: [UInt32] { Array(windows.keys).sorted() }
    /// Every curtain window's CGWindowID, for the capture's exclusion.
    public var windowIDs: [UInt32] { windows.values.map { UInt32(truncatingIfNeeded: $0.windowNumber) } }
    /// The black shows.
    public var isShowing: Bool { shown }

    /// Carries out one of CurtainPolicy's actions that is the curtain's own (`prepare`, `show`, `drop`,
    /// `lift`, `pointer`, `renewPointer`, `hint`). False for the glue's (`requestExclusion`, `lock`,
    /// `state`, `line`).
    @discardableResult
    public func perform(_ action: CurtainPolicy.Action) -> Bool {
        switch action {
        case .prepare(let screens): prepare(screens)
        case .show: show()
        case .drop(let screens): drop(screens)
        case .lift: liftNow()
        case .pointer(let hidden): setPointer(hidden: hidden)
        case .renewPointer: if shown { pointer.renew() }
        case .hint(let hint, let seconds): self.hint(hint, for: seconds)
        case .requestExclusion, .lock, .state, .line: return false
        }
        return true
    }

    /// New windows on `screens` (those without one), ordered in at alpha 0: on screen, so the capture
    /// lists them and can leave them out, but nothing shows yet. Refused while a DEBUG build is traced.
    ///
    /// At alpha 0 even while the others show (a screen plugged in, or Glass Act's virtual display made, under
    /// the curtain): only `show`, which CurtainPolicy asks once the exclusion holds for it too, brings it to
    /// black. A window at full black before that could be captured, a black picture on the Viewer (and a
    /// virtual display is the very screen the Viewer sees); the price is that screen uncovered here for
    /// the exclusion's round trip. CurtainPolicy neither counts it nor reports the virtual display meanwhile.
    public func prepare(_ screens: [UInt32]) {
        if CurtainDebug.refusesCurtain { return }
        for id in screens where windows[id] == nil {
            let window = Self.makeWindow(on: id)
            window.alphaValue = 0
            // The hint showing now shows on it too, once it is shown.
            if shown, let until = hintUntil, until > Date() { (window.contentView as? CurtainView)?.showHint(hint) }
            window.orderFrontRegardless()
            windows[id] = window
        }
        for (id, window) in windows {
            let rect = Self.frame(of: id)
            if window.frame != rect { window.setFrame(rect, display: true) }
        }
    }

    /// Every window to full black (a DEBUG build: `CurtainPolicy.debugAlpha`), now that the exclusion holds.
    public func show() {
        guard !windows.isEmpty else { return }
        shown = true
        for window in windows.values {
            window.alphaValue = CurtainDebug.shownAlpha
            window.orderFrontRegardless()
        }
        if wakeObservers.isEmpty {
            let center = NSWorkspace.shared.notificationCenter
            wakeObservers = [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification].map { name in
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.pointer.reassert() }
                }
            }
        }
    }

    /// The windows of screens that went, ordered out (after the new ones show).
    public func drop(_ screens: [UInt32]) {
        for id in screens {
            windows.removeValue(forKey: id)?.orderOut(nil)
        }
        if windows.isEmpty { liftNow() }
    }

    /// Down now, synchronously: the pointer shown first (never a pointer left hidden), every window
    /// ordered out. Safe to call at any time, any number of times: a quit's and a signal's first step.
    public func liftNow() {
        shown = false
        pointer.show()
        for observer in wakeObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        wakeObservers = []
        fading?.cancel()
        fading = nil
        hintUntil = nil
        for window in windows.values { window.orderOut(nil) }
        windows = [:]
    }

    /// The pointer hidden (only while shown) or shown.
    public func setPointer(hidden: Bool) {
        if hidden, shown { pointer.hide() } else { pointer.show() }
    }

    /// The hint's two lines on every window for `seconds`, then a fade.
    public func hint(_ hint: CurtainPolicy.Hint, for seconds: Double) {
        guard !windows.isEmpty else { return }
        self.hint = hint
        hintUntil = Date().addingTimeInterval(seconds)
        for window in windows.values { (window.contentView as? CurtainView)?.showHint(hint) }
        fading?.cancel()
        fading = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled else { return }
            self.hintUntil = nil
            for window in self.windows.values { (window.contentView as? CurtainView)?.fadeHint() }
        }
    }

    private static func makeWindow(on display: UInt32) -> NSWindow {
        let rect = Self.frame(of: display)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.backgroundColor = .black
        window.isOpaque = CurtainPolicy.windowOpaque
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = NSWindow.Level(rawValue: CurtainPolicy.windowLevel)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.canHide = false
        window.animationBehavior = .none
        window.isExcludedFromWindowsMenu = true
        window.tabbingMode = .disallowed
        window.contentView = CurtainView(frame: NSRect(origin: .zero, size: rect.size))
        window.setFrame(rect, display: false)
        return window
    }

    /// A display's frame in AppKit's coordinates (origin at the main display's bottom left, y up) from
    /// CoreGraphics' bounds (origin at its top left, y down), which are current as soon as the
    /// reconfiguration callback runs, before AppKit's list of screens follows.
    public static func frame(of display: UInt32) -> NSRect {
        let bounds = CGDisplayBounds(display)
        let main = CGDisplayBounds(CGMainDisplayID())
        return NSRect(x: bounds.minX, y: main.height - bounds.maxY, width: bounds.width, height: bounds.height)
    }
}

/// What each black window shows: black, and while the hint shows its two lines in the middle (15 pt,
/// 35 % white, CurtainPolicy.Words), faded out after its time.
@MainActor
public final class CurtainView: NSView {
    private let label = NSTextField(wrappingLabelWithString: "")

    public override init(frame: NSRect) {
        super.init(frame: frame)
        label.font = .systemFont(ofSize: 15)
        label.textColor = NSColor(white: 1, alpha: 0.35)
        label.alignment = .center
        label.drawsBackground = false
        label.isBezeled = false
        label.isEditable = false
        label.isSelectable = false
        label.alphaValue = 0
        addSubview(label)
    }

    public required init?(coder: NSCoder) { nil }

    public override var isOpaque: Bool { true }

    public override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        dirtyRect.fill()
    }

    public override func layout() {
        super.layout()
        let width = max(0, min(640, bounds.width - 40))
        let height = label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 10_000)).height ?? 40
        label.frame = NSRect(x: (bounds.width - width) / 2, y: (bounds.height - height) / 2, width: width, height: height)
    }

    /// The hint's two lines, now.
    public func showHint(_ hint: CurtainPolicy.Hint) {
        label.stringValue = CurtainPolicy.Words.hintFirst(hint) + "\n" + CurtainPolicy.Words.hintSecond(hint)
        label.alphaValue = 1
        needsLayout = true
    }

    /// The hint fades out.
    public func fadeHint() {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.6
            self.label.animator().alphaValue = 0
        }
    }
}

/// A DEBUG build's safety: a stopped process's black cannot be lifted (its watchdog is stopped too), so a
/// build being traced by a debugger never curtains, and a DEBUG curtain is see-through.
public enum CurtainDebug {
    /// This is a DEBUG build.
    public static var isDebugBuild: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    /// The shown curtain's alpha: 1, or `CurtainPolicy.debugAlpha` in a DEBUG build.
    public static var shownAlpha: CGFloat { isDebugBuild ? CurtainPolicy.debugAlpha : 1 }

    /// A DEBUG build traced by a debugger now: no curtain (CurtainPolicy.Environment.refusedUnderDebugger).
    public static var refusesCurtain: Bool { isDebugBuild && isTraced() }

    /// Whether a debugger traces this process (sysctl's P_TRACED).
    public static func isTraced() -> Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        let result = mib.withUnsafeMutableBufferPointer { sysctl($0.baseAddress, UInt32($0.count), &info, &size, nil, 0) }
        return result == 0 && (info.kp_proc.p_flag & P_TRACED) != 0
    }
}
#endif
