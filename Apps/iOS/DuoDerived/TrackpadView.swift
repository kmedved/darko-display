// Adapted from Duo Desktop app/DuoDesktop/TrackpadView.swift at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// The click buttons are adapted from the same commit's app/DuoDesktop/KeyboardView.swift (`ClickColumn`,
// `ClickButton`) and MacKeyboard.swift (`BandButton`, `ClickButtonsLayout`).
// darko-display changes: backed by `DuoDerived.TrackpadEngine`; the glide decays per 60th of a second (`ScrollGlide`),
// whatever the display's rate; a touch the system cancels lets a click button go; two pads may share an engine, and one
// can leave its fingers to a pinch (`PictureTouchpad`).
import DuoDerived
import QuartzCore
import SwiftUI
import UIKit

/// The trackpad panel: raw touches turned into `TrackpadEngine` calls. One finger moves; a tap clicks; two fingers
/// tapping right-click; two fingers moving scroll (with a short glide after lift); a tap then touch and hold, then
/// move, drags; with the Scroll button held, one finger scrolls. No drawn buttons: the whole pad clicks.
class TrackpadUIView: UIView {
    var engine: TrackpadEngine?
    private var ownsTouches: Bool { engine?.touchOwner === self }
    private static let tapMaxDuration: TimeInterval = 0.3
    private static let tapMaxTravel: CGFloat = 8

    private var touches: Set<UITouch> = []
    private var startTime: TimeInterval = 0
    private var startPoint = CGPoint.zero
    /// How far the fingers have moved since the first came down.
    private(set) var travel: CGFloat = 0
    /// The fingers down are someone else's gesture until they lift.
    private var yielded = false
    private var maxTouches = 0
    private var pendingDrag = false
    private var lastCentroid = CGPoint.zero
    private var lastTime: TimeInterval = 0
    /// When the fingers last scrolled (two moving, or one with the Scroll button held), apart from `lastTime`: the
    /// last finger's own moves after the first lifts scroll nothing, and don't count.
    private var lastScrollTime: TimeInterval = 0
    /// pt per second, smoothed (`ScrollGlide.smoothed`); the glide's as it coasts.
    private var scrollVelocity = CGPoint.zero
    private var glide: CADisplayLink?
    /// This touch scrolled with one finger while the Scroll button was held (it glides on a quick lift, as two do).
    private var buttonScrolled = false
    private lazy var feedback = UIImpactFeedbackGenerator(style: .light, view: self)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = KeyLook.uiKeyFill
        layer.cornerRadius = KeyLook.cornerRadius
        layer.cornerCurve = .continuous
        clipsToBounds = true
        isAccessibilityElement = true
        accessibilityLabel = "Trackpad"
        accessibilityHint = "Move one finger to move the pointer. Tap to click. Two fingers scroll."
        // VoiceOver passes touches straight through, so the pad works with VoiceOver on.
        accessibilityTraits = .allowsDirectInteraction
        accessibilityIdentifier = "darko.trackpad"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    private func centroid(_ set: Set<UITouch>) -> CGPoint {
        guard !set.isEmpty else { return .zero }
        var sx: CGFloat = 0, sy: CGFloat = 0
        for t in set {
            let p = t.location(in: self)
            sx += p.x
            sy += p.y
        }
        return CGPoint(x: sx / CGFloat(set.count), y: sy / CGFloat(set.count))
    }

    override func touchesBegan(_ new: Set<UITouch>, with event: UIEvent?) {
        stopGlide()
        let now = event?.timestamp ?? CACurrentMediaTime()
        if touches.isEmpty {
            if let engine, !ownsTouches {
                // Hand off before this pad begins. The old pad may still have fingers down.
                engine.onReleaseAll?()
                engine.touchOwner = self
                hookReleases()
            }
            yielded = false
            engine?.onFingerDown?(true)
            startTime = now
            startPoint = centroid(new)
            travel = 0
            maxTouches = 0
            pendingDrag = engine?.touchStartsDrag(at: now) ?? false
            engine?.resetScroll()
            scrollVelocity = .zero
            buttonScrolled = false
            feedback.prepare()
        }
        touches.formUnion(new)
        maxTouches = max(maxTouches, touches.count)
        if touches.count > 1 { pendingDrag = false }
        lastCentroid = centroid(touches)
        lastTime = now
    }

    override func touchesMoved(_ moved: Set<UITouch>, with event: UIEvent?) {
        guard let engine, ownsTouches, !yielded else { return }
        let now = event?.timestamp ?? CACurrentMediaTime()
        let c = centroid(touches)
        let dx = c.x - lastCentroid.x, dy = c.y - lastCentroid.y
        let elapsed = now - lastTime
        let dt = max(0.001, elapsed)
        lastCentroid = c
        lastTime = now
        travel += hypot(dx, dy)
        if maxTouches >= 2 {
            guard touches.count >= 2 else { return }
            engine.scroll(dx: dx, dy: dy)
            scrolled(dx, dy, elapsed: elapsed, at: now)
        } else if engine.scrollHeld {
            // The Scroll button is held: the one finger scrolls, through the same path as two fingers.
            pendingDrag = false
            buttonScrolled = true
            engine.move(dx: dx, dy: dy, dt: dt)
            scrolled(dx, dy, elapsed: elapsed, at: now)
        } else {
            if pendingDrag, !engine.dragging, travel > 2 {
                pendingDrag = false
                engine.beginDrag()
            }
            engine.move(dx: dx, dy: dy, dt: dt)
        }
    }

