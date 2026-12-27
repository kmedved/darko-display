// Adapted from Duo Desktop app/DuoDesktop/Trackpad.swift at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes: `@MainActor` for Swift 6 (Duo documents it as "Main thread"); public API; the Host's
// pointer is followed whenever the pad is idle (Duo stops at the first touch), and `adopt` takes the pointer from a
// touch or pointer on the picture; `modifierHold` keeps the latched
// modifiers down from a press to its release, so a drag's moves and its up carry them too; scrolls carry their
// gesture's phases (`ScrollSender`).
import CoreGraphics
import Foundation

/// The trackpad's behaviour, apart from any view. It keeps its own pointer in canvas pixels and sends absolute INPUT
/// moves to it.
@MainActor
public final class TrackpadEngine: ScrollSender {
    /// Gain (Mac pixels per pad point) from 2 at slow speed to 6 at `fastSpeed` and above, smoothly.
    public static let slowGain = 2.0
    public static let fastGain = 6.0
    public static let fastSpeed = 1000.0 // pt/s
    /// Taps this close in time and distance (pad points) are one double or triple click.
    public static let multiClickInterval: TimeInterval = 0.35
    public static let multiClickSlop = 10.0

    /// Wraps clicks so latched keyboard modifiers apply (Command-click).
    public var modifierWrap: (() -> Void) -> Void = { $0() }
    /// Holds the latched keyboard modifiers down from a button's press until every button this pad pressed is up
    /// again, so each event of a modifier-drag carries them, as on a Mac whose modifier key stays down: ⌥-drag to
    /// copy, ⇧-drag to extend a selection, ⌘-drag. Called right before the button goes down (a click button's press,
    /// a tap-and-hold drag's start), it presses them and returns what lifts them, which the pad calls once, right
    /// after the last up (held-back ups after a screen switch included; `releaseAll` too). Set by the session (the
    /// keyboard). Nil: `modifierWrap` around the press alone, and the modifiers lift before the drag moves.
    public var modifierHold: (() -> () -> Void)?
    /// What lifts the modifiers `modifierHold` pressed for the press under way.
    private var heldModifiersRelease: (() -> Void)?
    /// The pointer moved here (canvas px): the view draws it at once, ahead of the Host's report.
    public var onPointer: ((Int, Int) -> Void)?

    public private(set) var canvasWidth = 1920
    public private(set) var canvasHeight = 1080
    /// The session's full picture width (the size before any shrink on a slow link). The gain is tuned for the full
    /// picture: on a shrunk one it is scaled by width ÷ full width, so the pointer crosses the Mac at the same speed
    /// whatever size is sent.
    public private(set) var fullWidth = 1920
    public private(set) var x = 960.0
    public private(set) var y = 540.0
    public private(set) var dragging = false
    private var lastTap: (point: CGPoint, time: TimeInterval, count: Int, button: Int)?
    /// The click buttons held down (0 left, 1 right), and the last press, for counting double clicks.
    public private(set) var heldButtons: Set<Int> = []
    private var lastPress: (time: TimeInterval, count: Int, button: Int, x: Int, y: Int)?

    public override init(sink: any InputSink) { super.init(sink: sink) }

    override var scrollPoint: (Int, Int) { pixel }

    public var pixel: (Int, Int) { (Int(x.rounded(.down)), Int(y.rounded(.down))) }

    public func setCanvas(width: Int, height: Int, fullWidth full: Int? = nil) {
        guard width > 0, height > 0 else { return }
        fullWidth = max(width, full ?? width)
        if canvasWidth > 0, width != canvasWidth || height != canvasHeight {
            x = x / Double(canvasWidth) * Double(width)
            y = y / Double(canvasHeight) * Double(height)
        }
        canvasWidth = width
        canvasHeight = height
        clamp()
    }

    /// Where the Mac's own pointer moved, after the canvas filters echoes. A drag or a held button leads, and during
    /// a screen switch `switchEnded` places it.
    public func hostPointer(x hx: Int, y hy: Int) {
        guard !dragging, heldButtons.isEmpty, !switching else { return }
        x = Double(hx)
        y = Double(hy)
        clamp()
    }

    // MARK: Crossing an edge

    /// The pointer was pushed to canvas (x, y), outside the picture: true when the session starts a switch to the
    /// screen there (false: a wall, the pointer stops at the edge as before).
    public var onPushPastEdge: ((Double, Double, Int, Int) -> Bool)?
    /// A finger went down on the pad (true) or the last one lifted (false).
    public var onFingerDown: ((Bool) -> Void)?
    /// The surface whose touches and glide this engine is following.
    public weak var touchOwner: AnyObject?
    /// A switch from an edge crossing is under way: moves are held back.
    public private(set) var switching = false
    /// Button ups that came during the switch: sent once, at the pointer the Host confirmed.
    public private(set) var pendingUps: [(button: Int, count: Int)] = []

