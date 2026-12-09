// darko-display (MIT). The session in each layout (UI blueprint §8):
//
//   .pad, .duoFlatLandscape       the picture full screen, the controls capsule floating over its top
//   .phonePortrait, .duoFlatPortrait   controls, the picture, then (when shown) the input deck: click column |
//                                 trackpad, and the modifier band; every target at least 44 pt
//   .phoneLandscape               the picture, the controls in a column on the right
//   .duoLaptop(fold)              the picture strictly above the fold, controls + deck + band strictly below it,
//                                 nothing that takes a touch in the fold
//   .duoBook(fold)                the picture across both pages (its touch skips the fold), the controls split
//                                 into a capsule per page, clear of the fold; no status bar
//   .duoCover                     DuoDerived's `CoverSessionView` around the picture at one Mac point per point,
//                                 geometry frozen
//
// Every interactive part carries a frame probe (`darkoProbe`), which the app-hosted layout tests read.
//
// M2: the picture pane's size in each layout is one pure function (`pictureSlotSize`), which the connect screen's
// estimate shares, so the handshake asks for the size the session shows (Carbon A.3); over the session, the input
// lease's "Connection paused", Auto-Unlock's notice and Per-Window Aa's minimum-size line; All Screens as a sheet; a
// Mac that locks while on the cover opens on its password field.
// M3: the canvas is Picture in Picture's (its layer, its feeder, its window's scene), and its window's scene puts the
// session's Mac menus in the iPad's menu bar (`MacMenuHub`).
// Carbon Tiers 1–3: All Screens and the cover's host list never show over the app lock (they go as it locks), the
// Session menu's actions are off behind it, the cover opens on a locked Mac's password field even when the session
// starts (or folds) onto one already locked, the phone's stacked capsule keeps the gap from the screen's edges, and
// choosing another Mac in the cover's host list ends this session first (it would otherwise be refused silently);
// the on-screen keyboard's keys go through the session's `MacKeyboardEngine` (the band's latched modifiers apply).
// Fable review: the floating capsule (iPad, the Duo flat) has Hide Controls, and hides itself after 5 s with nothing
// touched while a session runs and nothing is presented (`ControlsAutoHide`; never for VoiceOver, the UI tests or the
// launch fakes); hidden, a small pill at the top corner (`darko.showControls`) brings it back. Touches are only
// watched (`WindowTouchObserver`: a recognizer that fails at once and never cancels or delays one).
import DarkoCore
import DuoDerived
import GlassActCore
import GlassActSession
import SillMenuUI
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

struct SessionContainer: View {
    let presentation: SessionPresentationModel
    /// Tests: lay the picture out for a canvas of this size, with no session.
    var canvasOverride: CGSize?

    @State private var showingCoverHosts = false
    @Environment(\.appLocked) private var appLocked
    private var model: SessionModel { presentation.model }

