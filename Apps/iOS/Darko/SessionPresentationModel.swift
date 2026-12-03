// darko-display (MIT). How the session is shown on this device right now (UI blueprint §6, §8): the layout the posture
// gives, the picture's `PresentationMode`, the input deck's engines (DuoDerived's `TrackpadEngine` and
// `DirectTouchEngine`, the app's `MacKeyboardEngine`, all sending through the session's `InputGate`), and what a layout
// change asks for (`LayoutTransition`): held input released, geometry frozen on the cover and the inner presentation
// kept for the unfold, then a pane-sized request once the layout has settled for half a second.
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
        return CoverWindow.macSize(gridWidth: grid.width, gridHeight: grid.height, fullWidth: nil,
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

    /// Lift everything held on the Mac: the deck's buttons and drags, the picture's touch, the band's modifiers, the
    /// canvas's keys, and whatever the session still holds.
    func releaseHeldInput() {
        trackpad.releaseAll()
        touch.releaseAll()
        keyboard.releaseAll()
        canvas?.releaseHeldInput()
        model.controller?.releaseHeldInput()
    }

    // MARK: The cover

    func coverGeometryChanged(_ g: CoverGeometry) {
        let first = coverGeometry.display == .zero
        coverGeometry = g
        if first { coverHome() } else { clampCover() }
    }

    /// Back to the dialog spot (on appearing, on each return, on choosing Vertical).
    func coverHome() {
        guard let mac = coverMacSize, coverGeometry.display != .zero else { return }
        coverOrigin = CoverWindow.dialogSpot(mac: mac, display: coverGeometry.display,
                                             touchable: coverGeometry.touchable)
        if coverMode == .vertical { clampCover() }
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
}