    /// The switch is over. `at`: the pointer the Host placed, in the new picture (`width` x `height` pixels); nil
    /// when it failed or got no answer (the pointer stays where it was). Held-back button ups go now, once.
    public func switchEnded(at point: (x: Int, y: Int, width: Int, height: Int)?) {
        guard switching else { return }
        switching = false
        if let point, point.width > 0, point.height > 0 {
            canvasWidth = point.width
            canvasHeight = point.height
            x = Double(point.x)
            y = Double(point.y)
            clamp()
        }
        let ups = pendingUps
        pendingUps = []
        let p = pixel
        for up in ups { sink.sendInput(kind: InputKind.buttonUp, x: p.0, y: p.1, a: up.count, b: up.button) }
        liftHeldModifiersIfIdle()
    }

    /// The pointer was put here another way (a touch on the picture, a pointer's hover or click), canvas pixels: the
    /// pad carries on from it, used before or not. Nothing is sent, and no pad gesture runs across the jump: the last
    /// tap no longer counts toward a double click or a tap-and-hold drag.
    public func adopt(x px: CGFloat, y py: CGFloat) {
        guard px.isFinite, py.isFinite else { return }
        x = Double(px)
        y = Double(py)
        clamp()
        lastTap = nil
    }

    public func adopt(x px: Int, y py: Int) { adopt(x: CGFloat(px), y: CGFloat(py)) }

    public static func gain(speed: Double) -> Double {
        let t = min(1, max(0, speed / fastSpeed))
        let s = t * t * (3 - 2 * t) // smoothstep
        return slowGain + (fastGain - slowGain) * s
    }

    /// One finger moved by (dx, dy) pad points over `dt` seconds: the pointer moves, or, while the Scroll button
    /// is held, the Mac scrolls at the pointer exactly as a two-finger scroll does.
    public func move(dx: Double, dy: Double, dt: Double) {
        if scrollHeld { return scroll(dx: dx, dy: dy) }
        // Moves pause while the Mac switches screens after an edge crossing.
        if switching { return }
        let speed = dt > 0 ? hypot(dx, dy) / dt : 0
        let g = Self.gain(speed: speed) * Double(canvasWidth) / Double(max(1, fullWidth))
        let nextX = x + dx * g, nextY = y + dy * g
        let boundedX = min(Double(canvasWidth - 1), max(0, nextX))
        let boundedY = min(Double(canvasHeight - 1), max(0, nextY))
        // Pushed past an edge: if the Mac has a screen there, the session starts the switch and the Host puts the
        // pointer on it (a drag if a button is held); nothing more is sent until `switchEnded`.
        if (nextX != boundedX || nextY != boundedY),
           onPushPastEdge?(nextX, nextY, canvasWidth, canvasHeight) == true {
            switching = true
            (x, y) = (boundedX, boundedY)
            return
        }
        let p = (Int(boundedX.rounded(.down)), Int(boundedY.rounded(.down)))
        guard send(InputKind.move, p) else { return }
        (x, y) = (boundedX, boundedY)
    }

    /// Only an input the Mac can act on leads the picture's pointer.
    @discardableResult
    private func send(_ kind: UInt8, _ p: (Int, Int), a: Int = 0, b: Int = 0) -> Bool {
        guard sink.sendInputIfAccepted(kind: kind, x: p.0, y: p.1, a: a, b: b) else { return false }
        onPointer?(p.0, p.1)
        return true
    }

    /// A tap: button 0 (one finger) or 1 (two fingers), at `padPoint` for click counting.
    public func tap(button: Int, at padPoint: CGPoint, time: TimeInterval) {
        var count = 1
        if let last = lastTap, last.button == button, time - last.time <= Self.multiClickInterval,
           hypot(padPoint.x - last.point.x, padPoint.y - last.point.y) <= Self.multiClickSlop {
            count = last.count % 3 + 1
        }
        lastTap = (padPoint, time, count, button)
        let p = pixel
        let click = {
            self.send(InputKind.move, p)
            self.send(InputKind.buttonDown, p, a: count, b: button)
            self.send(InputKind.buttonUp, p, a: count, b: button)
        }
        // Modifiers already held for a press under way (`modifierHold`) apply as they are.
        if heldModifiersRelease != nil { click() } else { modifierWrap(click) }
    }

    /// Whether a touch landing at `time` follows a tap closely enough to start a drag (tap, then touch and hold).
    public func touchStartsDrag(at time: TimeInterval) -> Bool {
        guard let last = lastTap, last.button == 0 else { return false }
        return time - last.time <= Self.multiClickInterval
    }

    /// Tap and hold: the Mac's left button goes down here, with the latched modifiers held until the drag's up
    /// (`modifierHold`), so every move of the drag carries them.
    public func beginDrag() {
        guard !dragging else { return }
        dragging = true
        lastTap = nil
        // The Left click button already holds the Mac's button down: nothing more to press.
        guard !heldButtons.contains(0) else { return }
        let p = pixel
        pressWithModifiers { send(InputKind.buttonDown, p, a: 1, b: 0) }
    }