    var body: some View {
        Group {
            if presentation.layout.isCover {
                // The cover chrome measures the safe area itself and spans the picture past it.
                cover
            } else {
                // The whole display (the fold is in the display's own space); the insets are applied per layout.
                // They are measured, not read off the full-screen reader: a reader that ignores the safe area reports
                // none (iPhone portrait's capsule sat under the clock and the battery). The outer reader keeps to the
                // safe area, the inner one fills the display, and their frames' difference is the inset. The
                // on-screen keyboard is no inset here (the canvas lifts the pointer above it itself).
                GeometryReader { safe in
                    let safeFrame = safe.frame(in: .global)
                    let safeInsets = safe.safeAreaInsets
                    GeometryReader { full in
                        content(size: full.size,
                                insets: Self.insets(safe: safeFrame, full: full.frame(in: .global),
                                                    reported: [safeInsets, full.safeAreaInsets]))
                    }
                    .ignoresSafeArea()
                }
                .ignoresSafeArea(.keyboard)
            }
        }
        .overlay(alignment: .bottom) { banners.padding(.bottom, 24).padding(.horizontal, 16) }
        .animation(.smooth, value: model.darko.inputLeasePaused)
        .animation(.smooth, value: model.autoUnlock?.notice)
        // Never over the app lock: it goes as the lock comes up (`RootRouter` closes the overview too).
        .sheet(isPresented: Binding(get: { model.multiScreen.showsOverview && !appLocked },
                                    set: { if !$0, !appLocked { model.multiScreen.closeOverview() } })) {
            AllScreensSheet(model: model)
        }
        // `initial`: a session that starts (or a fold that lands) on a Mac already locked opens on its password field.
        .onChange(of: model.macScreenLocked, initial: true) { presentation.macLockChanged() }
        .onChange(of: appLocked) { _, locked in if locked { showingCoverHosts = false } }
        .background(Color.black.ignoresSafeArea())
        // Behind the app lock the Session menu has nothing to do here.
        .focusedSceneValue(\.sessionActions, appLocked ? nil : SessionActions(
            showKeyboard: { presentation.setTyping(true) },
            actualSize: { presentation.canvas?.resetZoom() },
            showInfo: { presentation.showingInfo = true }))
        .keyChangedAlert(model: model)
        // One container element: without `.contain` the identifier is pushed down onto the elements inside, where it
        // replaced the banners' own (`darko.unlockNotice`, `darko.windowAaClamp`, `darko.inputPaused`).
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("darko.session")
    }

