// darko-display (MIT). How the session is shown on this device right now: the layout the posture gives, the picture's
// `PresentationMode`, the input deck's engines (all sending through the session's `InputGate`), and the cover's place.
import CoreGraphics
import DarkoCore
import DuoDerived
import Foundation
import GlassActCore
import GlassActSession
import Observation
import SillMenuUI
import UIKit

@MainActor @Observable
final class SessionPresentationModel {
    let model: SessionModel
    /// The trackpad deck's pointer.
    let trackpad: TrackpadEngine
    /// Touch on the picture.
    let touch: DirectTouchEngine
    /// The modifier band, the shortcut keys, and the modifiers held around clicks.
    let keyboard: MacKeyboardEngine

    private(set) var layout: ClientLayout
    /// The cover display's view: Vertical (the dialog spot, up and down) or Free.
    var coverMode: CoverMode = .vertical
    /// The cover's picture: the Mac point at the display's top-left.
    private(set) var coverOrigin: CGPoint = .zero
    /// What the cover chrome measured.
    private(set) var coverGeometry: CoverGeometry = .zero
    /// The iPhone's keyboard is wanted (the cover's Keyboard button, the capsule's Keyboard toggle).
    var typing = false
    /// The input deck (click column, trackpad, modifier band) is shown where the layout offers one.
    var deckWanted = true
    /// The picture is behind the lock: the display link pauses.
    var pictureLocked = false
    /// Compose & Send is up.
    private(set) var composing = false
    /// The fitted picture is magnified on this device (a pinch, or the 2× button).
    private(set) var zoomed = false
    /// The Connection sheet is up.
    var showingInfo = false
    /// The floating capsule's auto-hide (iPad, the Duo flat).
    let controlsAutoHide = ControlsAutoHide()

    /// Something is presented over the session, or wants the controls (the Connection popover, All Screens, the
    /// window picker, the keyboard, the app lock): the capsule stays up.
    var controlsCovered: Bool {
        showingInfo || typing || composing || model.multiScreen.showsOverview || model.windowChoices != nil
            || model.locked
    }

    /// The capsule may hide by itself: a session on screen with nothing presented over it.
    var controlsMayHide: Bool { model.phase == .inSession && !controlsCovered }

    /// The session's picture lives through changes to its SwiftUI container.
    @ObservationIgnored private(set) var canvas: CanvasView?
    @ObservationIgnored private weak var canvasController: ViewerController?
    @ObservationIgnored private var canvasGeneration = 0
    @ObservationIgnored private var containersMade = 0
    /// The container the canvas is in, by its order.
    @ObservationIgnored private var placedIn = 0

    init(model: SessionModel, layout: ClientLayout? = nil) {
        self.model = model
        let gate = model.inputGate
        trackpad = TrackpadEngine(sink: gate)
        touch = DirectTouchEngine(sink: gate)
        keyboard = MacKeyboardEngine(sink: gate)
        keyboard.attach(to: trackpad)
        keyboard.attach(to: touch)
        touch.keys = keyboard
        self.layout = layout ?? model.layout
        model.layout = self.layout
        model.geometryFrozen = self.layout.isCover
        // Edge crossing: the push asks the session, the Host's answer places the pointer.
        let multiScreen = model.multiScreen
        trackpad.onPushPastEdge = { [weak multiScreen] x, y, w, h in
            multiScreen?.pushPastEdge(x: x, y: y, width: w, height: h) ?? false
        }
        multiScreen.onSwitchEnded = { [weak self] point in
            guard let self, self.trackpad.switching else { return }
            self.trackpad.switchEnded(at: point)
            if let point { self.canvas?.placeSwitchedPointer(x: point.x, y: point.y, width: point.width, height: point.height) }
        }
        multiScreen.onCrossingSlide = { [weak self] dx, dy in self?.canvas?.crossingSlide(dx: dx, dy: dy) }
        // The input lease paused (a stalled link, or the Mac resyncing): nothing held here survives it or is replayed.
        // The session lifts the Mac's side.
        model.darko.onInputLeasePaused = { [weak self] _ in self?.releaseLocalInput() }
        model.onReleaseHeldInput = { [weak self] in self?.releaseLocalInput() }
        controlsAutoHide.mayHide = { [weak self] in self?.controlsMayHide ?? false }
    }