    public func endDrag() {
        guard dragging else { return }
        dragging = false
        guard !heldButtons.contains(0) else { return }
        if switching { return pendingUps.append((0, 1)) }
        let p = pixel
        send(InputKind.buttonUp, p, a: 1, b: 0)
        liftHeldModifiersIfIdle()
    }

    /// A button goes down with the latched modifiers: held from here until every button this pad pressed is up
    /// (`modifierHold`; pressed once, whatever goes down meanwhile), or wrapped around this press alone.
    private func pressWithModifiers(_ press: () -> Void) {
        guard let modifierHold else { return modifierWrap(press) }
        if heldModifiersRelease == nil { heldModifiersRelease = modifierHold() }
        press()
    }

    /// Nothing this pad pressed is down any more (no click button, no drag, no up held back by a screen switch): the
    /// modifiers held since the press go up, after the last up.
    private func liftHeldModifiersIfIdle() {
        guard heldButtons.isEmpty, !dragging, pendingUps.isEmpty, let lift = heldModifiersRelease else { return }
        heldModifiersRelease = nil
        lift()
    }

    // MARK: Click buttons

    /// Presses closer together than this, with the pointer still, count as a double (or triple) click. The Host
    /// posts the count the phone sends, so the phone does the counting; 0.5 s is the Mac's default double-click speed.
    public static let buttonMultiClickInterval: TimeInterval = 0.5
    /// How far (Mac pixels) the pointer may move between presses of one double click.
    public static let buttonMultiClickSlop = 4

    /// A click button went down: the Mac's button goes down at the pointer, and stays down until `releaseButton`,
    /// so moving on the trackpad meanwhile drags. Held keyboard modifiers apply as to a trackpad click.
    public func pressButton(_ button: Int, time: TimeInterval) {
        guard !heldButtons.contains(button) else { return }
        heldButtons.insert(button)
        let p = pixel
        var count = 1
        if let last = lastPress, last.button == button, time - last.time <= Self.buttonMultiClickInterval,
           abs(p.0 - last.x) <= Self.buttonMultiClickSlop, abs(p.1 - last.y) <= Self.buttonMultiClickSlop {
            count = last.count % 3 + 1
        }
        lastPress = (time, count, button, p.0, p.1)
        // A trackpad drag already holds the left button down.
        if button == 0 && dragging { return }
        pressWithModifiers {
            send(InputKind.move, p)
            send(InputKind.buttonDown, p, a: count, b: button)
        }
    }

    /// The click button came up: the Mac's button goes up where the pointer is now (then the modifiers held since
    /// the press, if nothing else is down).
    public func releaseButton(_ button: Int) {
        guard heldButtons.remove(button) != nil else { return }
        if button == 0 && dragging { return }
        if switching { return pendingUps.append((button, lastPress?.count ?? 1)) }
        let p = pixel
        send(InputKind.buttonUp, p, a: lastPress?.count ?? 1, b: button)
        liftHeldModifiersIfIdle()
    }

    // MARK: Scroll button

    /// The Scroll button is latched: one finger on the trackpad scrolls instead of moving the pointer.
    public private(set) var scrollHeld = false
    /// The Scroll button came up: the view stops a glide at once.
    public var onScrollReleased: (() -> Void)?

    /// The Scroll button went down. Nothing is sent: a press alone does nothing on the Mac.
    public func pressScroll() {
        scrollHeld = true
    }

    /// The Scroll button came up: one finger moves the pointer again from the next movement on. Its scroll ends
    /// (with phases, `ended`), and a glide stops (the view's, through `onScrollReleased`; `cancelled`).
    public func releaseScroll() {
        guard scrollHeld else { return }
        scrollHeld = false
        endScroll()
        onScrollReleased?()
        cancelGlide()
    }

    /// The view's scroll glide stops here.
    public var onReleaseAll: (() -> Void)?

    /// Lifts a held button, stops any glide and ends an open scroll gesture (the view is hiding, the layout changed,
    /// the app is leaving the foreground, or the session is ending): the Mac is never left in a gesture.
    public func releaseAll() {
        onReleaseAll?()
        closeScroll()
        for b in heldButtons.sorted() { releaseButton(b) }
        releaseScroll()
        endDrag()
        resetScroll()
        // A disconnect or a failed switch: nothing waits for the Host's answer; held ups go where the pointer is.
        switchEnded(at: nil)
        // Nothing stays held: the modifiers go up last, whatever is left.
        if let lift = heldModifiersRelease {
            heldModifiersRelease = nil
            lift()
        }
    }

    private func clamp() {
        x = min(Double(canvasWidth - 1), max(0, x))
        y = min(Double(canvasHeight - 1), max(0, y))
    }
}