    /// What the session says over the picture without stopping it: the input lease's pause (never takes a touch),
    /// Auto-Unlock's notice (closes with its button), Per-Window Aa's minimum size.
    @ViewBuilder private var banners: some View {
        VStack(spacing: 10) {
            if let notice = model.autoUnlock?.notice {
                UnlockNoticeBanner(text: notice) { model.autoUnlock?.dismissNotice() }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let clamp = model.windowAaClampNotice {
                SessionStatusBanner(text: clamp, symbol: "arrow.down.right.and.arrow.up.left",
                                    id: "darko.windowAaClamp")
            }
            if model.darko.inputLeasePaused {
                SessionStatusBanner(text: model.darko.inputLeasePauseReason ?? "Connection paused",
                                    symbol: "pause.circle", id: "darko.inputPaused")
                    .transition(.opacity)
            }
        }
    }

    /// The picture pane in each layout (what `PictureSlot` gets): the whole display, less the controls bar, the
    /// input deck and its band, the side column, the safe area and the fold, as the layouts below place them. The
    /// connect screen's estimate is the same (`RootRouter.estimatedPane`), so a new dial asks for this size.
    static func pictureSlotSize(layout: ClientLayout, size: CGSize, insets: EdgeInsets, showsDeck: Bool) -> CGSize {
        switch layout {
        case .pad, .duoFlatLandscape, .duoBook, .duoCover:
            return size
        case .duoFlatPortrait:
            return showsDeck ? stackedPictureSize(size: size, insets: insets, showsDeck: true) : size
        case .phonePortrait:
            return stackedPictureSize(size: size, insets: insets, showsDeck: showsDeck)
        case .phoneLandscape:
            let column = SessionControls.barHeight + 12
            return CGSize(width: max(0, size.width - column - max(insets.trailing, 4) - insets.leading),
                          height: size.height)
        case let .duoLaptop(fold):
            return CGSize(width: size.width, height: max(0, fold.minY))
        }
    }

    /// Controls, picture, deck, band, top to bottom: the deck's and the picture's heights.
    static func stackedHeights(size: CGSize, insets: EdgeInsets, showsDeck: Bool)
        -> (band: CGFloat, deck: CGFloat, picture: CGFloat) {
        let gap = KeyLook.gap
        let width = size.width - 2 * gap
        let bandHeight = showsDeck ? ModifierBand.height(width: width) : 0
        let available = size.height - insets.top - insets.bottom - SessionControls.barHeight - bandHeight - 4 * gap
        let deckHeight = showsDeck ? max(ClickColumn.minHeight(), min(240, available * 0.4)) : 0
        return (bandHeight, deckHeight, max(0, available - deckHeight))
    }

    private static func stackedPictureSize(size: CGSize, insets: EdgeInsets, showsDeck: Bool) -> CGSize {
        CGSize(width: size.width, height: stackedHeights(size: size, insets: insets, showsDeck: showsDeck).picture)
    }

    /// The display's safe-area insets: how far the safe area's frame sits inside the whole display's, or what a
    /// reader reports, whichever is larger on each edge (never less than the real inset).
    static func insets(safe: CGRect, full: CGRect, reported: [EdgeInsets]) -> EdgeInsets {
        var e = EdgeInsets(top: max(0, safe.minY - full.minY), leading: max(0, safe.minX - full.minX),
                           bottom: max(0, full.maxY - safe.maxY), trailing: max(0, full.maxX - safe.maxX))
        for r in reported {
            e.top = max(e.top, r.top)
            e.leading = max(e.leading, r.leading)
            e.bottom = max(e.bottom, r.bottom)
            e.trailing = max(e.trailing, r.trailing)
        }
        return e
    }

    @ViewBuilder
    private func content(size: CGSize, insets: EdgeInsets) -> some View {
        switch presentation.layout {
        case .pad, .duoFlatLandscape:
            floating(size: size, insets: insets)
        case .duoFlatPortrait:
            if presentation.showsDeck { stacked(size: size, insets: insets) } else { floating(size: size, insets: insets) }
        case .phonePortrait:
            stacked(size: size, insets: insets)
        case .phoneLandscape:
            sideColumn(size: size, insets: insets)
        case let .duoLaptop(fold):
            laptop(size: size, fold: fold)
        case let .duoBook(fold):
            book(size: size, fold: fold)
        case .duoCover:
            cover
        }
    }

    // MARK: Layouts

    /// The picture full screen, the capsule floating at the top: hidden after a few idle seconds (or by Hide
    /// Controls), when a small pill at the top corner brings it back.
    private func floating(size: CGSize, insets: EdgeInsets) -> some View {
        let autoHide = presentation.controlsAutoHide
        let top = max(insets.top, 10)
        let side = max(insets.leading, insets.trailing, 12)
        return ZStack(alignment: .top) {
            PictureSlot(presentation: presentation, size: size, canvasOverride: canvasOverride)
            if autoHide.hidden {
                ShowControlsHandle { autoHide.show() }
                    .padding(.top, top)
                    .padding(.horizontal, side)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .transition(.opacity)
            } else {
                SessionControls(model: model, presentation: presentation, onHide: { autoHide.hideNow() })
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { autoHide.capsuleFrame = $0 }
                    .padding(.top, top)
                    .padding(.horizontal, side)
                    .transition(.opacity)
            }
        }
        .frame(width: size.width, height: size.height)
        .background(WindowTouchObserver { autoHide.touchBegan(at: $0) })
        .animation(.easeInOut(duration: 0.2), value: autoHide.hidden)
        .onChange(of: model.phase == .inSession, initial: true) { _, live in autoHide.sessionLive(live) }
        .onChange(of: presentation.controlsCovered) { _, covered in autoHide.presentationChanged(shown: covered) }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
    }

    /// Controls, picture, deck, band: top to bottom.
    private func stacked(size: CGSize, insets: EdgeInsets) -> some View {
        let gap = KeyLook.gap
        let width = size.width - 2 * gap
        let controlsHeight = SessionControls.barHeight
        let heights = Self.stackedHeights(size: size, insets: insets, showsDeck: presentation.showsDeck)
        let bandHeight = heights.band, deckHeight = heights.deck, pictureHeight = heights.picture
        return VStack(spacing: gap) {
            SessionControls(model: model, presentation: presentation)
                .frame(height: controlsHeight)
                // Clear of the screen's edges, as the deck and the band below it.
                .padding(.horizontal, gap)
            PictureSlot(presentation: presentation, size: CGSize(width: size.width, height: pictureHeight),
                        canvasOverride: canvasOverride)
            if presentation.showsDeck {
                InputDeck(presentation: presentation)
                    .frame(width: width, height: deckHeight)
                ModifierBand(keyboard: presentation.keyboard)
                    .frame(width: width, height: bandHeight)
                    .darkoProbe("darko.band")
            }
        }
        .padding(.top, insets.top + gap)
        .padding(.bottom, insets.bottom + gap)
        .frame(width: size.width, height: size.height, alignment: .top)
    }

    /// Phone sideways: the picture, then a column of controls on the right.
    private func sideColumn(size: CGSize, insets: EdgeInsets) -> some View {
        let column = SessionControls.barHeight + 12
        let trailing = max(insets.trailing, 4)
        let leading = insets.leading
        return HStack(spacing: 0) {
            PictureSlot(presentation: presentation,
                        size: Self.pictureSlotSize(layout: .phoneLandscape, size: size, insets: insets,
                                                   showsDeck: false),
                        canvasOverride: canvasOverride)
                .padding(.leading, leading)
            SessionControls(model: model, presentation: presentation, axis: .vertical)
                .frame(width: column)
                .padding(.vertical, max(insets.top, 8))
                .padding(.trailing, trailing)
        }
        .frame(width: size.width, height: size.height)
        .statusBarHidden()
    }

    /// Half open, the fold across: the picture above it, the keyboard half below it.
    private func laptop(size: CGSize, fold: CGRect) -> some View {
        let gap = KeyLook.gap
        let top = max(0, fold.minY)
        let bottom = max(0, size.height - fold.maxY)
        let width = size.width - 2 * gap
        let bandHeight = ModifierBand.height(width: width)
        let controlsHeight = SessionControls.barHeight
        let deckHeight = max(0, bottom - controlsHeight - bandHeight - 4 * gap)
        return VStack(spacing: 0) {
            PictureSlot(presentation: presentation, size: CGSize(width: size.width, height: top),
                        canvasOverride: canvasOverride)
            // The fold: nothing here takes a touch.
            Color.black
                .frame(width: size.width, height: max(0, fold.maxY - top))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            VStack(spacing: gap) {
                SessionControls(model: model, presentation: presentation)
                    .frame(height: controlsHeight)
                InputDeck(presentation: presentation)
                    .frame(width: width, height: deckHeight)
                ModifierBand(keyboard: presentation.keyboard)
                    .frame(width: width, height: bandHeight)
                    .darkoProbe("darko.band")
            }
            .padding(.vertical, gap)
            .frame(width: size.width, height: bottom, alignment: .top)
            .clipped()
        }
        .frame(width: size.width, height: size.height, alignment: .top)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
    }

    /// Half open sideways: the picture across both pages, a capsule on each page, both clear of the fold.
    private func book(size: CGSize, fold: CGRect) -> some View {
        let left = max(0, fold.minX)
        let right = max(0, size.width - fold.maxX)
        return ZStack(alignment: .top) {
            PictureSlot(presentation: presentation, size: size, deadBand: fold, canvasOverride: canvasOverride)
            HStack(spacing: 0) {
                SessionControls(model: model, presentation: presentation, part: .picture)
                    .padding(.horizontal, 12)
                    .frame(width: left)
                Color.clear
                    .frame(width: fold.width)
                    .allowsHitTesting(false)
                SessionControls(model: model, presentation: presentation, part: .session)
                    .padding(.horizontal, 12)
                    .frame(width: right)
            }
            .padding(.top, 10)
        }
        .frame(width: size.width, height: size.height)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
    }

    /// Folded shut: the cover display's chrome around the 1:1 picture.
    private var cover: some View {
        @Bindable var presentation = presentation
        return CoverSessionView(mode: $presentation.coverMode, typing: Binding(
            get: { presentation.typing }, set: { presentation.setTyping($0) }),
                                onHome: { presentation.coverHome() },
                                showHosts: { showingCoverHosts = true },
                                geometryChanged: { presentation.coverGeometryChanged($0) }) { g in
            PictureSlot(presentation: presentation, size: g.display, canvasOverride: canvasOverride)
        }
        .overlay(alignment: .topLeading) {
            // Where the strip is (the same `CoverStripLayout.place` the chrome uses), once the chrome has measured.
            let g = presentation.coverGeometry
            if g.display != .zero {
                let place = CoverStripLayout.place(display: g.display, stripOnRight: g.stripOnRight,
                                                   keyboardTop: g.keyboardTop,
                                                   systemEnd: CoverStripLayout.reservedSystemBottom,
                                                   bottomRegionTop: nil)
                Color.clear
                    .frame(width: place.frame.width, height: place.frame.height)
                    .allowsHitTesting(false)
                    .darkoProbe("darko.coverStrip")
                    .position(x: place.frame.midX - g.touchable.minX, y: place.frame.midY - g.touchable.minY)
            }
        }
        .sheet(isPresented: Binding(get: { showingCoverHosts && !appLocked },
                                    set: { if !$0 { showingCoverHosts = false } })) {
            NavigationStack {
                VStack(spacing: 0) {
                    Button("Disconnect from “\(model.sessionName)”", systemImage: "xmark", role: .destructive) {
                        showingCoverHosts = false
                        model.disconnect()
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .buttonStyle(.glass)
                    .padding()
                    // Another Mac (or this one again) while this session is up: this one ends first, then the
                    // chosen one dials (its progress shows on the cover's own list once this sheet is gone).
                    CoverHostList(model: model, leaveCurrent: {
                        showingCoverHosts = false
                        model.endForSwitch()
                    })
                }
            }
            .presentationDetents([.large])
        }
    }
}

// MARK: - The picture

/// The picture pane: the live canvas when a session has one, black otherwise (and in tests). Its probe marks where the
/// picture is: the fitted picture's rectangle, or the whole pane when it fills it (Follow Pointer, the cover).
struct PictureSlot: View {
    let presentation: SessionPresentationModel
    let size: CGSize
    var deadBand: CGRect?
    var canvasOverride: CGSize?
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let model = presentation.model
        let canvas = canvasOverride ?? model.grid.map { CGSize(width: $0.width, height: $0.height) }
            ?? CGSize(width: 1920, height: 1080)
        let probe = Self.pictureFrame(presentation: presentation.presentation, canvas: canvas, in: size,
                                      screenScale: displayScale)
        ZStack(alignment: .topLeading) {
            if canvasOverride == nil, let controller = model.controller, let grid = model.grid {
                CanvasRepresentable(presentation: presentation, controller: controller, grid: grid,
                                    generation: model.gridGeneration, deadBand: deadBand)
                    .accessibilityLabel("Screen of \(model.sessionName)")
                    .accessibilityAddTraits(.allowsDirectInteraction)
                    .accessibilityHint("Touches go to the Mac.")
            } else {
                Color.black
            }
            Color.clear
                .frame(width: probe.width, height: probe.height)
                .allowsHitTesting(false)
                .darkoProbe("darko.picture")
                .position(x: probe.midX, y: probe.midY)
        }
        .frame(width: size.width, height: size.height)
        .darkoProbe("darko.pictureSlot", interactive: false)
        .clipped()
        .overlay {
            if let notice = model.hostNotice { HostNoticeCard(text: notice).padding(24) }
        }
        .animation(.smooth, value: model.hostNotice)
    }

    /// Where the picture is in a pane of `size`.
    static func pictureFrame(presentation: DarkoCore.PresentationMode, canvas: CGSize, in size: CGSize,
                             screenScale: CGFloat) -> CGRect {
        switch presentation {
        case .fit:
            PictureFit.frame(canvasWidth: Int(canvas.width), canvasHeight: Int(canvas.height), in: size,
                             screenScale: screenScale)
        case .follow, .coverDialog:
            CGRect(origin: .zero, size: size)
        }
    }
}

/// The canvas in SwiftUI, wired to the session's presentation (its mode, the cover's place, the deck's pointer).
struct CanvasRepresentable: UIViewRepresentable {
    let presentation: SessionPresentationModel
    let controller: ViewerController
    let grid: TileGrid
    let generation: Int
    var deadBand: CGRect?

