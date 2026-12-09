// Adapted from Duo Desktop app/DuoDesktop/DirectTouch.swift at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// Duo's touch mapping is itself adapted from Glass Act Apps/iPad/CanvasView.swift at 486f115 (MIT, Copyright (c)
// 2026 Brian Lopez).
// darko-display changes: `@MainActor` for Swift 6; public API; the three-finger shortcuts go to a `TouchShortcutSink`
// (the app's keyboard engine) instead of Duo's `MacKeyboardEngine`, with the shortcuts defined here. Wave 13B: scrolls
// carry their gesture's phases (INPUT kind 8, `sendsScrollPhases`), the fingers' and the glide's each closed.
import CoreGraphics
import DarkoCore
import Foundation

/// A Mac keyboard shortcut a touch gesture sends.
public struct TouchShortcut: Equatable, Sendable {
    public let id: String
    public let title: String
    public let code: UInt16
    public let modifiers: MacModifier
    /// The key's own event flags (an arrow carries fn and numeric pad).
    public let keyFlags: UInt32

    public init(id: String, title: String, code: UInt16, modifiers: MacModifier, keyFlags: UInt32 = 0) {
        self.id = id
        self.title = title
        self.code = code
        self.modifiers = modifiers
        self.keyFlags = keyFlags
    }

    /// The Mac's default Mission Control shortcuts (⌃ + arrow).
    public static let missionControl = TouchShortcut(id: "missioncontrol", title: "Mission Control", code: 126,
                                                     modifiers: .control, keyFlags: MacKeyFlags.arrow)
    public static let appExpose = TouchShortcut(id: "appexpose", title: "App Exposé", code: 125,
                                                modifiers: .control, keyFlags: MacKeyFlags.arrow)
    public static let spaceRight = TouchShortcut(id: "spaceright", title: "Space to the right", code: 124,
                                                 modifiers: .control, keyFlags: MacKeyFlags.arrow)
    public static let spaceLeft = TouchShortcut(id: "spaceleft", title: "Space to the left", code: 123,
                                                modifiers: .control, keyFlags: MacKeyFlags.arrow)
}

/// Sends a shortcut with the keyboard's latched modifiers (the app's keyboard engine).
@MainActor
public protocol TouchShortcutSink: AnyObject {
    func sendShortcut(_ shortcut: TouchShortcut)
}

/// Touch on the Mac's picture, the way Apple maps touch on a touch-display MacBook: tap = click where you touch
/// (quick taps are a double or triple click); one finger moving at once = scroll, content following the finger, with
/// a glide after a quick swipe; touch and hold, then move = drag with the button held; touch and hold, then lift
/// without moving = right click; three-finger swipes = the Mac's default Mission Control / App Exposé / Spaces
/// shortcuts; a swipe in from the picture's top or bottom edge = the pointer to that edge (shows a hidden menu bar or
/// Dock). Positions are canvas pixels, from the negotiated canvas (`setCanvas`).
@MainActor
public final class DirectTouchEngine {
    public let sink: any InputSink
    /// The pointer moved here (canvas px): drawn at once, ahead of the Host's report.
    public var onPointer: ((Int, Int) -> Void)?
    /// Held modifiers around a click (Command-click), as the trackpad's click; set by the session.
    public var modifierWrap: (() -> Void) -> Void = { $0() }
    /// Sends the three-finger swipes' keyboard shortcuts; set by the session.
    public weak var keys: (any TouchShortcutSink)?

    public private(set) var canvasWidth = 1920
    public private(set) var canvasHeight = 1080
    public private(set) var dragging = false
    private var last: (Int, Int)?
    private var clicks = ClickCounter()
    /// Scrolls go out with their gesture's phases (INPUT kind 8, `PhasedScroll`): the session's Host takes them
    /// (Glass Act's `ViewerController.sendsScrollPhases`). Otherwise kind 7, and a gesture's ends send nothing.
    public var sendsScrollPhases = false
    private var scrollOut = ScrollOutput()
    /// Where the current scroll started (the pointer is put there, so the Mac scrolls what is under the finger).
    private var scrollAt: (Int, Int)?
    /// A touch held still long enough: where it touched. Moving then drags; lifting then is a right click.
    public private(set) var holdAt: (Int, Int)?

    public init(sink: any InputSink) { self.sink = sink }

    /// The session's full picture width (before any shrink on a slow link): scrolls are sent in full-size pixels,
    /// so a finger moves the Mac's content the same distance whatever size is being sent.
    public private(set) var fullWidth = 1920