    /// The fingers scrolled (dx, dy) over `elapsed` seconds: the velocity smoothed rather than the last sample's (an
    /// 8 ms move at 120 Hz), and the time kept for the lift.
    private func scrolled(_ dx: CGFloat, _ dy: CGFloat, elapsed: TimeInterval, at now: TimeInterval) {
        scrollVelocity = ScrollGlide.smoothed(scrollVelocity, move: CGPoint(x: dx, y: dy), dt: elapsed)
        lastScrollTime = now
    }

    override func touchesEnded(_ ended: Set<UITouch>, with event: UIEvent?) {
        finish(ended, event: event, cancelled: false)
    }

    override func touchesCancelled(_ ended: Set<UITouch>, with event: UIEvent?) {
        finish(ended, event: event, cancelled: true)
    }

    private func finish(_ ended: Set<UITouch>, event: UIEvent?, cancelled: Bool) {
        touches.subtract(ended)
        lastCentroid = centroid(touches)
        guard touches.isEmpty, let engine, ownsTouches, !yielded else { return }
        engine.onFingerDown?(false)
        let now = event?.timestamp ?? CACurrentMediaTime()
        let isTap = !cancelled && now - startTime <= Self.tapMaxDuration && travel <= Self.tapMaxTravel
        let gliding = maxTouches >= 2 || (buttonScrolled && engine.scrollHeld)
        // The fingers' scroll gesture ends with the last lift (cancelled with the touches), before a click or a glide.
        if cancelled { engine.cancelScroll() } else { engine.endScroll() }
        if engine.dragging {
            engine.endDrag()
        } else if isTap {
            feedback.impactOccurred(at: startPoint)
            engine.tap(button: maxTouches >= 2 ? 1 : 0, at: startPoint, time: now)
        } else if gliding, !cancelled,
                  ScrollGlide.flicks(velocity: scrollVelocity, sinceLastScroll: now - lastScrollTime) {
            startGlide()
        }
        pendingDrag = false
    }

    // MARK: Glide after a scroll

    private func startGlide() {
        let link = CADisplayLink(target: self, selector: #selector(glideTick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        glide = link
    }

    /// One frame: the velocity keeps 0.93 per 60th of a second whatever the display's rate (`ScrollGlide.step`: at
    /// 120 Hz a flat 0.93 a frame was twice the friction), and the glide ends by itself under 20 pt/s.
    @objc private func glideTick(_ link: CADisplayLink) {
        guard let d = ScrollGlide.step(&scrollVelocity, dt: link.targetTimestamp - link.timestamp) else {
            link.invalidate()
            glide = nil
            engine?.endGlide()
            return
        }
        engine?.glide(dx: d.x, dy: d.y)
    }

    /// A touch, a release or the view going: the glide stops at once (its momentum cancelled).
    fileprivate func stopGlide() {
        guard let glide else { return }
        glide.invalidate()
        self.glide = nil
        if ownsTouches { engine?.cancelGlide() }
    }

    /// Stops the glide and cancels the fingers' scroll, and makes a finger still down count as neither a tap nor a
    /// drag when it lifts.
    func cancelGlideAndTouches() {
        stopGlide()
        if ownsTouches {
            engine?.cancelScroll()
            engine?.endDrag()
            if !yielded, !touches.isEmpty { engine?.onFingerDown?(false) }
        }
        pendingDrag = false
        scrollVelocity = .zero
        yielded = true
    }

    /// The fingers down turned out to be another gesture's: nothing more of them reaches the Mac.
    func yieldTouches() {
        cancelGlideAndTouches()
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        if newWindow == nil, ownsTouches {
            engine?.releaseAll()
            engine?.touchOwner = nil
        }
        super.willMove(toWindow: newWindow)
    }

    /// Connects the engine's releases to this view's glide.
    func attach(_ engine: TrackpadEngine) {
        guard self.engine !== engine else { return }
        if ownsTouches {
            self.engine?.releaseAll()
            self.engine?.touchOwner = nil
        }
        self.engine = engine
    }

    private func hookReleases() {
        engine?.onReleaseAll = { [weak self] in self?.cancelGlideAndTouches() }
        engine?.onScrollReleased = { [weak self] in self?.stopGlide() }
    }
}

/// The trackpad surface for SwiftUI: one large flat key, the keys' fill and corner, like the system keyboard's space
/// bar. Accessibility identifier `darko.trackpad` (on the UIKit view, where tests find it).
struct TrackpadView: UIViewRepresentable {
    let engine: TrackpadEngine