    // The window can close with the session still up: the display link would hold the canvas for good.
    isolated deinit { canvas?.stopPresenting() }

    func nextContainerOrder() -> Int {
        containersMade += 1
        return containersMade
    }

    /// The newest container has the canvas: SwiftUI may still update the layout it is replacing, which must not take
    /// the picture back and go away with it.
    func mayPlaceCanvas(order: Int) -> Bool {
        guard order >= placedIn else { return false }
        placedIn = order
        return true
    }

    func containerGone(order: Int) { if placedIn == order { placedIn = 0 } }

    func canvas(for controller: ViewerController, grid: TileGrid, generation: Int) -> CanvasView? {
        guard model.controller === controller, model.gridGeneration == generation else { return nil }
        stopCanvasIfObsolete()
        if let canvas {
            if canvasGeneration != generation {
                canvasGeneration = generation
                canvas.reconfigure(grid: grid)
                trackpad.setCanvas(width: grid.width, height: grid.height, fullWidth: model.hostDisplayWidth)
            }
            return canvas
        }

        let view = CanvasView(controller: controller, grid: grid, sink: model.inputGate, touch: touch)
        canvas = view
        canvasController = controller
        canvasGeneration = generation
        if typing { view.setSoftwareKeyboard(true) }
        view.onSizeSettled = { [weak self] size in self?.paneSettled(size) }
        view.onCoverOriginChanged = { [weak self] origin in self?.coverMoved(to: origin) }
        trackpad.setCanvas(width: grid.width, height: grid.height, fullWidth: model.hostDisplayWidth)
        trackpad.onPointer = { [weak view] x, y in view?.showLocalPointer(x: x, y: y) }
        view.onHostCursor = { [weak trackpad] x, y in trackpad?.hostPointer(x: x, y: y) }
        view.seedHostCursor()
        view.onPointerPlaced = { [weak self] x, y in self?.picturePointerPlaced(x: x, y: y) }
        view.onSoftwareKeyboardHidden = { [weak self] in self?.softwareKeyboardHidden() }
        // The band's latched modifiers apply to the software keyboard too.
        view.onSoftwareKey = { [weak keyboard] code, down, flags in
            keyboard?.softwareKey(code: code, down: down, flags: flags)
        }
        view.onZoomChanged = { [weak self, weak view] on in
            DispatchQueue.main.async {
                guard let self, let view, self.canvas === view else { return }
                self.zoomChanged(on)
            }
        }
        view.onDisplayRefresh = { [weak model] hz in model?.noteDisplayRefresh(hz) }
        model.inputGate.onAccepted = { [weak view, weak trackpad] kind in
            view?.inputAccepted(kind, padDragging: trackpad.map { $0.dragging || !$0.heldButtons.isEmpty } ?? false)
        }

        let pip = model.pip
        let menus = model.menus.model
        view.onWindowSceneChanged = { [weak pip, weak menus] scene in
            pip?.sceneChanged(scene)
            if let menus { MacMenuHub.shared.session(menus, scene: scene.map(ObjectIdentifier.init)) }
        }
        view.startPresenting()
        pip.attach(canvas: view)
        return view
    }

    func stopCanvasIfObsolete() {
        if model.phase != .inSession || canvasController !== model.controller { stopCanvas() }
    }

    func stopCanvas() {
        guard let view = canvas else { return }
        releaseLocalInput()
        canvasController?.releaseHeldInput()
        model.inputGate.onAccepted = nil
        model.pip.detach(canvas: view)
        MacMenuHub.shared.session(model.menus.model, scene: nil)
        view.onWindowSceneChanged = nil
        view.stopPresenting()
        view.removeFromSuperview()
        canvas = nil
        canvasController = nil
    }

    // MARK: Presentation

    /// The picture's presentation in this layout.
    var presentation: PresentationMode {
        if layout.isCover { return .coverDialog(origin: coverOrigin, vertical: coverMode == .vertical) }
        return PresentationMode.resolve(view: model.view, layout: layout)
    }