    public func setCanvas(width: Int, height: Int, fullWidth full: Int? = nil) {
        guard width > 0, height > 0 else { return }
        fullWidth = max(width, full ?? width)
        if width != canvasWidth || height != canvasHeight {
            // A touch in progress carries on at the same place on the Mac in the new picture's pixels.
            let fx = Double(width) / Double(canvasWidth), fy = Double(height) / Double(canvasHeight)
            func rescale(_ p: (Int, Int)?) -> (Int, Int)? {
                p.map { (min(width - 1, Int(Double($0.0) * fx)), min(height - 1, Int(Double($0.1) * fy))) }
            }
            last = rescale(last)
            scrollAt = rescale(scrollAt)
            holdAt = rescale(holdAt)
        }
        canvasWidth = width
        canvasHeight = height
    }

    /// A view point to a canvas pixel, through the picture's rectangle on screen. Nil off the picture (in the
    /// black bands); `clamp` pins it to the edge instead, for drags and scrolls that leave it.
    public nonisolated static func canvasPoint(_ p: CGPoint, picture: CGRect, canvasWidth: Int, canvasHeight: Int,
                                               clamp: Bool = false) -> (Int, Int)? {
        guard picture.width > 0, picture.height > 0, canvasWidth > 0, canvasHeight > 0,
              p.x.isFinite, p.y.isFinite else { return nil }
        let fx = ((p.x - picture.minX) / picture.width * CGFloat(canvasWidth)).rounded(.down)
        let fy = ((p.y - picture.minY) / picture.height * CGFloat(canvasHeight)).rounded(.down)
        // Bounded while still floating point, so a far-off point can't trap the Int conversion.
        var cx = Int(min(CGFloat(canvasWidth), max(-1, fx)))
        var cy = Int(min(CGFloat(canvasHeight), max(-1, fy)))
        if clamp {
            cx = min(canvasWidth - 1, max(0, cx))
            cy = min(canvasHeight - 1, max(0, cy))
        }
        guard cx >= 0, cy >= 0, cx < canvasWidth, cy < canvasHeight else { return nil }
        return (cx, cy)
    }

    public func point(_ p: CGPoint, picture: CGRect, clamp: Bool = false) -> (Int, Int)? {
        Self.canvasPoint(p, picture: picture, canvasWidth: canvasWidth, canvasHeight: canvasHeight, clamp: clamp)
    }

    private func send(_ kind: UInt8, _ p: (Int, Int), a: Int = 0, b: Int = 0) {
        if kind <= InputKind.buttonUp {
            last = p
            onPointer?(p.0, p.1)
        }
        sink.sendInput(kind: kind, x: p.0, y: p.1, a: a, b: b)
    }

    /// A whole click at `p` (button 0 left, 1 right): the pointer moves there first, so the Mac's hover state sees
    /// it arrive. `slop`: how far apart (canvas px) taps can be and still count as one double click.
    public func click(at p: (Int, Int), button: Int, time: CFTimeInterval, slop: CGFloat = 40) {
        let count = clicks.press(at: CGPoint(x: p.0, y: p.1), button: button, time: time, slop: slop)
        send(InputKind.move, p)
        modifierWrap {
            self.send(InputKind.buttonDown, p, a: count, b: button)
            self.send(InputKind.buttonUp, p, a: count, b: button)
        }
    }

    /// One finger started dragging: press where it first touched, then follow it.
    public func beginDrag(at start: (Int, Int), now: (Int, Int)) {
        guard !dragging else { return }
        dragging = true
        send(InputKind.move, start)
        send(InputKind.buttonDown, start, a: 1, b: 0)
        send(InputKind.move, now)
    }

    public func dragMoved(to p: (Int, Int)) {
        guard dragging else { return }
        send(InputKind.move, p)
    }

    public func endDrag(at p: (Int, Int)?) {
        guard dragging else { return }
        dragging = false
        send(InputKind.buttonUp, p ?? last ?? (0, 0), a: 1, b: 0)
    }

    // MARK: Touch and hold

    /// A finger has been held still at `p` long enough. Nothing is sent yet: what it does depends on what follows.
    public func holdBegan(at p: (Int, Int)) { holdAt = p }

    /// The held finger moved (past the slop): press where it was held, then follow it.
    public func holdMoved(to p: (Int, Int)) {
        guard let start = holdAt else { return }
        if dragging { dragMoved(to: p) } else { beginDrag(at: start, now: p) }
    }

    /// The held finger lifted: the end of a drag, or, if it never moved, a right click where it was held.
    public func holdEnded(at p: (Int, Int)?, time: CFTimeInterval, slop: CGFloat = 40) {
        defer { holdAt = nil }
        if dragging {
            endDrag(at: p)
        } else if let start = holdAt {
            click(at: start, button: 1, time: time, slop: slop)
        }
    }

    /// The system took the touch (or the layout changed): let go, and no right click.
    public func holdCancelled() {
        holdAt = nil
        endDrag(at: nil)
    }

    // MARK: Scrolling

    /// A scroll starts at `p`: the pointer goes there first, because a Mac scrolls whatever is under its pointer. A
    /// gesture still open (a glide nobody stopped) closes before it. With phases, the gesture opens with its first
    /// whole delta (`scroll`), so a start that never scrolls sends no gesture at all.
    public func beginScroll(at p: (Int, Int)) {
        closeScroll()
        scrollAt = p
        send(InputKind.move, p)
    }