    final class Coordinator {
        var generation = 0
        /// The session's Picture in Picture, which shows this canvas's layer.
        weak var pip: DarkoPictureInPicture?
        /// The session's Mac menus, in the iPad's menu bar while this canvas is in a window.
        weak var menus: MacMenuModel?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> CanvasView {
        let model = presentation.model
        let view = CanvasView(controller: controller, grid: grid, sink: model.inputGate, touch: presentation.touch)
        let presentation = self.presentation
        view.onSizeSettled = { [weak presentation] size in presentation?.paneSettled(size) }
        view.onCoverOriginChanged = { [weak presentation] origin in presentation?.coverMoved(to: origin) }
        let trackpad = presentation.trackpad
        // The Mac's full display width (HOST_DISPLAY) sets the deck's speed and the scroll's scale (Carbon B.4).
        trackpad.setCanvas(width: grid.width, height: grid.height, fullWidth: model.hostDisplayWidth)
        view.fullWidth = model.hostDisplayWidth
        trackpad.onPointer = { [weak view] x, y in view?.showLocalPointer(x: x, y: y) }
        view.onHostCursor = { [weak trackpad] x, y in trackpad?.hostPointer(x: x, y: y) }
        // A tap or drag on the picture, or a pointer's hover or click, moved the pointer: the deck carries on there.
        view.onPointerPlaced = { [weak presentation] x, y in presentation?.picturePointerPlaced(x: x, y: y) }
        view.onSoftwareKeyboardHidden = { [weak presentation] in presentation?.softwareKeyboardHidden() }
        // The on-screen keyboard's keys go through the session's keyboard, so the band's latched ⌘ ⌥ ⌃ ⇧ apply.
        let keys = presentation.keyboard
        view.onSoftwareKey = { [weak keys] code, down, flags in keys?.softwareKey(code: code, down: down, flags: flags) }
        view.onDisplayRefresh = { [weak model] hz in model?.noteDisplayRefresh(hz) }
        context.coordinator.generation = generation
        presentation.canvas = view
        apply(to: view)
        view.startPresenting()
        // Picture in Picture shows this canvas (its layer, its feeder) and watches its window's scene; the iPad's menu
        // bar shows the Mac's menus of the session in the app's one window (MacMenuHub).
        let pip = model.pip
        let menus = model.menus.model
        view.onWindowSceneChanged = { [weak pip, weak menus] scene in
            pip?.sceneChanged(scene)
            if let menus { MacMenuHub.shared.session(menus, scene: scene.map(ObjectIdentifier.init)) }
        }
        context.coordinator.pip = pip
        context.coordinator.menus = menus
        pip.attach(canvas: view)
        return view
    }

