// Adapted from Glass Act Apps/iPad/CanvasView.swift at v26.12.0 (379f50f). MIT, Copyright (c) 2026 Brian Lopez.
// darko-display changes: the picture's frame comes from a `DarkoCore.PresentationMode`; touch goes through
// `DuoDerived.DirectTouchEngine`, or works a trackpad as large as the picture (`PictureTouchpad`), and all input goes
// through the session's `InputGate`; Picture in Picture is fed from the frames this view presents, or from a pump of its
// own in the background.
import AVFoundation
import DarkoCore
import DuoDerived
import GlassActCore
import GlassActSession
import GlassActTransport
import IOSurface
import UIKit

/// The present path, and the picture's touch, pointer and keyboard input. Each display-link tick, and a change to a
/// still picture (`PresentIdle`), starts at most one present on the engine's queue (`SurfacePresenter`, through
/// `PresentLoop`); the main thread only flips the content layer when it lands.
final class CanvasView: UIView, UIGestureRecognizerDelegate {
    private let controller: ViewerController
    /// Where input goes: the session's gate (closed while locked, away or rejoining).
    private let sink: any InputSink
    let touch: DirectTouchEngine
    private var grid: TileGrid
    /// Blit state, engine-queue confined; replaced (never mutated) on main.
    private var presenter: SurfacePresenter
    /// One present at a time; a present for a replaced presenter, or after `stopPresenting`, lands nowhere.
    private var presents = PresentLoop()
    private var link: CADisplayLink?
    private var idle = PresentIdle() {
        didSet {
            guard idle.resting != oldValue.resting else { return }
            link?.preferredFrameRateRange = idle.resting ? PresentIdle.restingRate : Self.liveRate
        }
    }
    private static let liveRate = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)

    private let contentLayer = CALayer()
    private let cursorLayer = CALayer()

    /// Picture in Picture's layer (AVKit's content source), below the picture with the same frame.
    let pipLayer = AVSampleBufferDisplayLayer()
    /// The engine queue's side of Picture in Picture: the presenter shared with the pump, the feeder, the last surface.
    private let pipBox: PiPQueueBox
    private var feeder: PiPFrameFeeder?
    private var teeing = false
    private var pump: DispatchSourceTimer?
    private var pumpFPS = 0
    private var pipSprites = PiPCursorSprites()
    /// The window scene the canvas is in changed (Picture in Picture watches its own scene).
    var onWindowSceneChanged: ((UIWindowScene?) -> Void)?
    private weak var lastWindowScene: UIWindowScene?

    /// How the picture is laid out (the session's presentation model sets it).
    var presentation: PresentationMode = .fit(zoom: 1, pan: .zero) {
        didSet {
            guard presentation != oldValue else { return }
            if case .fit = presentation {} else { zoom = 1; pan = .zero }
            relayout()
        }
    }
    /// Canvas pixels per Mac point, for the cover's 1:1 picture.
    var canvasPxPerMacPt: CGFloat = 2 { didSet { if canvasPxPerMacPt != oldValue { relayout() } } }
    /// The cover's measured areas (display points), for Vertical's clamp.
    var coverTouchable: CGRect = .zero
    var coverKeyboardTop: CGFloat?
    /// The cover picture moved (a finger in Vertical, two in Free): the new Mac point at the display's top-left.
    var onCoverOriginChanged: ((CGPoint) -> Void)?
    /// A band (view points) that takes no touches: the book pose's fold.
    var deadBand: CGRect? { didSet { touchpadView?.deadBand = deadBand } }
    /// Fingers on the picture work this trackpad instead of touching the Mac's screen (Whole-Screen Touchpad): one moves
    /// the pointer, two scroll, a tap clicks. A pinch still zooms the fitted picture; a mouse or trackpad over the picture
    /// is as ever.
    var touchpad: TrackpadEngine? {
        didSet {
            guard touchpad !== oldValue else { return }
            // Nothing held goes from one way of touching to the other.
            releaseHeldInput()
            oldValue?.releaseAll()
            touchpadView?.removeFromSuperview()
            touchpadView = touchpad.map { engine in
                let pad = PictureTouchpad(frame: bounds)
                pad.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                pad.deadBand = deadBand
                pad.onTouch = { [weak self] in self?.claimKeyboardFocus() }
                pad.attach(engine)
                insertSubview(pad, belowSubview: keyboard)
                return pad
            }
            for recognizer in touchRecognizers { recognizer.isEnabled = touchpad == nil }
            // Its fingers are the pad's too until they turn out to pinch (`pinched`).
            pinch.cancelsTouchesInView = touchpad == nil
        }
    }
    private var touchpadView: PictureTouchpad?
    /// Hidden until the first exact keyframe (Strict Lossless on a stock host).
    var hidesPicture = false {
        didSet {
            contentLayer.opacity = hidesPicture ? 0 : 1
            pipLayer.opacity = hidesPicture ? 0 : 1
            updatePiPFeedAllowed()
        }
    }
    /// The view's size settled (rotation, a posture, Split View, Stage Manager).
    var onSizeSettled: ((CGSize) -> Void)?
    /// A tap on the picture (the session hides its chrome / takes keyboard focus).
    var onTouchedPicture: (() -> Void)?
    /// The host reported its pointer (CURSOR_POS), in canvas pixels: the trackpad deck starts from there.
    var onHostCursor: ((Int, Int) -> Void)?
    /// The picture's touch (a tap, a drag, an edge swipe) or a pointer's hover or click over it put the Mac's pointer
    /// here, in canvas pixels: the trackpad deck carries on from it (`TrackpadEngine.adopt`).
    var onPointerPlaced: ((Int, Int) -> Void)?
    /// The on-screen keyboard went down without being asked to here (the KeyBar's Hide Keyboard).
    var onSoftwareKeyboardHidden: (() -> Void)?
    /// The software keyboard's keys (code, down, flags), through the window's `MacKeyboardEngine` (its latches). Nil:
    /// straight to the Mac.
    var onSoftwareKey: ((UInt16, Bool, UInt32) -> Void)?
    /// The view's screen: its maximum refresh rate (Hz), for the sound's timing.
    var onDisplayRefresh: ((Double) -> Void)?
    /// The Mac's full display width (HOST_DISPLAY), canvas pixels; nil: the canvas's own.
    var fullWidth: Int? {
        didSet {
            guard fullWidth != oldValue else { return }
            touch.setCanvas(width: grid.width, height: grid.height, fullWidth: fullWidth)
            relayout()
        }
    }
    /// A screen switch's slide waiting for the new screen's first picture: direction and when it was asked for.
    private var pendingSlide: (dx: Int, dy: Int, at: CFTimeInterval)?

    /// The fitted picture was magnified here, or is whole again.
    var onZoomChanged: ((Bool) -> Void)?
    /// Local zoom (1 = fit) and the zoomed picture's offset from centred, in view points (`.fit` only).
    private var zoom: CGFloat = 1 {
        didSet { if (zoom > 1) != (oldValue > 1) { onZoomChanged?(zoom > 1) } }
    }
    private var pan = CGPoint.zero
    /// How much of the view's bottom the on-screen keyboard covers, and how far the picture is lifted so the pointer
    /// stays above it.
    private var keyboardInset: CGFloat = 0
    private var keyboardLift: CGFloat = 0
    private static let maxZoom: CGFloat = 6
    private static let buttonZoom: CGFloat = 2

    /// The pointer as this device last put it (canvas px): drawn at once, ahead of the host's report a round trip
    /// later.
    private var localCursor: (x: Int, y: Int)?
    private var hostCursor = (x: 0, y: 0)
    /// Tells the Host's own pointer moves from this device's coming back a round trip later.
    private var ownership = CursorOwnership()
    /// A mouse or trackpad pointer left the picture: the Mac's, parked where it last was, isn't drawn until something
    /// moves it.
    private var pointerParked = false

    private var clicks = ClickCounter()
    private var heldKeys: [Int: UInt16] = [:] // HID usage → key code sent down
    private var lastSettledSize = CGSize.zero
    private var pendingSize: CGSize?
    private var settleWork: DispatchWorkItem?
    private enum Focus { case canvas, keyboard }
    private var focusToRestore: Focus? = .canvas

    let keyboard = KeyboardProxy()

    init(controller: ViewerController, grid: TileGrid, sink: any InputSink, touch: DirectTouchEngine) {
        self.controller = controller
        self.sink = sink
        self.touch = touch
        self.grid = grid
        // The surfaces made during the handshake when they're for this grid. Asking also lets go of a set made for
        // another size.
        presenter = SurfacePresenter(grid: grid, reusing: controller.takePreparedSurfaces(for: grid))
        pipBox = PiPQueueBox(presenter: presenter, generation: 0)
        super.init(frame: .zero)
        backgroundColor = .black
        clipsToBounds = true
        isMultipleTouchEnabled = true
        accessibilityIdentifier = "darko.picture"
        isAccessibilityElement = true
        accessibilityLabel = "Mac screen"
        contentLayer.magnificationFilter = .linear
        contentLayer.minificationFilter = .trilinear
        contentLayer.contentsGravity = .resize
        contentLayer.actions = Self.noActions
        pipLayer.videoGravity = .resize
        pipLayer.actions = Self.noActions
        layer.addSublayer(pipLayer)
        layer.addSublayer(contentLayer)
        cursorLayer.isHidden = true
        cursorLayer.magnificationFilter = .nearest
        cursorLayer.actions = ["position": NSNull(), "bounds": NSNull(), "hidden": NSNull(), "contents": NSNull()]
        contentLayer.addSublayer(cursorLayer)
        touch.setCanvas(width: grid.width, height: grid.height)
        touch.onPointer = { [weak self] x, y in self?.pointerPlaced(x: x, y: y) }
        controller.onCursorUpdate = { [weak self] in
            guard let self else { return }
            self.hostCursorReported(x: self.controller.cursorX, y: self.controller.cursorY,
                                    visible: self.controller.cursorVisible)
        }
        keyboard.onKey = { [weak self] code, down, flags in
            guard let self else { return }
            if let route = self.onSoftwareKey {
                route(code, down, flags)
            } else {
                self.sendKey(code, down: down, flags: flags)
            }
        }
        keyboard.onPresses = { [weak self] presses, down in self?.handle(presses, down: down) ?? false }
        addSubview(keyboard)
        installGestures()
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardFrameChanged(_:)),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardFrameChanged(_:)),
                                               name: UIResponder.keyboardWillHideNotification, object: nil)
        addInteraction(UIPointerInteraction(delegate: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    private static let noActions: [String: any CAAction] = [
        "contents": NSNull(), "frame": NSNull(), "position": NSNull(), "bounds": NSNull(), "transform": NSNull(),
        "opacity": NSNull(),
    ]

    // MARK: - Presenting

    /// In-session resize: a new presenter for the new grid. A present still running for the old one (a GPU
    /// pass: it holds its presenter until it completes) lands, freeing the next, but reaches neither the layer nor
    /// Picture in Picture.
    func reconfigure(grid newGrid: TileGrid) {
        stopGlide()
        ownership.rescale(from: (grid.width, grid.height), to: (newGrid.width, newGrid.height))
        hostCursor = (hostCursor.x * newGrid.width / grid.width, hostCursor.y * newGrid.height / grid.height)
        if let localCursor {
            self.localCursor = (localCursor.x * newGrid.width / grid.width, localCursor.y * newGrid.height / grid.height)
        }
        grid = newGrid
        presenter = SurfacePresenter(grid: newGrid, reusing: controller.takePreparedSurfaces(for: newGrid))
        presents.supersede()
        let box = pipBox, newPresenter = presenter, generation = presents.generation
        controller.queue.async {
            box.presenter = newPresenter
            box.generation = generation
            box.lastSurface = nil
            box.feeder?.reset()
        }
        touch.setCanvas(width: newGrid.width, height: newGrid.height, fullWidth: fullWidth)
        relayout()
    }

    func startPresenting() {
        guard link == nil else { return }
        idle = PresentIdle()
        let link = CADisplayLink(target: self, selector: #selector(displayTick))
        link.preferredFrameRateRange = Self.liveRate
        link.add(to: .main, forMode: .common)
        link.isPaused = paused || pump != nil
        self.link = link
        controller.onPresentPending { [weak self] in self?.pictureChanged() }
    }

    /// The canvas is going (after Picture in Picture let go of it): no more presents, and one still
    /// running (a GPU pass) lands nowhere — not on the layer, not in Picture in Picture's feeder.
    func stopPresenting() {
        settleWork?.cancel()
        stopGlide()
        link?.invalidate()
        link = nil
        setPiPPump(false, fps: 0)
        presents.supersede()
        let box = pipBox, generation = presents.generation
        controller.queue.async { box.generation = generation }
    }

    /// The app lock is up: no new frames reach the screen (and no blits run) until it opens. The link also rests while
    /// Picture in Picture's pump blits.
    var paused = false {
        didSet {
            link?.isPaused = paused || pump != nil
            updatePiPFeedAllowed()
        }
    }

    @objc private func displayTick() {
        let engine = controller.engine
        if idle.tick(busy: presents.inFlight || presenter.wantsBlit(from: engine)) { engine.armPresentPending() }
        present()
        if teeing, !paused, !hidesPicture, !presents.inFlight, let feeder,
           feeder.needsStillFrame, !feeder.isRefusing {
            let box = pipBox
            controller.queue.async { box.teeStillFrame() }
        }
    }

    /// The engine changed a still picture: present it now, not at the next tick. Not in the background, where the
    /// link is silent too: a GPU pass there fails, and the session would composite on the CPU from then on.
    private func pictureChanged() {
        if idle.wake(), UIApplication.shared.applicationState != .background { present() }
    }

    private func present() {
        let engine = controller.engine
        // Nothing new and nothing owed: no queue hop at all while the picture is idle. Never while the
        // pump blits (the link is paused): one presenter, one drain of its dirty tiles at a time. One present at a
        // time: with the GPU composite the next waits for the last one's pass to land.
        guard link?.isPaused == false, !presents.inFlight, presenter.wantsBlit(from: engine),
              let generation = presents.begin() else { return }
        let presenter = self.presenter
        let controller = self.controller
        let box = pipBox
        controller.queue.async { [weak self] in
            // The frame reaches Picture in Picture's tee on this queue as it lands — in this turn without the GPU
            // composite, when its pass completes with it — before main hears of it, so in the layer's order.
            box.linkPresentStarted()
            PresentLoop.run(presenter, engine: engine, controller: controller, queued: { frame in
                box.landed(frame?.surface, generation: generation)
            }, landed: { frame, first in
                self?.blitLanded(frame, generation: generation, first: first)
            })
        }
    }

    /// Main thread: flip to a finished surface. `first`: the session's first-picture milestones, if this frame may be
    /// it (logged once, as the first such frame reaches the layer).
    private func blitLanded(_ frame: SurfacePresenter.Frame?, generation: Int, first: SessionMilestones?) {
        guard presents.land(generation: generation), let frame else { return }
        if let slide = pendingSlide {
            pendingSlide = nil
            if CACurrentMediaTime() - slide.at < Self.slideWindow { addSlide(dx: slide.dx, dy: slide.dy) }
        }
        contentLayer.contents = frame.surface
        if let first { controller.landFirstPicture(first, presentedUS: MonotonicClock.nowUS) }
        let flippedUS = SurfacePresenter.uptimeUS()
        controller.recordPresent(blitUS: frame.blitUS,
                                 flipDelayUS: flippedUS > frame.completedUptimeUS ? flippedUS - frame.completedUptimeUS : 0,
                                 gpuUS: frame.gpuUS)
        if !frame.captureTimestampsUS.isEmpty {
            controller.recordGlassToGlass(captureTimestampsUS: frame.captureTimestampsUS, presentedUS: MonotonicClock.nowUS)
        }
    }

    // MARK: - Picture in Picture

    /// Tee each landed frame's surface into the feeder (offered, the display link running). Set on the engine's queue,
    /// where the frames land: a present sent after this is teed (or not) as it says, and one landing after it too.
    func setPiPTee(_ on: Bool) {
        guard on != teeing else { return }
        teeing = on
        let box = pipBox
        controller.queue.async { box.tee = on }
    }

    /// Blit on a timer of the feeder's own, on the engine's queue, with the display link's presenter (its
    /// `drainDirtyTiles` consumes what it reads, so there is one presenter). Stopping hands the last frame back to
    /// the picture, so it is current when the app comes back.
    func setPiPPump(_ on: Bool, fps: Int) {
        if on, fps > 0 {
            guard pump == nil || pumpFPS != fps else { return }
            pump?.cancel()
            let box = pipBox, engine = controller.engine
            // Build the timer inside `nonisolated` `PiPQueueBox` so Swift 6 never attaches `@MainActor` executor
            // isolation to the `DispatchSource` handler running on `controller.queue`.
            let timer = box.makePumpTimer(queue: controller.queue, fps: fps, engine: engine,
                                          presented: PiPQueueBox.glassToGlassForwarder(to: controller))
            controller.queue.async { box.pumpStarted() }
            timer.resume()
            pump = timer
            pumpFPS = fps
            link?.isPaused = true
        } else if let timer = pump {
            timer.cancel()
            pump = nil
            pumpFPS = 0
            link?.isPaused = paused
            let box = pipBox
            controller.queue.async { [weak self] in
                guard let last = box.pumpStopped() else { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.pumpLanded(last.surface, generation: last.generation) }
                }
            }
        }
    }

    private func pumpLanded(_ surface: IOSurface, generation: Int) {
        guard generation == presents.generation, !presents.inFlight else { return }
        contentLayer.contents = surface
    }

    /// Nothing is fed while the app lock pauses the picture or it is hidden (Strict Lossless's first keyframe).
    private func updatePiPFeedAllowed() {
        let box = pipBox, allowed = !paused && !hidesPicture
        controller.queue.async { box.feedAllowed = allowed }
    }

    // MARK: - Geometry

    private var screenScale: CGFloat { window?.screen.scale ?? traitCollection.displayScale }

    /// The pointer the picture follows: whichever side last moved it.
    private var pointer: (x: Int, y: Int) {
        if ownership.owner == .local, let localCursor { return localCursor }
        return hostCursor
    }

    /// The Mac screen in Mac points (the cover's 1:1 picture).
    private var macSize: CGSize {
        CoverWindow.macSize(gridWidth: grid.width, gridHeight: grid.height, fullWidth: fullWidth,
                            canvasPxPerMacPt: canvasPxPerMacPt)
    }

    // MARK: - Screen switches

    /// How long a switch's slide waits for the new screen's first picture.
    private static let slideWindow: CFTimeInterval = 1
    private static let slideDuration: CFTimeInterval = 0.25

    /// The trackpad crossed to the screen on side (dx, dy) (-1/0/1): the next picture slides in from that side
    /// (0.25 s), or cross-fades under Reduce Motion.
    func crossingSlide(dx: Int, dy: Int) {
        guard dx != 0 || dy != 0 else { return }
        pendingSlide = (dx, dy, CACurrentMediaTime())
    }

    private func addSlide(dx: Int, dy: Int) {
        let t = CATransition()
        t.duration = Self.slideDuration
        t.timingFunction = CAMediaTimingFunction(name: .easeOut)
        if UIAccessibility.isReduceMotionEnabled {
            t.type = .fade
        } else {
            // Pushed right, the content moves left: the new screen comes in from the right.
            t.type = .push
            t.subtype = dx > 0 ? .fromRight : dx < 0 ? .fromLeft : dy > 0 ? .fromTop : .fromBottom
        }
        contentLayer.add(t, forKey: "darko.crossing")
    }

    /// The picture's frame in view points for the current presentation.
    var pictureFrame: CGRect {
        guard bounds.width > 0, grid.width > 0 else { return .zero }
        switch presentation {
        case .fit:
            var frame = PictureFit.zoomed(canvasWidth: grid.width, canvasHeight: grid.height, in: bounds.size,
                                          screenScale: screenScale, zoom: zoom, pan: pan).frame
            frame.origin.y -= keyboardLift
            return frame
        case let .follow(z):
            let p = pointer
            let centring = PictureFit.pan(centring: CGFloat(p.x), CGFloat(p.y), canvasWidth: grid.width,
                                          canvasHeight: grid.height, in: bounds.size, screenScale: screenScale,
                                          zoom: z)
            return PictureFit.zoomed(canvasWidth: grid.width, canvasHeight: grid.height, in: bounds.size,
                                     screenScale: screenScale, zoom: z, pan: centring).frame
        case let .coverDialog(origin, _):
            return CoverWindow.pictureFrame(mac: macSize, origin: origin, screenScale: screenScale)
        }
    }

    private func relayout() {
        layoutContent()
        updateCursorLayer()
        reportPresentedScale()
        updateAccessibilityValue()
    }

    private func layoutContent() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        clampPan()
        let frame = pictureFrame
        contentLayer.frame = frame
        pipLayer.frame = frame
        // Nearest when one received pixel is a whole number of screen pixels; smooth otherwise.
        let perPixel = frame.width * screenScale / CGFloat(max(1, grid.width))
        contentLayer.magnificationFilter = abs(perPixel - perPixel.rounded()) < 0.001 ? .nearest : .linear
    }

    /// A zoomed picture can't be dragged off the view.
    private func clampPan() {
        guard case .fit = presentation, grid.width > 0, bounds.width > 0 else { return }
        pan = PictureFit.zoomed(canvasWidth: grid.width, canvasHeight: grid.height, in: bounds.size,
                                screenScale: screenScale, zoom: zoom, pan: pan).pan
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        relayout()
        noteSizeMaybeSettled()
    }

    /// Layout policy changed, so even a pane of the previous size needs a fresh measurement.
    func resetPaneMeasurement() {
        settleWork?.cancel()
        pendingSize = nil
        lastSettledSize = .zero
        setNeedsLayout()
    }

    /// Settled = unchanged for half a second (a rotation, a hinge or a Stage Manager drag runs through many sizes).
    private func noteSizeMaybeSettled() {
        let size = bounds.size
        guard size != pendingSize else { return }
        settleWork?.cancel()
        pendingSize = nil
        guard !isCover, window != nil, size.width > 0, size.height > 0, size != lastSettledSize else { return }
        pendingSize = size
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingSize = nil
                guard !self.isCover, self.window != nil, self.bounds.size == size else { return }
                self.lastSettledSize = size
                self.onSizeSettled?(size)
            }
        }
        settleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + LayoutTransition.settleDelay, execute: work)
    }

    /// Displayed ÷ received pixels, capped at 100 % (QUALITY).
    private func reportPresentedScale() {
        let pct = PictureFit.presentedScalePct(picture: pictureFrame, screenScale: screenScale, canvasWidth: grid.width)
        guard pct > 0 else { return }
        controller.updatePresentedScale(pct)
    }

    /// The simulator's UI tests read the picture and the pointer here.
    private func updateAccessibilityValue() {
        #if targetEnvironment(simulator)
        let p = pointer
        accessibilityValue = "picture \(grid.width)x\(grid.height); pointer \(p.x),\(p.y)"
        #endif
    }

    // MARK: - On-screen keyboard

    @objc private func keyboardFrameChanged(_ note: Notification) {
        if note.name == UIResponder.keyboardWillHideNotification {
            // The KeyBar's Hide Keyboard resigns the proxy itself: tell the session's Keyboard toggles.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.window != nil, !self.keyboard.isFirstResponder else { return }
                    self.onSoftwareKeyboardHidden?()
                }
            }
        }
        var inset: CGFloat = 0
        if note.name != UIResponder.keyboardWillHideNotification,
           let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect, let window {
            let frame = convert(window.convert(end, from: window.screen.coordinateSpace), from: window)
            inset = max(0, bounds.maxY - max(frame.minY, bounds.minY))
            if frame.width < bounds.width / 2 { inset = 0 } // a floating keyboard covers little
        }
        let duration = note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
        keyboardInset = inset
        updateKeyboardLift(animated: duration)
    }

    /// Lift the fitted picture just enough that the pointer sits above the keyboard, and never more than the keyboard
    /// is tall. (Follow Pointer already keeps the pointer in view; the cover keeps its own place.)
    private func updateKeyboardLift(animated duration: Double = 0.2) {
        var lift: CGFloat = 0
        if case .fit = presentation, keyboardInset > 0, grid.height > 0 {
            let saved = keyboardLift
            keyboardLift = 0
            let frame = pictureFrame
            keyboardLift = saved
            let pointerY = frame.minY + CGFloat(pointer.y) / CGFloat(grid.height) * frame.height
            let visibleBottom = bounds.height - keyboardInset - 56
            lift = min(max(0, keyboardInset - KeyBar.height), max(0, pointerY - visibleBottom))
        }
        guard lift != keyboardLift else { return }
        keyboardLift = lift
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        let frame = pictureFrame
        contentLayer.actions = ["contents": NSNull()] // animate this one move
        contentLayer.frame = frame
        pipLayer.frame = frame
        CATransaction.commit()
        contentLayer.actions = Self.noActions
    }

    func resetZoom() {
        zoom = 1
        pan = .zero
        relayout()
    }

    /// The 2× button: the fitted picture at 2× on the pointer (its middle before any), or whole again.
    func toggleZoom() {
        guard case .fit = presentation, grid.width > 0 else { return }
        guard zoom == 1 else { return resetZoom() }
        let known = (ownership.owner == .local && localCursor != nil) || controller.cursorVisible
        let at = known ? pointer : (x: grid.width / 2, y: grid.height / 2)
        zoom = Self.buttonZoom
        pan = PictureFit.pan(centring: CGFloat(at.x), CGFloat(at.y), canvasWidth: grid.width, canvasHeight: grid.height,
                             in: bounds.size, screenScale: screenScale, zoom: zoom)
        relayout()
    }

    /// A zoomed picture follows the touchpad's pointer: just far enough that it stays clear of the edges.
    private func keepPointerInView() {
        guard case .fit = presentation, zoom > 1, grid.width > 0, grid.height > 0 else { return }
        let frame = pictureFrame, p = pointer, margin: CGFloat = 40
        let at = CGPoint(x: frame.minX + CGFloat(p.x) / CGFloat(grid.width) * frame.width,
                         y: frame.minY + CGFloat(p.y) / CGFloat(grid.height) * frame.height)
        let dx = max(margin - at.x, 0) + min(bounds.width - margin - at.x, 0)
        let dy = max(margin - at.y, 0) + min(bounds.height - margin - at.y, 0)
        guard dx != 0 || dy != 0 else { return }
        pan.x += dx
        pan.y += dy
        relayout()
    }

    // MARK: - Cursor (metadata)

    func seedHostCursor() {
        if controller.cursorVisible || controller.cursorX != 0 || controller.cursorY != 0 {
            hostCursorReported(x: controller.cursorX, y: controller.cursorY, visible: controller.cursorVisible)
        }
    }

    /// This device moved the pointer (the picture's touch, or the trackpad deck): draw it there now.
    func showLocalPointer(x: Int, y: Int) {
        localCursor = (x, y)
        pointerParked = false
        let nowUS = MonotonicClock.nowUS
        ownership.localMoved(nowUS: nowUS)
        ownership.sent(x: x, y: y, nowUS: nowUS)
        cursorMoved()
        if touchpad != nil { keepPointerInView() }
        if keyboardInset > 0 { updateKeyboardLift() }
    }

    /// This view's own input moved the pointer: drawn at once, and the trackpad deck told.
    private func pointerPlaced(x: Int, y: Int) {
        showLocalPointer(x: x, y: y)
        onPointerPlaced?(x, y)
    }

    /// The Host reported its pointer. One that isn't this device's coming back shows it again.
    func hostCursorReported(x: Int, y: Int, visible: Bool) {
        if ownership.hostReported(x: x, y: y, visible: visible, nowUS: MonotonicClock.nowUS,
                                  rttUS: controller.transportRTTMedianUS ?? 0) {
            hostCursor = (x, y)
            pointerParked = false
            onHostCursor?(x, y)
        } else if ownership.owner == .local {
            // This device's own move, now the Mac's too: where the pointer is once this one leaves the picture.
            hostCursor = (x, y)
        }
        cursorMoved()
    }

    /// The Host placed the pointer on the next screen. Its reply uses that screen's pixel grid.
    func placeSwitchedPointer(x: Int, y: Int, width: Int, height: Int) {
        ownership = CursorOwnership()
        hostCursor = (x * grid.width / width, y * grid.height / height)
        pointerParked = false
        cursorMoved()
    }

    /// The device's pointer left the picture: the Mac's isn't left behind in it. (Picture in Picture, a view of the Mac
    /// alone, keeps it.)
    private func parkPointer() {
        localCursor = nil
        pointerParked = true
        ownership.left()
        updateCursorLayer()
    }

    private func cursorMoved() {
        if case .follow = presentation { layoutContent() }
        updateCursorLayer()
        updateAccessibilityValue()
    }

    private func updateCursorLayer() {
        let local = ownership.owner == .local ? localCursor : nil
        guard !ownership.hostHidden, controller.cursorVisible || local != nil, let image = controller.cursorImage,
              grid.width > 0, contentLayer.bounds.width > 0 else {
            cursorLayer.isHidden = true
            feeder?.setCursor(.hidden)
            return
        }
        // Canvas pixels scale by `k` into the content layer; the pointer keeps its own size in points whatever the
        // picture's zoom.
        let k = contentLayer.bounds.width / CGFloat(grid.width)
        let p = 1 / max(controller.cursorScale, 1) // image pixels → view points
        let x = CGFloat(local?.x ?? hostCursor.x), y = CGFloat(local?.y ?? hostCursor.y)
        cursorLayer.contents = image
        cursorLayer.magnificationFilter = controller.cursorScale == screenScale ? .nearest : .linear
        cursorLayer.frame = CGRect(x: x * k - controller.cursorHotspot.x * p, y: y * k - controller.cursorHotspot.y * p,
                                   width: CGFloat(image.width) * p, height: CGFloat(image.height) * p)
        cursorLayer.isHidden = pointerParked
        if let feeder {
            // In canvas pixels: the Mac's cursor at its size on the Mac (image pixels → Mac points → canvas pixels).
            let f = canvasPxPerMacPt / max(controller.cursorScale, 1)
            let sprite = pipSprites.sprite(for: image, width: Int((CGFloat(image.width) * f).rounded()),
                                           height: Int((CGFloat(image.height) * f).rounded()))
            feeder.setCursor(PiPCursor(sprite: sprite, x: Int((x - controller.cursorHotspot.x * f).rounded()),
                                       y: Int((y - controller.cursorHotspot.y * f).rounded()), visible: sprite != nil))
        }
    }

    // MARK: - Input mapping

    private func canvasPoint(_ p: CGPoint, clamp: Bool = false) -> (Int, Int)? {
        touch.point(p, picture: pictureFrame, clamp: clamp)
    }

    private func inDeadBand(_ p: CGPoint) -> Bool { deadBand?.contains(p) ?? false }

    private func send(_ kind: UInt8, _ p: (Int, Int), a: Int = 0, b: Int = 0) {
        guard sink.sendInputIfAccepted(kind: kind, x: p.0, y: p.1, a: a, b: b) else { return }
        if kind <= InputKind.buttonUp { pointerPlaced(x: p.0, y: p.1) }
    }

    func inputAccepted(_ kind: UInt8, padDragging: Bool) {
        if kind != InputKind.move || padDragging || touch.dragging || !pointerButtons.isEmpty {
            idle.wakeForInput()
        }
    }

    /// Canvas pixels per view point (the click counter's slop and the scroll's scale).
    private var pixelsPerPoint: CGFloat { CGFloat(grid.width) / max(1, pictureFrame.width) }

    private var isCover: Bool { if case .coverDialog = presentation { true } else { false } }
    private var coverVertical: Bool { if case let .coverDialog(_, v) = presentation { v } else { false } }

    // MARK: - Gestures (touch)

    private let pinch = UIPinchGestureRecognizer()
    private let onePan = UIPanGestureRecognizer()
    private let twoFingerPan = UIPanGestureRecognizer()
    private let hold = UILongPressGestureRecognizer()
    /// What fingers do to the Mac's screen, all but the pinch (it zooms this view): off while they work the touchpad.
    private var touchRecognizers: [UIGestureRecognizer] = []
    private var twoFingerMode: TwoFingerMode = .undecided
    private enum TwoFingerMode { case undecided, scroll, zoom, moveCover }
    /// Each pan's translation as last consumed (they can't share one: the pinch's pan and a pointer's scroll overlap).
    private var onePanLastTranslation = CGPoint.zero
    private var twoFingerLastTranslation = CGPoint.zero
    private var scrollPanLastTranslation = CGPoint.zero
    /// Where two fingers came down: their scroll starts there once they commit to scrolling (a pinch moves nothing).
    private var twoFingerStart: CGPoint?
    /// One finger's pan is an edge swipe: it put the pointer at the edge, and scrolls nothing until it ends.
    private var edgeSwiping = false
    /// A touch scroll's smoothed velocity (view pt/s) and its last move, for the glide after a flick.
    private var scrollVelocity = CGPoint.zero
    private var lastScrollMove: CFTimeInterval = 0
    /// The glide after a flicked touch scroll (`ScrollGlide`), and its velocity (view pt/s).
    private var glide: CADisplayLink?
    private var glideVelocity = CGPoint.zero
    private var pinchStartZoom: CGFloat = 1
    private var pinchAnchor = CGPoint.zero
    /// One finger, on the cover in Free: drags on the Mac.
    private var coverDragging = false
    private var holding = false

    private func installGestures() {
        let direct = [NSNumber(value: UITouch.TouchType.direct.rawValue),
                      NSNumber(value: UITouch.TouchType.pencil.rawValue)]

        hold.addTarget(self, action: #selector(held(_:)))
        hold.allowedTouchTypes = direct
        hold.minimumPressDuration = 0.5
        hold.allowableMovement = 10
        hold.delegate = self
        addGestureRecognizer(hold)

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.allowedTouchTypes = direct
        tap.delegate = self
        addGestureRecognizer(tap)

        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(twoFingerTapped(_:)))
        twoFingerTap.allowedTouchTypes = direct
        twoFingerTap.numberOfTouchesRequired = 2
        twoFingerTap.delegate = self
        addGestureRecognizer(twoFingerTap)

        onePan.addTarget(self, action: #selector(onePanned(_:)))
        onePan.allowedTouchTypes = direct
        onePan.maximumNumberOfTouches = 1
        onePan.delegate = self
        addGestureRecognizer(onePan)

        twoFingerPan.addTarget(self, action: #selector(twoFingerPanned(_:)))
        twoFingerPan.allowedTouchTypes = direct
        twoFingerPan.minimumNumberOfTouches = 2
        twoFingerPan.maximumNumberOfTouches = 2
        twoFingerPan.delegate = self
        addGestureRecognizer(twoFingerPan)

        pinch.addTarget(self, action: #selector(pinched(_:)))
        pinch.allowedTouchTypes = direct
        pinch.delegate = self
        addGestureRecognizer(pinch)

        for (direction, swipe) in [(UISwipeGestureRecognizer.Direction.up, DirectTouchEngine.Swipe.up),
                                   (.down, .down), (.left, .left), (.right, .right)] {
            let g = UISwipeGestureRecognizer(target: self, action: #selector(threeFingerSwiped(_:)))
            g.direction = direction
            g.numberOfTouchesRequired = 3
            g.allowedTouchTypes = direct
            g.delegate = self
            g.name = "\(swipe)"
            addGestureRecognizer(g)
        }

        touchRecognizers = (gestureRecognizers ?? []).filter { $0 !== pinch }

        // A trackpad's or mouse's scrolling (no touches: scroll events only).
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
        scroll.allowedScrollTypesMask = .all
        scroll.allowedTouchTypes = []
        addGestureRecognizer(scroll)

        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:)))
        addGestureRecognizer(hover)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        !inDeadBand(touch.location(in: self))
    }

    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        (g === pinch && other === twoFingerPan) || (g === twoFingerPan && other === pinch)
            // A held finger that then moves is a drag: the hold keeps it, the scroll pan never starts.
            || (g === hold && other === onePan) || (g === onePan && other === hold)
    }

    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g === pinch, case .fit = presentation { return true }
        if g === pinch { return false }
        return true
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        stopGlide()
        guard g.state == .ended, let p = canvasPoint(g.location(in: self)) else { return }
        claimKeyboardFocus()
        onTouchedPicture?()
        touch.click(at: p, button: 0, time: CACurrentMediaTime(), slop: 24 * pixelsPerPoint)
    }

    @objc private func twoFingerTapped(_ g: UITapGestureRecognizer) {
        stopGlide()
        guard g.state == .ended, let p = canvasPoint(g.location(in: self)) else { return }
        touch.click(at: p, button: 1, time: CACurrentMediaTime(), slop: 24 * pixelsPerPoint)
    }

    /// Touch and hold: lifting without moving is a right click; moving drags with the button held.
    @objc private func held(_ g: UILongPressGestureRecognizer) {
        let here = g.location(in: self)
        switch g.state {
        case .began:
            stopGlide()
            guard let p = canvasPoint(here) else { return }
            claimKeyboardFocus()
            // A slow pan's scroll the hold overtook ends here, and doesn't glide: the hold's pan says nothing more.
            touch.endScroll()
            scrollVelocity = .zero
            holding = true
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            touch.holdBegan(at: p)
        case .changed:
            guard holding, let p = canvasPoint(here, clamp: true) else { return }
            touch.holdMoved(to: p)
        case .ended:
            guard holding else { return }
            holding = false
            touch.holdEnded(at: canvasPoint(here, clamp: true), time: CACurrentMediaTime(), slop: 24 * pixelsPerPoint)
        case .cancelled, .failed:
            guard holding else { return }
            holding = false
            touch.holdCancelled()
        default:
            break
        }
    }

    /// One finger: scrolls the Mac (content following the finger, gliding on after a flick); on the cover, Vertical
    /// moves the picture and Free drags on the Mac. A swipe in from the picture's top or bottom edge puts the pointer
    /// at that edge, and scrolls nothing.
    @objc private func onePanned(_ g: UIPanGestureRecognizer) {
        guard !holding else { return }
        let here = g.location(in: self)
        let t = g.translation(in: self)
        switch g.state {
        case .began:
            stopGlide()
            onePanLastTranslation = t
            edgeSwiping = false
            let start = CGPoint(x: here.x - t.x, y: here.y - t.y)
            if isCover {
                if coverVertical {
                    moveCover(by: CGPoint(x: 0, y: t.y))
                } else if let s = canvasPoint(start, clamp: true), let p = canvasPoint(here, clamp: true) {
                    coverDragging = true
                    touch.beginDrag(at: s, now: p)
                }
                return
            }
            if edgeSwipe(from: start, translation: t) {
                edgeSwiping = true
                return
            }
            guard let p = canvasPoint(start, clamp: true) else { return }
            beginTouchScroll(at: p)
            scrollBy(dx: t.x, dy: t.y)
        case .changed:
            let d = CGPoint(x: t.x - onePanLastTranslation.x, y: t.y - onePanLastTranslation.y)
            onePanLastTranslation = t
            if isCover {
                if coverDragging, let p = canvasPoint(here, clamp: true) {
                    touch.dragMoved(to: p)
                } else if coverVertical {
                    moveCover(by: CGPoint(x: 0, y: d.y))
                }
                return
            }
            guard !edgeSwiping else { return }
            touchScrolled(d)
        case .ended, .cancelled, .failed:
            if coverDragging {
                coverDragging = false
                touch.endDrag(at: canvasPoint(here, clamp: true))
            }
            if edgeSwiping {
                edgeSwiping = false
                touch.resetScroll()
            } else if !isCover {
                endTouchScroll(lifted: g.state == .ended)
            } else {
                if coverVertical, g.state == .ended {
                    moveCover(by: CGPoint(x: 0, y: t.y - onePanLastTranslation.y))
                }
                touch.resetScroll()
            }
        default:
            break
        }
    }

    /// Scroll by a view-point delta: the engine takes picture pixels and sends Mac points, so the canvas's pixels
    /// per Mac point come off first (1:1 on a 2× display). `momentum`: a frame of the glide.
    private func scrollBy(dx: CGFloat, dy: CGFloat, momentum: Bool = false) {
        let x = Self.scrollDelta(dx, pixelsPerPoint: pixelsPerPoint, canvasPxPerMacPt: canvasPxPerMacPt)
        let y = Self.scrollDelta(dy, pixelsPerPoint: pixelsPerPoint, canvasPxPerMacPt: canvasPxPerMacPt)
        if momentum { touch.glide(dx: x, dy: y) } else { touch.scroll(dx: x, dy: y) }
    }

    // MARK: - Touch scrolling's glide

    /// A finger scroll starts at `p` (the engine puts the pointer there); its velocity starts again.
    private func beginTouchScroll(at p: (Int, Int)) {
        touch.beginScroll(at: p)
        scrollVelocity = .zero
        lastScrollMove = CACurrentMediaTime()
    }

    /// A finger scroll moved by `d` view points: sent, and its velocity smoothed (`ScrollGlide.smoothed`).
    private func touchScrolled(_ d: CGPoint) {
        scrollBy(dx: d.x, dy: d.y)
        let now = CACurrentMediaTime()
        scrollVelocity = ScrollGlide.smoothed(scrollVelocity, move: d, dt: now - lastScrollMove)
        lastScrollMove = now
    }

    /// The finger scroll is over: lifted (its gesture ends, and a flick glides on) or taken by the system
    /// (cancelled, no glide).
    private func endTouchScroll(lifted: Bool) {
        if lifted { touch.endScroll() } else { touch.cancelScroll() }
        guard lifted, ScrollGlide.flicks(velocity: scrollVelocity,
                                         sinceLastScroll: CACurrentMediaTime() - lastScrollMove) else { return }
        stopGlide()
        glideVelocity = scrollVelocity
        let link = CADisplayLink(target: self, selector: #selector(glideTick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        glide = link
    }

    /// One frame of the glide, the same at 60 and 120 Hz; it ends by itself under `ScrollGlide.stopSpeed`.
    @objc private func glideTick(_ link: CADisplayLink) {
        guard let d = ScrollGlide.step(&glideVelocity, dt: link.targetTimestamp - link.timestamp) else {
            link.invalidate()
            glide = nil
            touch.endGlide()
            return
        }
        scrollBy(dx: d.x, dy: d.y, momentum: true)
    }

    /// A new touch or gesture, a release or the canvas going: the glide stops at once (its momentum cancelled).
    private func stopGlide() {
        guard let glide else { return }
        glide.invalidate()
        self.glide = nil
        touch.cancelGlide()
    }

    /// A view-point scroll delta in the picture pixels `DirectTouchEngine.scroll` takes, divided by the canvas's
    /// pixels per Mac point (the engine sends the result as Mac points).
    nonisolated static func scrollDelta(_ viewDelta: CGFloat, pixelsPerPoint: CGFloat,
                                        canvasPxPerMacPt: CGFloat) -> CGFloat {
        let k = canvasPxPerMacPt.isFinite && canvasPxPerMacPt > 0 ? canvasPxPerMacPt : 1
        return viewDelta * pixelsPerPoint / k
    }

    /// A one-finger swipe that starts within 16 pt of the picture's top or bottom edge, heading inwards.
    private func edgeSwipe(from start: CGPoint, translation t: CGPoint) -> Bool {
        let frame = pictureFrame.intersection(bounds)
        guard !frame.isNull, abs(t.y) > abs(t.x) else { return false }
        let top = start.y - frame.minY < 16 && t.y > 0
        let bottom = frame.maxY - start.y < 16 && t.y < 0
        guard top || bottom, let p = canvasPoint(start, clamp: true) else { return false }
        touch.pointerToEdge(x: p.0, top: top)
        return true
    }

    /// Two fingers: in `.fit`, a pinch zooms this view and a zoomed picture pans; otherwise they scroll the Mac (on the
    /// cover in Vertical too), gliding on after a flick. On the cover in Free, two fingers move the picture. The
    /// scroll starts (the pointer moves, the gesture opens) only once the fingers commit to scrolling: a pinch sends
    /// nothing.
    @objc private func twoFingerPanned(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self)
        switch g.state {
        case .began:
            stopGlide()
            twoFingerLastTranslation = t
            twoFingerStart = g.location(in: self)
            if isCover { twoFingerMode = coverVertical ? .undecided : .moveCover }
        case .changed:
            let d = CGPoint(x: t.x - twoFingerLastTranslation.x, y: t.y - twoFingerLastTranslation.y)
            if twoFingerMode == .undecided, hypot(t.x, t.y) > 12 {
                twoFingerMode = !isCover && zoom > 1 ? .zoom : .scroll
                if twoFingerMode == .scroll, let start = twoFingerStart, let p = canvasPoint(start, clamp: true) {
                    beginTouchScroll(at: p)
                }
            }
            switch twoFingerMode {
            case .scroll:
                touchScrolled(d)
            case .zoom:
                pan.x += d.x
                pan.y += d.y
                relayout()
            case .moveCover:
                moveCover(by: d)
            case .undecided:
                return // don't consume the translation until decided
            }
            twoFingerLastTranslation = t
        default:
            if twoFingerMode == .scroll { endTouchScroll(lifted: g.state == .ended) } else { touch.resetScroll() }
            twoFingerStart = nil
            if pinch.state != .changed && pinch.state != .began { twoFingerMode = .undecided }
        }
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began:
            stopGlide()
            pinchStartZoom = zoom
            pinchAnchor = g.location(in: self)
        case .changed:
            // A zoom only while the fingers' pan hasn't gone anywhere much: two fingers scrolling spread a little too.
            let moved = twoFingerPan.translation(in: self)
            let travel = touchpadView?.travel ?? hypot(moved.x, moved.y)
            if twoFingerMode == .undecided, abs(g.scale - 1) > 0.15, travel < 16 {
                twoFingerMode = .zoom
                touchpadView?.yieldTouches()
            }
            guard twoFingerMode == .zoom else { return }
            // Zoom about the pinch's centre: the picture point under it stays put.
            let newZoom = min(Self.maxZoom, max(1, pinchStartZoom * g.scale))
            let center = CGPoint(x: bounds.midX + pan.x, y: bounds.midY + pan.y)
            let ratio = newZoom / zoom
            pan.x = pinchAnchor.x - bounds.midX - (pinchAnchor.x - center.x) * ratio
            pan.y = pinchAnchor.y - bounds.midY - (pinchAnchor.y - center.y) * ratio
            zoom = newZoom
            relayout()
        default:
            reportPresentedScale()
            if twoFingerPan.state != .changed && twoFingerPan.state != .began { twoFingerMode = .undecided }
        }
    }

    @objc private func threeFingerSwiped(_ g: UISwipeGestureRecognizer) {
        guard g.state == .ended else { return }
        switch g.direction {
        case .up: touch.threeFingerSwipe(.up)
        case .down: touch.threeFingerSwipe(.down)
        case .left: touch.threeFingerSwipe(.left)
        case .right: touch.threeFingerSwipe(.right)
        default: break
        }
    }

    /// The cover's picture follows the finger: the Mac point at the display's top-left moves the other way, clamped
    /// (Vertical: up and down only, the last rows tappable; Free: anywhere on the Mac screen).
    private func moveCover(by d: CGPoint) {
        guard case let .coverDialog(origin, vertical) = presentation else { return }
        let mac = macSize
        let moved = CGPoint(x: origin.x - d.x, y: origin.y - d.y)
        let next = vertical
            ? CoverWindow.verticalClamp(moved, mac: mac, display: bounds.size,
                                        touchable: coverTouchable.isEmpty ? bounds : coverTouchable,
                                        keyboardTop: coverKeyboardTop)
            : CoverWindow.clamp(moved, mac: mac, display: bounds.size)
        guard next != origin else { return }
        presentation = .coverDialog(origin: next, vertical: vertical)
        onCoverOriginChanged?(next)
    }

    // MARK: - Pointer (trackpad, mouse)

    /// A trackpad's or mouse's scroll: a gesture of its own (with phases, began → changed → ended), no glide.
    @objc private func scrolled(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self)
        switch g.state {
        case .began:
            stopGlide()
            scrollPanLastTranslation = t
            if let p = canvasPoint(g.location(in: self), clamp: true) {
                touch.beginScroll(at: p)
                scrollBy(dx: t.x, dy: t.y)
            }
        case .changed, .ended:
            scrollBy(dx: t.x - scrollPanLastTranslation.x, dy: t.y - scrollPanLastTranslation.y)
            scrollPanLastTranslation = t
            if g.state == .ended { touch.endScroll() }
        default:
            touch.cancelScroll()
        }
    }

    @objc private func hovered(_ g: UIHoverGestureRecognizer) {
        guard g.state == .began || g.state == .changed, let p = canvasPoint(g.location(in: self)) else { return }
        send(InputKind.move, p)
    }

    /// The buttons a pointer touch pressed: down at begin, up at end, like a Mac's mouse (gestures ignore pointer
    /// touches).
    private var pointerButtons: [ObjectIdentifier: (button: Int, clicks: Int)] = [:]

    private func button(for event: UIEvent?) -> Int {
        guard let mask = event?.buttonMask else { return 0 }
        if mask.contains(.secondary) { return 1 }
        if mask.contains(.button(3)) { return 2 }
        return 0
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        // A finger (or a click) on the picture stops a glide, as a finger on a Mac's trackpad stops its momentum.
        if touches.contains(where: { !inDeadBand($0.location(in: self)) }) { stopGlide() }
        for touch in touches where touch.type == .indirectPointer {
            guard let p = canvasPoint(touch.location(in: self)) else { continue }
            claimKeyboardFocus()
            let b = button(for: event)
            let count = clicks.press(at: CGPoint(x: p.0, y: p.1), button: b, time: touch.timestamp,
                                     slop: 6 * pixelsPerPoint)
            pointerButtons[ObjectIdentifier(touch)] = (b, count)
            send(InputKind.move, p)
            send(InputKind.buttonDown, p, a: count, b: b)
        }
        super.touchesBegan(touches, with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches where touch.type == .indirectPointer {
            guard pointerButtons[ObjectIdentifier(touch)] != nil,
                  let p = canvasPoint(touch.location(in: self), clamp: true) else { continue }
            send(InputKind.move, p)
        }
        super.touchesMoved(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        endPointerTouches(touches)
        super.touchesEnded(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        endPointerTouches(touches)
        super.touchesCancelled(touches, with: event)
    }

    private func endPointerTouches(_ touches: Set<UITouch>) {
        for touch in touches where touch.type == .indirectPointer {
            guard let pressed = pointerButtons.removeValue(forKey: ObjectIdentifier(touch)),
                  let p = canvasPoint(touch.location(in: self), clamp: true) else { continue }
            send(InputKind.buttonUp, p, a: pressed.clicks, b: pressed.button)
            if !bounds.contains(touch.location(in: self)) { parkPointer() } // a drag that ended outside
        }
    }

    // MARK: - Keyboard

    override var canBecomeFirstResponder: Bool { true }

    /// Hardware keys come to whichever of this view and the on-screen keyboard's proxy is first responder; touching
    /// the picture takes it back unless the on-screen keyboard is up.
    private func claimKeyboardFocus() {
        if !keyboard.isFirstResponder && !isFirstResponder { becomeFirstResponder() }
    }

    /// The on-screen keyboard: up (the proxy takes the keys) or down (this view does).
    func setSoftwareKeyboard(_ shown: Bool) {
        if window == nil {
            focusToRestore = shown ? .keyboard : .canvas
            return
        }
        if shown {
            if !keyboard.isFirstResponder { keyboard.becomeFirstResponder() }
        } else if keyboard.isFirstResponder {
            becomeFirstResponder()
        }
    }

    func move(to container: UIView) {
        guard superview !== container else { return }
        rememberFocus()
        frame = container.bounds
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(self)
        restoreFocus()
        setNeedsLayout()
    }

    private func rememberFocus() {
        guard window != nil else { return }
        if keyboard.isFirstResponder {
            focusToRestore = .keyboard
        } else if isFirstResponder {
            focusToRestore = .canvas
        }
    }

    private func restoreFocus() {
        guard window != nil, let focus = focusToRestore else { return }
        focusToRestore = nil
        switch focus {
        case .canvas: becomeFirstResponder()
        case .keyboard: keyboard.becomeFirstResponder()
        }
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        if newWindow !== window { rememberFocus() }
        super.willMove(toWindow: newWindow)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard let window else { return }
        restoreFocus()
        setNeedsLayout()
        if let scene = window.windowScene, scene !== lastWindowScene {
            lastWindowScene = scene
            onWindowSceneChanged?(scene)
        }
        onDisplayRefresh?(Double(window.screen.maximumFramesPerSecond))
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !handle(presses, down: true) { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !handle(presses, down: false) { super.pressesEnded(presses, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !handle(presses, down: false) { super.pressesCancelled(presses, with: event) }
    }

    /// Hardware key presses → INPUT 5/6. True if any were the host's.
    @discardableResult
    private func handle(_ presses: Set<UIPress>, down: Bool) -> Bool {
        var handled = false
        for press in presses {
            guard let key = press.key else { continue }
            let usage = key.keyCode.rawValue
            if down {
                guard let mapped = HIDKeyMap.key(usage: usage) else { continue }
                heldKeys[usage] = mapped.code
                let flags = KeyModifiers.forwarded(UInt(key.modifierFlags.rawValue)) | mapped.flags
                sendKey(mapped.code, down: true, flags: flags)
            } else {
                // Up for whatever went down, even if the modifiers changed.
                guard let code = heldKeys.removeValue(forKey: usage) else { continue }
                let flags = KeyModifiers.forwarded(UInt(key.modifierFlags.rawValue))
                    | (HIDKeyMap.key(usage: usage)?.flags ?? 0)
                sendKey(code, down: false, flags: flags)
            }
            handled = true
        }
        return handled
    }

    private func sendKey(_ code: UInt16, down: Bool, flags: UInt32) {
        sink.sendInput(kind: down ? InputKind.keyDown : InputKind.keyUp, x: Int(code), y: 0,
                       a: Int(Int32(bitPattern: flags)), b: 0)
    }

    /// Lift every key and button still held (the view is going away, the layout changed, or the app is leaving the
    /// foreground): the host would hold them otherwise.
    func releaseHeldInput() {
        for (_, code) in heldKeys { sendKey(code, down: false, flags: 0) }
        heldKeys.removeAll()
        keyboard.releaseHeldKeys()
        stopGlide()
        touch.releaseAll()
        holding = false
        coverDragging = false
        for (_, pressed) in pointerButtons {
            let p = pointer
            send(InputKind.buttonUp, (p.x, p.y), a: pressed.clicks, b: pressed.button)
        }
        pointerButtons.removeAll()
    }
}

/// The picture as one large trackpad (`CanvasView.touchpad`): the deck's own, with nothing drawn. It leaves a mouse's
/// or trackpad's touches to the canvas, and touches nothing in the fold.
final class PictureTouchpad: TrackpadUIView {
    var deadBand: CGRect?
    var onTouch: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        layer.cornerRadius = 0
        // The canvas is the element, as ever.
        isAccessibilityElement = false
        accessibilityIdentifier = nil
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        super.point(inside: point, with: event) && deadBand?.contains(point) != true
    }

    /// The fingers (and Pencils) among `touches`; the rest go on to the canvas through `forward`.
    private func fingers(_ touches: Set<UITouch>, _ forward: (UIResponder, Set<UITouch>) -> Void) -> Set<UITouch> {
        let pointers = touches.filter { $0.type == .indirectPointer }
        if !pointers.isEmpty, let next { forward(next, pointers) }
        return touches.subtracting(pointers)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let fingers = fingers(touches) { $0.touchesBegan($1, with: event) }
        guard !fingers.isEmpty else { return }
        onTouch?()
        super.touchesBegan(fingers, with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        let fingers = fingers(touches) { $0.touchesMoved($1, with: event) }
        if !fingers.isEmpty { super.touchesMoved(fingers, with: event) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        let fingers = fingers(touches) { $0.touchesEnded($1, with: event) }
        if !fingers.isEmpty { super.touchesEnded(fingers, with: event) }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        let fingers = fingers(touches) { $0.touchesCancelled($1, with: event) }
        if !fingers.isEmpty { super.touchesCancelled(fingers, with: event) }
    }
}

extension CanvasView: UIPointerInteractionDelegate {
    /// The host draws the pointer (cursor metadata): hide the device's own over the picture.
    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        .hidden()
    }

    /// The device's own pointer is back, outside the picture: one pointer, not two.
    func pointerInteraction(_ interaction: UIPointerInteraction, willExit region: UIPointerRegion,
                            animator: any UIPointerInteractionAnimating) {
        parkPointer()
    }
}

// What the canvas does for Picture in Picture (`DarkoPictureInPicture`), beside its layer, tee and pump.
extension CanvasView {
    /// The canvas's feeder, made on first use.
    func pipFeeder() -> PiPFrameFeeder {
        if let feeder { return feeder }
        let made = PiPFrameFeeder(renderer: pipLayer.sampleBufferRenderer)
        feeder = made
        let box = pipBox
        controller.queue.async { box.feeder = made }
        updateCursorLayer()
        return made
    }

    /// The canvas's frame size in bytes (`PiPPolicy.frameBytes`).
    var pipFrameBytes: Int { PiPPolicy.frameBytes(width: grid.width, height: grid.height) }

    var pipScene: UIWindowScene? { window?.windowScene }
}

/// Picture in Picture's state on the engine's queue (`controller.queue`), and only there: the presenter the display
/// link and the pump share, its generation, the feeder, whether feeding is allowed, whether the display link's frames are
/// teed, and the last surface presented.
final class PiPQueueBox: @unchecked Sendable {
    var presenter: SurfacePresenter
    /// The canvas's `PresentLoop.generation` (a new presenter, or the canvas stopped): a display-link present started
    /// for an older one lands nowhere here.
    var generation: Int
    var feeder: PiPFrameFeeder?
    var feedAllowed = true {
        didSet { if feedAllowed, !oldValue { feeder?.requestFrame() } }
    }
    /// Tee the display link's frames into the feeder (`CanvasView.setPiPTee`).
    var tee = false {
        didSet { if tee, !oldValue { feeder?.requestFrame() } }
    }
    var lastSurface: IOSurface?
    /// Display-link presents started on this queue and not landed here yet: with the GPU composite a present's frame
    /// lands in a later queue turn, when its pass completes. The pump presents nothing meanwhile, so it never writes a
    /// surface before the landing's tee has read it, nor tees a newer frame ahead of it.
    private(set) var linkPresents = 0
    /// The pump blitted since it started (its last frame goes back to the picture).
    private var pumped = false

    init(presenter: SurfacePresenter, generation: Int) {
        self.presenter = presenter
        self.generation = generation
    }

    /// A display-link present starts (`PresentLoop.run` follows in the same queue turn).
    func linkPresentStarted() {
        linkPresents += 1
    }

    /// A display-link present landed: its frame's surface, or nil (nothing to show, or a GPU pass that failed). In
    /// landing order, before the layer hears of it. The current presenter's frame is the last surface, teed while
    /// offered; an older presenter's (a pass that outlived a reconfigure or `stopPresenting`) goes nowhere.
    func landed(_ surface: IOSurface?, generation: Int) {
        linkPresents = max(0, linkPresents - 1)
        guard let surface, generation == self.generation else { return }
        lastSurface = surface
        if tee, feedAllowed { feeder?.push(surface) }
    }

    /// Builds a `DispatchSourceTimer` in a `nonisolated` context so Swift 6 never injects a `@MainActor` executor
    /// assertion onto a handler scheduled on a background queue.
    nonisolated static func makeBackgroundPumpTimer(
        queue: DispatchQueue, fps: Int, tick: @escaping @Sendable () -> Void
    ) -> any DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / max(1, fps)), leeway: .milliseconds(4))
        timer.setEventHandler(handler: DispatchWorkItem(block: tick))
        return timer
    }

    func pumpStarted() {
        pumped = false
        feeder?.requestFrame()
    }

    /// `presented`: a frame handed to Picture in Picture (its capture times, and now), on `queue`.
    func makePumpTimer(queue: DispatchQueue, fps: Int, engine: ViewerEngine,
                       presented: @escaping @Sendable ([UInt64], UInt64) -> Void) -> any DispatchSourceTimer {
        Self.makeBackgroundPumpTimer(queue: queue, fps: fps) { [self] in
            self.pumpTick(engine: engine, presented: presented)
        }
    }

    /// The pump's frame went to Picture in Picture: its capture times reach the controller on the main queue, as the
    /// display link's do (`recordGlassToGlass`, the sound's lip-sync and the delay readout).
    nonisolated static func glassToGlassForwarder(to controller: ViewerController)
        -> @Sendable ([UInt64], UInt64) -> Void {
        { [weak controller] captureTimestampsUS, presentedUS in
            guard let controller else { return }
            DispatchQueue.main.async {
                controller.recordGlassToGlass(captureTimestampsUS: captureTimestampsUS, presentedUS: presentedUS)
            }
        }
    }

    func pumpTick(engine: ViewerEngine, presented: ([UInt64], UInt64) -> Void = { _, _ in }) {
        // A display-link present still landing (a GPU pass begun as the pump started): this tick waits for it.
        guard linkPresents == 0 else { return }
        if presenter.wantsBlit(from: engine), let frame = presenter.blit(from: engine) {
            lastSurface = frame.surface
            pumped = true
            if feedAllowed, feeder?.push(frame.surface) == .enqueued, !frame.captureTimestampsUS.isEmpty {
                presented(frame.captureTimestampsUS, MonotonicClock.nowUS)
            }
        } else {
            feedStillFrame()
        }
    }

    func teeStillFrame() {
        guard tee, linkPresents == 0 else { return }
        feedStillFrame()
    }

    private func feedStillFrame() {
        guard feedAllowed, let surface = lastSurface, let feeder, feeder.needsStillFrame else { return }
        feeder.push(surface)
    }

    /// The pump stopped: its last frame, if it made any.
    func pumpStopped() -> (surface: IOSurface, generation: Int)? {
        defer { pumped = false }
        guard pumped, let lastSurface else { return nil }
        return (lastSurface, generation)
    }
}