    /// The content moves by (dx, dy) picture pixels, following the finger. The Host posts scroll amounts as Mac
    /// points, unscaled (kinds 7 and 8), so they are first put in full-size pixels: at half size each pixel is two.
    public func scroll(dx: CGFloat, dy: CGFloat) { scrollBy(dx: dx, dy: dy, momentum: false) }

    /// The finger lifted: with phases, the gesture's end (`ended`, no delta). Fractions left go.
    public func endScroll() { sendScroll(scrollOut.end(momentum: false, cancelled: false)) }

    /// The system took the touch: with phases, the gesture's `cancelled`.
    public func cancelScroll() { sendScroll(scrollOut.end(momentum: false, cancelled: true)) }

    /// One frame of the glide after a flick, (dx, dy) picture pixels: with phases, the momentum's (`began` on the
    /// first, `changed` after); without, a scroll like the finger's.
    public func glide(dx: CGFloat, dy: CGFloat) { scrollBy(dx: dx, dy: dy, momentum: true) }

    /// The glide slowed to a stop: with phases, the momentum's `ended`.
    public func endGlide() { sendScroll(scrollOut.end(momentum: true, cancelled: false)) }

    /// The glide was cut short (a new touch, a release): with phases, the momentum's `cancelled`.
    public func cancelGlide() { sendScroll(scrollOut.end(momentum: true, cancelled: true)) }

    public func resetScroll() { scrollOut.resetRemainder() }

    private func scrollBy(dx: CGFloat, dy: CGFloat, momentum: Bool) {
        let k = CGFloat(fullWidth) / CGFloat(max(1, canvasWidth))
        for out in scrollOut.move(dx: dx * k, dy: dy * k, momentum: momentum, phased: sendsScrollPhases) {
            switch out {
            case let .points(sx, sy):
                let p = scrollAt ?? last ?? (0, 0)
                sink.sendInput(kind: InputKind.scrollPoints, x: p.0, y: p.1, a: sx, b: sy)
            case let .phased(scroll):
                sendScroll(scroll)
            }
        }
    }

    private func sendScroll(_ scroll: PhasedScroll?) {
        guard let scroll else { return }
        let p = scrollAt ?? last ?? (0, 0)
        sink.sendInput(kind: PhasedScroll.kind, x: p.0, y: p.1, a: scroll.a, b: scroll.b)
    }

    /// Whatever scroll gesture is open ends (the fingers' cancelled, the glide ended), as the Host ends one.
    private func closeScroll() { for scroll in scrollOut.close() { sendScroll(scroll) } }

    // MARK: Edge swipes

    /// A swipe in from the picture's top or bottom edge: the pointer goes to that edge at the finger's x, which is
    /// what shows a hidden menu bar or Dock on a Mac without touch. No button, no scroll.
    public func pointerToEdge(x: Int, top: Bool) {
        send(InputKind.move, (min(canvasWidth - 1, max(0, x)), top ? 0 : canvasHeight - 1))
    }

    // MARK: Three-finger swipes

    public enum Swipe: Sendable { case up, down, left, right }

    /// Mission Control ⌃↑, App Exposé ⌃↓, a space to the right ⌃→ (fingers moving left, the space follows them in
    /// from the right), a space to the left ⌃←.
    public nonisolated static func shortcut(for swipe: Swipe) -> TouchShortcut {
        switch swipe {
        case .up: TouchShortcut.missionControl
        case .down: TouchShortcut.appExpose
        case .left: TouchShortcut.spaceRight
        case .right: TouchShortcut.spaceLeft
        }
    }

    public func threeFingerSwipe(_ swipe: Swipe) { keys?.sendShortcut(Self.shortcut(for: swipe)) }

    /// Lets go of a held button and ends an open scroll gesture (the phone turned, the app is leaving, or the session
    /// is ending): the Mac is never left in a gesture.
    public func releaseAll() {
        holdAt = nil
        endDrag(at: nil)
        closeScroll()
        resetScroll()
    }
}

/// Click counting for taps: a tap soon after the last one, near it, with the same button, is the next click of a
/// double or triple click. From Glass Act's iPad `ClickCounter`.
public struct ClickCounter: Sendable {
    public static let interval: CFTimeInterval = 0.4
    private var last: (point: CGPoint, button: Int, time: CFTimeInterval, count: Int)?

    public init() {}

    public mutating func press(at point: CGPoint, button: Int, time: CFTimeInterval, slop: CGFloat) -> Int {
        var count = 1
        if let last, last.button == button, time - last.time < Self.interval,
           hypot(point.x - last.point.x, point.y - last.point.y) <= slop {
            count = last.count % 3 + 1
        }
        last = (point, button, time, count)
        return count
    }
}