    func updateUIView(_ view: CanvasView, context: Context) {
        if context.coordinator.generation != generation {
            context.coordinator.generation = generation
            view.reconfigure(grid: grid)
            presentation.trackpad.setCanvas(width: grid.width, height: grid.height,
                                            fullWidth: presentation.model.hostDisplayWidth)
        }
        apply(to: view)
    }

    private func apply(to view: CanvasView) {
        let model = presentation.model
        view.presentation = presentation.presentation
        view.canvasPxPerMacPt = model.canvasPxPerMacPt
        view.coverTouchable = presentation.coverGeometry.touchable
        view.coverKeyboardTop = presentation.coverGeometry.keyboardTop
        view.deadBand = deadBand
        view.hidesPicture = model.darko.shouldHidePictureUntilExactKeyframe
        view.paused = presentation.pictureLocked
        // A Host that takes scroll phases (Glass Act's `WireCaps.scrollPhases`): touch and the deck scroll as gestures.
        presentation.touch.sendsScrollPhases = model.sendsScrollPhases
        presentation.trackpad.sendsScrollPhases = model.sendsScrollPhases
        if view.fullWidth != model.hostDisplayWidth {
            view.fullWidth = model.hostDisplayWidth
            presentation.trackpad.setCanvas(width: grid.width, height: grid.height, fullWidth: model.hostDisplayWidth)
        }
    }