    /// The input deck shows: the layouts with one, when wanted. Open flat upright, only with Follow Pointer (the
    /// fitted picture takes the whole screen otherwise). The laptop pose's deck always shows (it is the keyboard half).
    var showsDeck: Bool {
        switch layout {
        case .duoLaptop: true
        case .duoFlatPortrait: deckWanted && model.view == .followPointer
        case .phonePortrait: deckWanted
        default: false
        }
    }

    /// The window switcher's bar shows: a window is shared (the cover has its own chrome, a sideways phone no room).
    var showsSwitcher: Bool { model.sharesWindow && !layout.isCover && layout != .phoneLandscape }

    /// The deck's mic, and Compose in the controls: the Host takes composed text.
    var offersCompose: Bool { model.offers(.humanText) }

    /// The trackpad that fingers on the picture work, when the whole screen is one (nil: they touch the Mac's screen). Not
    /// on the cover, where they move the picture itself.
    var wholeScreenTouchpad: TrackpadEngine? { model.wholeScreenTouchpad && !layout.isCover ? trackpad : nil }

    /// The 2× button has a fitted picture to magnify (Follow Pointer already is; the cover shows 1:1).
    var canZoom: Bool { if case .fit = presentation { true } else { false } }

    /// The cover's Mac screen size and the dialog spot need the canvas; nil before a picture.
    private var coverMacSize: CGSize? {
        guard let grid = model.grid else { return nil }
        return CoverWindow.macSize(gridWidth: grid.width, gridHeight: grid.height, fullWidth: model.hostDisplayWidth,
                                   canvasPxPerMacPt: model.canvasPxPerMacPt)
    }

    // MARK: Layout changes

    /// The posture or the window changed the layout.
    func layoutChanged(to new: ClientLayout) {
        guard new != layout else { return }
        let t = LayoutTransition.between(layout, new, source: model.source)
        if t.releasesHeldInput { releaseHeldInput() }
        let wasCover = layout.isCover
        layout = new
        model.layout = new
        model.geometryFrozen = new.isCover
        if new.isCover {
            setComposing(false)
        }
        if t.resendsGeometryAfterSettle || wasCover != new.isCover {
            canvas?.resetPaneMeasurement()
        }
        model.applyLayoutDefaultsIfUnchosen(for: new)
    }

    /// The picture pane settled at `size` (the canvas's own half-second debounce).
    func paneSettled(_ size: CGSize) {
        guard !layout.isCover else { return }
        model.paneSettled(size)
    }

    /// The picture's touch (or a pointer's hover or click over it) put the Mac's pointer at (x, y), canvas pixels:
    /// the trackpad deck carries on from there (`adopt`), so its next
    /// click lands where the pointer is now, not where the pad last left it. Not while the pad holds a button, drags
    /// or is switching screens: its own pointer leads then. On the cover, the place is kept above the keyboard.
    func picturePointerPlaced(x: Int, y: Int) {
        if let grid = model.grid, grid.height > 0, let mac = coverMacSize {
            lastTapMacY = CGFloat(y) * mac.height / CGFloat(grid.height)
        }
        guard !trackpad.dragging, trackpad.heldButtons.isEmpty, !trackpad.switching else { return }
        trackpad.adopt(x: x, y: y)
    }

    /// Lift everything held on the Mac: the deck's buttons and drags, the picture's touch, the band's modifiers, the
    /// canvas's keys, and whatever the session still holds.
    func releaseHeldInput() {
        releaseLocalInput()
        model.controller?.releaseHeldInput()
    }

    /// Everything this device's side holds: the deck, the picture's touch and gesture, the band, the canvas's keys.
    func releaseLocalInput() {
        trackpad.releaseAll()
        touch.releaseAll()
        keyboard.releaseAll()
        canvas?.releaseHeldInput()
    }

    // MARK: The cover

    /// The Mac y (points) last tapped on the picture: kept above the keyboard when it comes up on the cover.
    @ObservationIgnored private var lastTapMacY: CGFloat?

    /// The cover opens on the Mac's password field: its screen is locked (HOST_NOTICE or LOCK_STATE) and it isn't
    /// expected to unlock by itself (Auto-Unlock).
    var coverOpensOnPassword: Bool {
        model.macScreenLocked && !(model.autoUnlock?.autoUnlockExpected ?? false)
    }

