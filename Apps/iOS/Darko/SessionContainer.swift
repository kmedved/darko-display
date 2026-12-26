// darko-display (MIT). The session in each layout:
//
//   .pad, .duoFlatLandscape       the picture full screen, the controls capsule floating over its top
//   .phonePortrait, .duoFlatPortrait   controls, the picture, then (when shown) the input deck: click column |
//                                 trackpad (the other way round left-handed), and the modifier band
//   .phoneLandscape               the picture, the controls in a column on the right
//   .duoLaptop(fold)              the picture strictly above the fold, controls + deck + band strictly below it
//   .duoBook(fold)                the picture across both pages (its touch skips the fold), a capsule per page
//   .duoCover                     DuoDerived's `CoverSessionView` around the picture at one Mac point per point
//
// While a window is shared the switcher's bar goes under the picture (over its foot in the first row above, under the
// fold in the laptop pose); Stop Agent and the microphone's Stop Mic go over its top (`PicturePills`); Compose & Send over
// the foot of the whole, above the keyboard.
//
// Nothing in a fold takes a touch, every target is at least 44 pt, and every interactive part carries a frame probe
// (`darkoProbe`), which the app-hosted layout tests read.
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
    @State private var dropPicker: FileDropPicker?
    @State private var coverDropPicker: FileDropPicker?
    @Environment(\.appLocked) private var appLocked
    private var model: SessionModel { presentation.model }

    var body: some View {
        Group {
            if presentation.layout.isCover {
                // The cover chrome measures the safe area itself and spans the picture past it.
                cover
            } else {
                // The whole display (the fold is in the display's own space); the insets are applied per layout. The
                // on-screen keyboard is no inset here (the canvas lifts the pointer above it itself).
                WholeDisplayReader { display, insets in content(size: display.size, insets: insets) }
                    .ignoresSafeArea(.keyboard)
            }
        }
        .overlay(alignment: .bottom) { foot }
        .modifier(FileDropPickers(sender: model.fileDrop, picker: $dropPicker))
        .animation(.smooth, value: model.darko.inputLeasePaused)
        .animation(.smooth, value: model.autoUnlock?.notice)
        .animation(.smooth, value: model.remoteMic.notice)
        .animation(.smooth, value: presentation.composing)
        // Never over the app lock: it goes as the lock comes up (`RootRouter` closes the overview too).
        .sheet(isPresented: Binding(get: { model.multiScreen.showsOverview && !appLocked },
                                    set: { if !$0, !appLocked { model.multiScreen.closeOverview() } })) {
            AllScreensSheet(model: model)
        }
        // `initial`: a session that starts (or a fold that lands) on a Mac already locked opens on its password field.
        .onChange(of: model.macScreenLocked, initial: true) { presentation.macLockChanged() }
        .onChange(of: appLocked) { _, locked in
            if locked {
                showingCoverHosts = false
                dropPicker = nil
                coverDropPicker = nil
            }
        }
        // Another window, or the display: whole again.
        .onChange(of: model.source) { presentation.canvas?.resetZoom() }
        .onDisappear {
            presentation.setComposing(false)
            presentation.zoomChanged(false)
        }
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

    /// The banners, and Compose & Send under them (above the keyboard: this is inside its safe area). In the laptop
    /// pose Compose & Send has its place under the fold (`laptop`), in the book pose the right page.
    private var foot: some View {
        let fold: CGRect? = if case let .duoBook(fold) = presentation.layout { fold } else { nil }
        return VStack(spacing: 10) {
            banners.padding(.horizontal, 16)
            if !appLocked && model.fileDrop.hasBanner {
                FileDropBanners(sender: model.fileDrop, connected: true, offered: model.offersFileDrop)
                    .padding(.horizontal, 16)
                    .padding(.leading, fold?.maxX ?? 0)
            }
            if presentation.composing, !presentation.layout.isLaptop {
                ComposeBar(presentation: presentation)
                    .padding(.horizontal, KeyLook.gap)
                    .padding(.leading, fold?.maxX ?? 0)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.bottom, presentation.composing ? KeyLook.gap : 24 + floatingSwitcherHeight)
    }

    /// What the switcher takes of the picture's foot where it floats over it.
    private var floatingSwitcherHeight: CGFloat {
        presentation.showsSwitcher && !presentation.showsDeck && presentation.layout != .phonePortrait
            ? SessionControls.barHeight : 0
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
            if let notice = model.remoteMic.notice {
                SessionStatusBanner(text: notice, symbol: "mic.slash", id: "darko.remoteMicNotice")
                    .transition(.opacity)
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
    /// connect screen's estimate is the same (`RootRouter.estimatedPane`), so a new dial asks for this size. (A shared
    /// window's switcher takes a row more: no display is asked for then.)
    static func pictureSlotSize(layout: ClientLayout, size: CGSize, insets: EdgeInsets, showsDeck: Bool) -> CGSize {
        switch layout {
        case .pad, .duoFlatLandscape, .duoBook, .duoCover:
            return size
        case .duoFlatPortrait:
            return showsDeck ? stackedPictureSize(size: size, insets: insets, showsDeck: true) : size
        case .phonePortrait:
            return stackedPictureSize(size: size, insets: insets, showsDeck: showsDeck)
        case .phoneLandscape:
            return CGSize(width: max(0, size.width - sideColumnWidth - max(insets.trailing, 4) - insets.leading),
                          height: size.height)
        case let .duoLaptop(fold):
            return CGSize(width: size.width, height: max(0, fold.minY))
        }
    }

    /// The phone's column of controls, sideways.
    private static let sideColumnWidth = SessionControls.barHeight + 12

    /// Controls, picture, the window switcher, deck, band, top to bottom: the deck's and the picture's heights.
    static func stackedHeights(size: CGSize, insets: EdgeInsets, showsDeck: Bool, showsSwitcher: Bool = false)
        -> (band: CGFloat, deck: CGFloat, picture: CGFloat) {
        let gap = KeyLook.gap
        let width = size.width - 2 * gap
        let bandHeight = showsDeck ? ModifierBand.height(width: width) : 0
        let switcherHeight = showsSwitcher ? SessionControls.barHeight + gap : 0
        let available = size.height - insets.top - insets.bottom - SessionControls.barHeight - switcherHeight
            - bandHeight - 4 * gap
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
                SessionControls(model: model, presentation: presentation, dropPicker: $dropPicker, onHide: { autoHide.hideNow() })
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { autoHide.capsuleFrame = $0 }
                    .padding(.top, top)
                    .padding(.horizontal, side)
                    .transition(.opacity)
                if presentation.showsSwitcher, !presentation.composing {
                    WindowSwitcherBar(presentation: presentation)
                        .padding(.horizontal, side)
                        .padding(.bottom, max(insets.bottom, 10))
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .transition(.opacity)
                }
            }
            PicturePills(model: model)
                .padding(.top, top + SessionControls.barHeight + 10)
        }
        .frame(width: size.width, height: size.height)
        .background(WindowTouchObserver { autoHide.touchBegan(at: $0) })
        .animation(.easeInOut(duration: 0.2), value: autoHide.hidden)
        .onChange(of: model.phase == .inSession, initial: true) { _, live in autoHide.sessionLive(live) }
        .onChange(of: presentation.controlsCovered) { _, covered in autoHide.presentationChanged(shown: covered) }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
    }

    /// Controls, picture, window switcher, deck, band: top to bottom.
    private func stacked(size: CGSize, insets: EdgeInsets) -> some View {
        let gap = KeyLook.gap
        let heights = Self.stackedHeights(size: size, insets: insets, showsDeck: presentation.showsDeck,
                                          showsSwitcher: presentation.showsSwitcher)
        return VStack(spacing: gap) {
            SessionControls(model: model, presentation: presentation, dropPicker: $dropPicker)
                .frame(height: SessionControls.barHeight)
                // Clear of the screen's edges, as the deck and the band below it.
                .padding(.horizontal, gap)
            PictureSlot(presentation: presentation, size: CGSize(width: size.width, height: heights.picture),
                        canvasOverride: canvasOverride)
                .overlay(alignment: .top) { PicturePills(model: model).padding(.top, gap) }
            switcherRow(width: size.width - 2 * gap)
            if presentation.showsDeck {
                deckAndBand(width: size.width - 2 * gap, deckHeight: heights.deck, bandHeight: heights.band)
            }
        }
        .padding(.top, insets.top + gap)
        .padding(.bottom, insets.bottom + gap)
        .frame(width: size.width, height: size.height, alignment: .top)
    }

    /// The window switcher in a row of its own: empty while Compose & Send lies over it (`foot`), so the picture stays
    /// put.
    @ViewBuilder private func switcherRow(width: CGFloat) -> some View {
        if presentation.showsSwitcher {
            Group {
                if presentation.composing, !presentation.layout.isLaptop {
                    Color.clear
                } else {
                    WindowSwitcherBar(presentation: presentation)
                }
            }
            .frame(width: width, height: SessionControls.barHeight)
        }
    }

    /// The input deck, and the modifier band under it.
    @ViewBuilder private func deckAndBand(width: CGFloat, deckHeight: CGFloat, bandHeight: CGFloat) -> some View {
        InputDeck(presentation: presentation)
            .frame(width: width, height: deckHeight)
        ModifierBand(keyboard: presentation.keyboard)
            .frame(width: width, height: bandHeight)
            .darkoProbe("darko.band")
    }

    /// Phone sideways: the picture, then a column of controls on the right.
    private func sideColumn(size: CGSize, insets: EdgeInsets) -> some View {
        HStack(spacing: 0) {
            PictureSlot(presentation: presentation,
                        size: Self.pictureSlotSize(layout: .phoneLandscape, size: size, insets: insets,
                                                   showsDeck: false),
                        canvasOverride: canvasOverride)
                .overlay(alignment: .top) { PicturePills(model: model).padding(.top, max(insets.top, 8)) }
                .padding(.leading, insets.leading)
            SessionControls(model: model, presentation: presentation, dropPicker: $dropPicker, axis: .vertical)
                .frame(width: Self.sideColumnWidth)
                .padding(.vertical, max(insets.top, 8))
                .padding(.trailing, max(insets.trailing, 4))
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
        let rows = 1 + (presentation.showsSwitcher ? 1 : 0) + (presentation.composing ? 1 : 0)
        let deckHeight = max(0, bottom - CGFloat(rows) * (SessionControls.barHeight + gap) - bandHeight - 3 * gap)
        return VStack(spacing: 0) {
            PictureSlot(presentation: presentation, size: CGSize(width: size.width, height: top),
                        canvasOverride: canvasOverride)
                .overlay(alignment: .top) { PicturePills(model: model).padding(.top, 10) }
            // The fold: nothing here takes a touch.
            Color.black
                .frame(width: size.width, height: max(0, fold.maxY - top))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            VStack(spacing: gap) {
                // First under the fold: the keyboard covers the rows below it.
                if presentation.composing {
                    ComposeBar(presentation: presentation)
                        .frame(width: width, height: SessionControls.barHeight, alignment: .top)
                        .zIndex(1)
                }
                SessionControls(model: model, presentation: presentation, dropPicker: $dropPicker)
                    .frame(height: SessionControls.barHeight)
                switcherRow(width: width)
                deckAndBand(width: width, deckHeight: deckHeight, bandHeight: bandHeight)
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
            HStack(alignment: .top, spacing: 0) {
                VStack(spacing: 10) {
                    SessionControls(model: model, presentation: presentation, dropPicker: $dropPicker, part: .picture)
                    PicturePills(model: model)
                    if presentation.showsSwitcher {
                        Spacer()
                        WindowSwitcherBar(presentation: presentation)
                    }
                }
                .padding(.horizontal, 12)
                .frame(width: left)
                Color.clear
                    .frame(width: fold.width)
                    .allowsHitTesting(false)
                SessionControls(model: model, presentation: presentation, dropPicker: $dropPicker, part: .session)
                    .padding(.horizontal, 12)
                    .frame(width: right)
            }
            .padding(.vertical, 10)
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
        .overlay(alignment: .top) { PicturePills(model: model) }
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
                                    set: { if !$0 { showingCoverHosts = false } }), onDismiss: {
            if !appLocked { dropPicker = coverDropPicker }
            coverDropPicker = nil
        }) {
            NavigationStack {
                VStack(spacing: 0) {
                    Button("Disconnect from “\(model.sessionName)”", systemImage: "xmark", role: .destructive) {
                        showingCoverHosts = false
                        model.disconnect()
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .buttonStyle(.glass)
                    .padding()
                    if model.offersFileDrop {
                        FileDropMenu { picker in
                            coverDropPicker = picker
                            showingCoverHosts = false
                        }
                        .disabled(model.fileDrop.progress != nil)
                        .frame(minHeight: KeyLook.minTouch)
                    }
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

/// The whole display and its safe-area insets. They are measured, since a reader that ignores the safe area may report
/// none: the outer reader keeps to the safe area, and the inner one fills the display.
struct WholeDisplayReader<Content: View>: View {
    @ViewBuilder let content: (GeometryProxy, EdgeInsets) -> Content

    var body: some View {
        GeometryReader { safe in
            let safeFrame = safe.frame(in: .global)
            let safeInsets = safe.safeAreaInsets
            GeometryReader { full in
                content(full, SessionContainer.insets(safe: safeFrame, full: full.frame(in: .global),
                                                      reported: [safeInsets, full.safeAreaInsets]))
            }
            .ignoresSafeArea()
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
        // The Mac's full display width (HOST_DISPLAY) sets the deck's speed and the scroll's scale.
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
        // Off this turn: SwiftUI may be updating the view that shows it.
        view.onZoomChanged = { [weak presentation] on in
            DispatchQueue.main.async { MainActor.assumeIsolated { presentation?.zoomChanged(on) } }
        }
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
        let pad = presentation.wholeScreenTouchpad
        if view.touchpad !== pad {
            presentation.releaseHeldInput()
            view.touchpad = pad
        }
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

/// Click column | trackpad (DuoDerived's engines; the app's views), or the other way round for the left hand. The mic
/// is in the trackpad's outer top corner: a tap composes text for the Mac, a hold makes this device the Mac's microphone.
struct InputDeck: View {
    let presentation: SessionPresentationModel

    var body: some View {
        let hand = DeckHandedness(leftHanded: presentation.model.leftHandedDeck)
        GeometryReader { geo in
            let gap = KeyLook.gap
            let column = max(KeyLook.minTouch, min(80, geo.size.width * 0.18))
            HStack(spacing: gap) {
                if hand.clicksFirst { clicks(width: column, height: geo.size.height) }
                TrackpadView(engine: presentation.trackpad)
                    .frame(width: max(0, geo.size.width - column - gap), height: geo.size.height)
                    .darkoProbe("darko.trackpad")
                    .overlay(alignment: hand.clicksFirst ? .topTrailing : .topLeading) {
                        if presentation.offersCompose { mic }
                    }
                if !hand.clicksFirst { clicks(width: column, height: geo.size.height) }
            }
        }
    }

    private func clicks(width: CGFloat, height: CGFloat) -> some View {
        ClickColumn(pad: presentation.trackpad)
            .frame(width: width, height: height)
            .darkoProbe("darko.clickColumn")
    }

    /// How long a hold on the mic is.
    static let micHoldSeconds = 0.45

    private var mic: some View {
        let on = presentation.model.remoteMic.isOn
        return Image(systemName: on ? "mic.fill" : "mic")
            .font(.system(size: KeyLook.glyphSize))
            .foregroundStyle(on ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            .frame(width: KeyLook.minTouch, height: KeyLook.minTouch)
            .contentShape(.rect)
            // One or the other: lifting after a hold is no tap.
            .gesture(LongPressGesture(minimumDuration: Self.micHoldSeconds)
                .onEnded { _ in presentation.deckMicHeld() }
                .exclusively(before: TapGesture().onEnded { presentation.deckMicTapped() }))
            .accessibilityElement()
            .accessibilityLabel(on ? "Stop Mac Mic" : "Dictate to the Mac")
            .accessibilityHint(on ? "The Mac hears this device." : "Opens Compose and Send.")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { presentation.deckMicTapped() }
            .accessibilityActions {
                if !on, presentation.model.offers(.remoteMic) { Button("Use as Mac Mic") { presentation.deckMicHeld() } }
            }
            .accessibilityIdentifier("darko.deckMic")
            .darkoProbe("darko.deckMic")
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
    /// The capsule is put away (the pill shows instead).
    private(set) var hidden = false
    /// Hides by itself after `delay` (off: only Hide Controls hides it).
    @ObservationIgnored var enabled: Bool
    @ObservationIgnored var delay: TimeInterval = 5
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
    private func fire() {
        armed = false
        guard enabled, live, !hidden, mayHide(), !assistiveTechnologyRunning() else { return }
        hidden = true
    }

    private func arm() {
        disarm()
        guard enabled, live, !assistiveTechnologyRunning() else { return }
        armed = true
        timer = after(delay) { [weak self] in self?.fire() }
    }

    private func disarm() {
        timer?.cancel()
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