    static func dismantleUIView(_ view: CanvasView, coordinator: Coordinator) {
        view.releaseHeldInput()
        coordinator.pip?.detach(canvas: view)
        if let menus = coordinator.menus { MacMenuHub.shared.session(menus, scene: nil) }
        view.stopPresenting()
    }
}

// MARK: - The input deck

/// Click column | trackpad (DuoDerived's engines; the app's views).
struct InputDeck: View {
    let presentation: SessionPresentationModel

    var body: some View {
        GeometryReader { geo in
            let gap = KeyLook.gap
            let column = max(KeyLook.minTouch, min(80, geo.size.width * 0.18))
            HStack(spacing: gap) {
                ClickColumn(pad: presentation.trackpad)
                    .frame(width: column, height: geo.size.height)
                    .darkoProbe("darko.clickColumn")
                TrackpadView(engine: presentation.trackpad)
                    .frame(width: max(0, geo.size.width - column - gap), height: geo.size.height)
                    .darkoProbe("darko.trackpad")
            }
        }
    }
}

// MARK: - Frame probes

/// A view's frame for the layout tests: an empty, untouchable UIView behind the view, which the tests find in the
/// hosting view's hierarchy. Not an accessibility element (UI tests see only the real controls). Debug builds only.
final class DarkoProbeView: UIView {
    var probeID = ""
    /// The view takes touches (the fold must stay clear of these).
    var interactive = true

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }
}

struct DarkoProbe: UIViewRepresentable {
    let id: String
    let interactive: Bool