    func coverGeometryChanged(_ g: CoverGeometry) {
        let first = coverGeometry.display == .zero
        let old = coverGeometry.keyboardTop
        coverGeometry = g
        model.coverPaneMeasured(g.touchable.size)
        if first { return coverHome() }
        // The keyboard came up (or grew): the password field rests on it, or the place last tapped stays above it.
        if let top = g.keyboardTop, old.map({ top < $0 }) ?? true, coverMode == .vertical, let mac = coverMacSize {
            if coverOpensOnPassword {
                coverOrigin = CoverWindow.passwordSpot(mac: mac, display: g.display, touchable: g.touchable,
                                                       keyboardTop: top)
            } else if let tapY = lastTapMacY {
                coverOrigin = CoverWindow.keepVisible(coverOrigin, tapY: tapY, keyboardTop: top)
            }
        }
        clampCover()
    }

    /// Back to the dialog spot (on appearing, on each return, on choosing Vertical), or a locked Mac's password field.
    func coverHome() {
        guard let mac = coverMacSize, coverGeometry.display != .zero else { return }
        let g = coverGeometry
        coverOrigin = coverOpensOnPassword
            ? CoverWindow.passwordSpot(mac: mac, display: g.display, touchable: g.touchable, keyboardTop: g.keyboardTop)
            : CoverWindow.dialogSpot(mac: mac, display: g.display, touchable: g.touchable)
        if coverMode == .vertical { clampCover() }
    }

    /// The Mac locked or unlocked while on the cover: a locked one opens on its password field with the keyboard up
    /// (unless it unlocks by itself).
    func macLockChanged() {
        guard layout.isCover else { return }
        coverHome()
        if coverOpensOnPassword, !typing { setTyping(true) }
    }

    /// The canvas moved the cover's picture.
    func coverMoved(to origin: CGPoint) { coverOrigin = origin }

    private func clampCover() {
        guard let mac = coverMacSize, coverGeometry.display != .zero else { return }
        coverOrigin = coverMode == .vertical
            ? CoverWindow.verticalClamp(coverOrigin, mac: mac, display: coverGeometry.display,
                                        touchable: coverGeometry.touchable, keyboardTop: coverGeometry.keyboardTop)
            : CoverWindow.clamp(coverOrigin, mac: mac, display: coverGeometry.display)
    }

    // MARK: Keyboard

    func setTyping(_ on: Bool) {
        if on { setComposing(false) }
        typing = on
        canvas?.setSoftwareKeyboard(on)
    }

    /// Compose & Send up (it takes the keyboard) or away (the canvas takes the hardware keys back; the draft stays).
    func setComposing(_ on: Bool) {
        guard on != composing else { return }
        if on, typing { setTyping(false) }
        composing = on
        if !on { canvas?.becomeFirstResponder() }
    }

    /// The deck's mic: Compose & Send opens for the keyboard's dictation, or starts Apple's (`deckMicDictates`). While
    /// this device is the Mac's microphone, a tap stops that.
    func deckMicTapped() {
        guard !model.remoteMic.isOn else { return model.remoteMic.stop() }
        setComposing(true)
        if model.deckMicDictates { model.dictation.start() }
    }

    /// The deck's mic held: this device is the Mac's microphone from now on (or not any more).
    func deckMicHeld() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        guard !model.remoteMic.isOn else { return model.remoteMic.stop() }
        model.remoteMic.start()
    }

    // MARK: Windows and zoom

    /// The switcher's next (1) or previous (-1) window: nothing held here goes with it.
    func switchWindow(_ step: Int) {
        guard model.switcher.neighbor(step) != nil else { return }
        releaseHeldInput()
        model.switchWindow(step)
    }

    func toggleZoom() { canvas?.toggleZoom() }

    func zoomChanged(_ on: Bool) { if zoomed != on { zoomed = on } }

    /// The keyboard went down by itself (the KeyBar's Hide Keyboard, a hardware keyboard attached): the Keyboard
    /// toggles follow.
    func softwareKeyboardHidden() {
        if typing { typing = false }
    }
}