    func makeUIView(context: Context) -> TrackpadUIView {
        let v = TrackpadUIView()
        v.attach(engine)
        return v
    }

    func updateUIView(_ v: TrackpadUIView, context: Context) { v.attach(engine) }

    static func dismantleUIView(_ v: TrackpadUIView, coordinator: ()) {
        v.cancelGlideAndTouches()
    }
}

// MARK: - Click buttons

/// One of the click column's three buttons.
enum BandButton: CaseIterable, Sendable {
    case left, right, scroll

    var title: String {
        switch self {
        case .left: "Left click"
        case .right: "Right click"
        case .scroll: "Scroll"
        }
    }

    var hint: String {
        switch self {
        case .left: "The Mac's left button. Hold it and move on the trackpad to drag."
        case .right: "The Mac's right button."
        case .scroll: "Hold it and move one finger on the trackpad to scroll."
        }
    }

    var identifier: String {
        switch self {
        case .left: "darko.click.left"
        case .right: "darko.click.right"
        case .scroll: "darko.click.scroll"
        }
    }

    var symbol: String {
        switch self {
        case .left: "cursorarrow.click"
        case .right: "contextualmenu.and.cursorarrow"
        case .scroll: "arrow.up.and.down"
        }
    }

    /// The Mac's mouse button number for the two click buttons; nil for Scroll.
    var mouseButton: Int? {
        switch self {
        case .left: 0
        case .right: 1
        case .scroll: nil
        }
    }
}

/// The click buttons at the deck's outer edge, under the thumb, top to bottom: Right click, Scroll, then Left click
/// twice as tall (Duo's `ClickButtonsLayout.stack`). Every button is at least 44 × 44 pt.
struct ClickColumn: View {
    let pad: TrackpadEngine
    var gap: CGFloat = KeyLook.gap

    /// The column's least height: three 44 pt buttons and the gaps between them.
    static func minHeight(gap: CGFloat = KeyLook.gap) -> CGFloat { 3 * KeyLook.minTouch + 2 * gap }

    /// The three buttons' heights in `height` points: 1 : 1 : 2, none under 44.
    static func heights(in height: CGFloat, gap: CGFloat = KeyLook.gap) -> (right: CGFloat, scroll: CGFloat,
                                                                             left: CGFloat) {
        let room = max(0, height - 2 * gap)
        let unit = max(KeyLook.minTouch, (room / 4).rounded(.down))
        return (unit, unit, max(KeyLook.minTouch, room - 2 * unit))
    }

    var body: some View {
        GeometryReader { proxy in
            let h = Self.heights(in: proxy.size.height, gap: gap)
            VStack(spacing: gap) {
                ClickButton(pad: pad, button: .right).frame(height: h.right)
                ClickButton(pad: pad, button: .scroll).frame(height: h.scroll)
                ClickButton(pad: pad, button: .left).frame(height: h.left)
            }
            .frame(width: proxy.size.width)
        }
        .frame(minWidth: KeyLook.minTouch, minHeight: Self.minHeight(gap: gap))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("darko.clickColumn")
    }
}

/// A click button. Left and Right click: the Mac's mouse button down while the finger is down, up when it lifts, at
/// the pointer, so holding Left click while the other hand moves on the trackpad drags. Scroll: while it is held, one
/// finger on the trackpad scrolls the Mac instead of moving the pointer; alone it does nothing.
struct ClickButton: View {
    let pad: TrackpadEngine
    let button: BandButton
    /// A finger is on the button (reset by SwiftUI when the touch ends or is cancelled: `onEnded` never comes then).
    @GestureState private var touching = false
    /// The button is down on the Mac (or Scroll is held).
    @State private var pressed = false

    var body: some View {
        KeyFace(content: .symbol(button.symbol), pressed: pressed)
            .frame(minWidth: KeyLook.minTouch, minHeight: KeyLook.minTouch)
            .gesture(DragGesture(minimumDistance: 0).updating($touching) { _, state, _ in state = true })
            .onChange(of: touching) { _, now in
                if now, !pressed { down() } else if !now, pressed { up() }
            }
            .sensoryFeedback(.impact(weight: .light), trigger: pressed) { _, new in new }
            .onDisappear { if pressed { up() } }
            .accessibilityElement()
            .accessibilityLabel(button.title)
            .accessibilityHint(button.hint)
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier(button.identifier)
            .accessibilityAction {
                // A click from VoiceOver; Scroll alone does nothing, so its action is empty.
                guard let b = button.mouseButton else { return }
                pad.pressButton(b, time: ProcessInfo.processInfo.systemUptime)
                pad.releaseButton(b)
            }
    }

    private func down() {
        pressed = true
        if let b = button.mouseButton {
            pad.pressButton(b, time: ProcessInfo.processInfo.systemUptime)
        } else {
            pad.pressScroll()
        }
    }

    private func up() {
        pressed = false
        if let b = button.mouseButton { pad.releaseButton(b) } else { pad.releaseScroll() }
    }
}