    func makeUIView(context: Context) -> DarkoProbeView {
        let v = DarkoProbeView()
        v.probeID = id
        v.interactive = interactive
        return v
    }

    func updateUIView(_ v: DarkoProbeView, context: Context) {
        v.probeID = id
        v.interactive = interactive
    }
}

extension View {
    /// Marks this view's frame for the layout tests (Debug builds only).
    @ViewBuilder func darkoProbe(_ id: String, interactive: Bool = true) -> some View {
        #if DEBUG
        background(DarkoProbe(id: id, interactive: interactive).allowsHitTesting(false))
        #else
        self
        #endif
    }
}

// MARK: - The floating capsule's auto-hide

/// The floating capsule (iPad, the Duo flat) hides itself after `delay` with nothing touched outside it, while a
/// session runs and nothing is presented over it (`mayHide`); a touch on the picture starts the clock again, a touch
/// on the capsule stops it (its menus may be open) until the next touch on the picture. Hide Controls hides it at
/// once, whatever `enabled` says. Never armed while VoiceOver or Switch Control runs (the controls would vanish from
/// under them), nor for the UI tests and the launch fakes (`enabledForLaunch`).
@MainActor @Observable
final class ControlsAutoHide {
    static let defaultDelay: Duration = .seconds(5)

    /// The capsule is put away (the pill shows instead).
    private(set) var hidden = false
    /// Hides by itself after `delay` (off: only Hide Controls hides it).
    @ObservationIgnored var enabled: Bool
    @ObservationIgnored var delay: Duration = ControlsAutoHide.defaultDelay
    /// Whether it may hide now: in a session, nothing presented, the app lock open (`SessionPresentationModel`).
    @ObservationIgnored var mayHide: () -> Bool = { false }
    /// An assistive technology that needs the controls on screen is running.
    @ObservationIgnored var assistiveTechnologyRunning: () -> Bool = {
        UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning
    }
    /// The capsule's frame in the window: a touch there isn't idle time on the picture.
    @ObservationIgnored var capsuleFrame: CGRect = .null
    /// The idle clock is running.
    @ObservationIgnored private(set) var armed = false
    @ObservationIgnored private var live = false
    @ObservationIgnored private var timer: Task<Void, Never>?

    init(enabled: Bool = ControlsAutoHide.enabledForLaunch()) {
        self.enabled = enabled
    }

    /// Off under the unit and UI tests (`XCTestConfigurationFilePath`, `--uitesting`, `-DarkoNoLock`, `-DarkoLayout`)
    /// and the DEBUG launch fakes (`--darko-fake-…`): their screens must keep the controls where they look for them.
    nonisolated static func enabledForLaunch(arguments: [String] = ProcessInfo.processInfo.arguments,
                                             environment: [String: String] = ProcessInfo.processInfo.environment)
        -> Bool {
        if environment["XCTestConfigurationFilePath"] != nil { return false }
        let off: Set<String> = ["--uitesting", "-DarkoNoLock", "-DarkoLayout"]
        return !arguments.contains { off.contains($0) || $0.hasPrefix("--darko-fake") }
    }

