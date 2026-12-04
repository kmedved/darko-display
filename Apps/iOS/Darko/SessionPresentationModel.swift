// darko-display (MIT). How the session is shown on this device right now (UI blueprint §6, §8): the layout the posture
// gives, the picture's `PresentationMode`, the input deck's engines (DuoDerived's `TrackpadEngine` and
// `DirectTouchEngine`, the app's `MacKeyboardEngine`, all sending through the session's `InputGate`; a pointer the
// picture's touch puts down becomes the trackpad's too), and what a layout
// change asks for (`LayoutTransition`): held input released, geometry frozen on the cover and the inner presentation
// kept for the unfold, then a pane-sized request once the layout has settled for half a second.
// M2: the trackpad's push past a screen's edge goes to `MultiScreenModel` (and the deck carries on from the Host's
// answer); the input lease's pause lifts everything held here; the cover opens on a locked Mac's password field
// (unless it is expected to unlock by itself) and keeps the place last tapped above the keyboard; the Mac's full
// display width (HOST_DISPLAY) sizes the cover's Mac. Fable review: the floating capsule's auto-hide
// (`controlsAutoHide`) and what covers it (`controlsCovered`: nothing hides it from under a presentation).
import CoreGraphics
import DarkoCore
import DuoDerived
import Foundation
import Observation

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
    /// The fitted presentation's local zoom kept while on the cover, for the unfold.
    private(set) var savedPresentation: PresentationMode?
    /// The picture is behind the lock: the display link pauses.
    var pictureLocked = false
    /// The Connection sheet is up.
    var showingInfo = false
    /// The floating capsule's auto-hide (iPad, the Duo flat).
    let controlsAutoHide = ControlsAutoHide()

    /// Something is presented over the session, or wants the controls (the Connection popover, All Screens, the
    /// window picker, the keyboard, the app lock): the capsule stays up.
    var controlsCovered: Bool {
        showingInfo || typing || model.multiScreen.showsOverview || model.windowChoices != nil || model.locked
    }

    /// The capsule may hide by itself: a session on screen with nothing presented over it.
    var controlsMayHide: Bool { model.phase == .inSession && !controlsCovered }

    /// The picture's canvas view while one is up (`CanvasView`), for its keyboard and held input.
    @ObservationIgnored weak var canvas: CanvasView?
    @ObservationIgnored private var settleWork: Task<Void, Never>?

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
        // Edge crossing (extras blueprint §3.3): the push asks the session, the Host's answer places the pointer.
        let multiScreen = model.multiScreen
        trackpad.onPushPastEdge = { [weak multiScreen] x, y, w, h in
            multiScreen?.pushPastEdge(x: x, y: y, width: w, height: h) ?? false
        }
        let pad = trackpad
        multiScreen.onSwitchEnded = { [weak pad] point in pad?.switchEnded(at: point) }
        multiScreen.onCrossingSlide = { [weak self] dx, dy in self?.canvas?.crossingSlide(dx: dx, dy: dy) }
        // The input lease paused (a stalled link, or the Mac resyncing): nothing held here survives it.
        model.darko.onInputLeasePaused = { [weak self] _ in self?.inputLeasePaused() }
        model.onReleaseHeldInput = { [weak self] in self?.releaseLocalInput() }
        controlsAutoHide.mayHide = { [weak self] in self?.controlsMayHide ?? false }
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

    /// The cover's Mac screen size and the dialog spot need the canvas; nil before a picture.
    private var coverMacSize: CGSize? {
        guard let grid = model.grid else { return nil }
        return CoverWindow.macSize(gridWidth: grid.width, gridHeight: grid.height, fullWidth: model.hostDisplayWidth,
                                   canvasPxPerMacPt: model.canvasPxPerMacPt)
    }

    // MARK: Layout changes

    /// The posture or the window changed the layout.
    func layoutChanged(to new: ClientLayout) {
        let old = layout
        guard new != old else { return }
        let t = LayoutTransition.between(old, new, source: model.source)
        if t.releasesHeldInput { releaseHeldInput() }
        if t.savesPresentation { savedPresentation = PresentationMode.resolve(view: model.view, layout: old) }
        layout = new
        model.layout = new
        if t.freezesGeometry || new.isCover {
            model.geometryFrozen = true
            settleWork?.cancel()
            typing = false
        }
        if t.restoresPresentation || !new.isCover {
            model.geometryFrozen = false
            savedPresentation = nil
        }
        if t.resendsGeometryAfterSettle { scheduleSettle() }
        model.applyLayoutDefaultsIfUnchosen(for: new)
    }

    /// After `LayoutTransition.settleDelay` without another change, the pane's size goes to the Mac (Fit to Screen).
    private func scheduleSettle() {
        settleWork?.cancel()
        settleWork = Task { [weak self] in
            try? await Task.sleep(for: .seconds(LayoutTransition.settleDelay))
            guard !Task.isCancelled, let self, !self.layout.isCover else { return }
            self.model.paneSettled(self.model.pane)
        }
    }

    /// The picture pane settled at `size` (the canvas's own half-second debounce).
    func paneSettled(_ size: CGSize) {
        guard !layout.isCover else { return }
        model.paneSettled(size)
    }

    /// The picture's touch (or a pointer's hover or click over it) put the Mac's pointer at (x, y), canvas pixels:
    /// the trackpad deck carries on from there (`adopt`; the Mac's own reports are stale from then), so its next
    /// click lands where the pointer is now, not where the pad last left it. Not while the pad holds a button, drags
    /// or is switching screens: its own pointer leads then. On the cover, the place is kept above the keyboard.
    func picturePointerPlaced(x: Int, y: Int) {
        lastTapMacY = CGFloat(y) / max(1, model.canvasPxPerMacPt)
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

    /// The input lease paused (DarkoEngine: no fresh lease, or the Mac's generation changed): the deck, the band's
    /// modifiers and the picture's gesture let go at once (the session lifts the Mac's side). Nothing is replayed.
    func inputLeasePaused() {
        releaseLocalInput()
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
        typing = on
        canvas?.setSoftwareKeyboard(on)
    }

    /// The keyboard went down by itself (the KeyBar's Hide Keyboard, a hardware keyboard attached): the Keyboard
    /// toggles follow (Carbon B.5).
    func softwareKeyboardHidden() {
        if typing { typing = false }
    }
}