    /// The session came up (the capsule shows, the clock starts) or ended (it shows, and stays).
    func sessionLive(_ on: Bool) {
        live = on
        hidden = false
        if on { arm() } else { disarm() }
    }

    /// The pill was tapped (or something needs the capsule): it shows, and the clock starts again.
    func show() {
        hidden = false
        arm()
    }

    /// Hide Controls.
    func hideNow() {
        disarm()
        hidden = true
    }

    /// Something was presented over the session (the Connection popover, All Screens, the window picker, the
    /// keyboard, the lock): the capsule shows and waits; once it closes, the clock starts again.
    func presentationChanged(shown: Bool) {
        if shown {
            hidden = false
            disarm()
        } else {
            arm()
        }
    }

    /// A touch went down in the window at `point` (window coordinates): on the capsule it stops the clock, anywhere
    /// else it starts it again.
    func touchBegan(at point: CGPoint) {
        guard !hidden else { return }
        if !capsuleFrame.isNull, capsuleFrame.contains(point) { disarm() } else { arm() }
    }

    /// The clock ran out: hidden if it still may.
    func fire() {
        armed = false
        timer = nil
        guard enabled, live, !hidden, mayHide(), !assistiveTechnologyRunning() else { return }
        hidden = true
    }

    private func arm() {
        timer?.cancel()
        timer = nil
        armed = false
        guard enabled, live, !assistiveTechnologyRunning() else { return }
        armed = true
        let wait = self.delay
        timer = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            self?.fire()
        }
    }

    private func disarm() {
        timer?.cancel()
        timer = nil
        armed = false
    }
}

/// The hidden capsule's way back: a small glass pill (a 44 pt target) at the top corner.
struct ShowControlsHandle: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.down")
                .font(.footnote.weight(.semibold))
                .frame(width: 30, height: 30)
                .glassEffect(.regular, in: .circle)
        }
        .buttonStyle(.plain)
        .frame(width: KeyLook.minTouch, height: KeyLook.minTouch)
        .contentShape(.rect)
        .accessibilityLabel("Show Controls")
        .accessibilityIdentifier("darko.showControls")
        .darkoProbe("darko.control.showControls")
    }
}

/// Watches every touch that goes down in this view's window (`onTouch`, in window coordinates) without taking part:
/// its recognizer fails at once, never cancels or delays a touch, and never prevents another recognizer.
struct WindowTouchObserver: UIViewRepresentable {
    let onTouch: @MainActor (CGPoint) -> Void

    final class Anchor: UIView {
        var onTouch: (@MainActor (CGPoint) -> Void)?
        private var recognizer: PassiveTouchRecognizer?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            guard let window else { return }
            let recognizer = PassiveTouchRecognizer { [weak self] point in self?.onTouch?(point) }
            window.addGestureRecognizer(recognizer)
            self.recognizer = recognizer
        }

        func detach() {
            guard let recognizer else { return }
            recognizer.view?.removeGestureRecognizer(recognizer)
            self.recognizer = nil
        }
    }

    func makeUIView(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.isUserInteractionEnabled = false
        anchor.isAccessibilityElement = false
        anchor.accessibilityElementsHidden = true
        anchor.onTouch = onTouch
        return anchor
    }

    func updateUIView(_ anchor: Anchor, context: Context) { anchor.onTouch = onTouch }

    static func dismantleUIView(_ anchor: Anchor, coordinator: ()) { anchor.detach() }
}

/// A recognizer that only reports where a touch went down, then fails (so it recognizes nothing).
final class PassiveTouchRecognizer: UIGestureRecognizer {
    private let began: @MainActor (CGPoint) -> Void

    init(began: @escaping @MainActor (CGPoint) -> Void) {
        self.began = began
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if let touch = touches.first { began(touch.location(in: nil)) }
        state = .failed
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}
