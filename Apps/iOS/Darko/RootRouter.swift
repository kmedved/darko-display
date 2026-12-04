// darko-display (MIT). The window's root (UI blueprint §8, §12): reads the Duo's posture (SillPosture's
// `DuoPosture.read`, or the DEBUG harness's stand-in), turns it into DarkoCore's `PostureInput`, resolves the layout
// (`ClientLayoutResolver`, with the sticky "known Duo" flag), and shows the session, the cover's host list or the
// connect screen. Over every layout, the cover included: the Single Window picker (a sheet, which a Single Window dial
// opens from the connect screen before any picture), the app lock (`LockedView`, which also pauses the picture),
// and the privacy cover whenever the scene isn't active, drawn synchronously so the app-switcher snapshot never shows
// a Mac.
// M2 / Carbon A.3: the pane a new dial asks for is exactly the session's picture pane in the resolved layout
// (`SessionContainer.pictureSlotSize`, the safe area measured on a reader that keeps to it), so no RESIZE follows the
// first picture; the window's app lock feeds the session's Mac Auto-Unlock (its context, and each time it opens).
// M3: the window's app lock feeds Picture in Picture (whether it is on, its relock time, its state and when the app
// went to the background; locking it at a due restore), and a change to its settings looks again at the offer.
// Carbon Tier 1: the lock is the app's one (`SharedAppLock`). Behind it nothing under it takes a key, a shortcut or a
// tap (`disabled`), and nothing presents over it: every sheet, popover and alert reads `appLocked` and goes the moment
// it locks (the Connection popover's and All Screens' state is cleared too), and none opens while it is up.
import DarkoCore
import DuoDerived
import LocalAuthentication
import SillPosture
import SwiftUI
import UIKit

struct RootRouter: View {
    let model: SessionModel
    let presentation: SessionPresentationModel
    let lock: AppLock
    /// Tests: show the session container for a canvas of this size without a connection.
    var canvasOverride: CGSize?

    @Environment(\.duoEnvironment) private var duoEnvironment
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.displayScale) private var displayScale
    @AppStorage(RootRouter.knownDuoKey) private var knownDuo = false

    /// Set the first time a hinge is reported: the device is a Duo from then on, even before the next report.
    static let knownDuoKey = "darko.knownDuo"

    var body: some View {
        content
            // Behind the lock nothing takes a tap, a key or a shortcut (⌘, Return), and nothing presents a sheet,
            // a popover or an alert over it (each reads `appLocked`).
            .disabled(lock.locked)
            .environment(\.appLocked, lock.locked)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                // The whole display: the posture and the fold in the display's own space. The safe area is measured
                // as the session measures it (an outer reader that keeps to it, an inner one that fills the display).
                GeometryReader { safe in
                    let safeFrame = safe.frame(in: .global)
                    let safeInsets = safe.safeAreaInsets
                    GeometryReader { geo in
                        let inputs = LayoutInputs(posture: Self.postureInput(DuoPosture.read(geo, duoEnvironment),
                                                                             size: geo.size),
                                                  size: geo.size, compact: sizeClass == .compact,
                                                  insets: SessionContainer.insets(safe: safeFrame,
                                                                                  full: geo.frame(in: .global),
                                                                                  reported: [safeInsets,
                                                                                             geo.safeAreaInsets]))
                        Color.clear
                            .onChange(of: inputs, initial: true) { _, new in resolve(new) }
                            .onAppear {
                                model.noteScreen(size: geo.size, scale: displayScale)
                                model.applyLaunchArguments(CommandLine.arguments)
                            }
                    }
                    .ignoresSafeArea()
                }
            }
            // The Single Window picker, over whichever screen is up: a Single Window dial lists the Mac's windows
            // before any picture, while the connect screen still shows, so the sheet can't wait for the session's
            // screen. Never over the lock (it comes back once the lock opens); cancelling at connect ends the dial,
            // mid-session goes back to the display.
            .sheet(isPresented: Binding(get: { model.windowChoices != nil && !lock.locked },
                                        set: { shown in
                                            if !shown, !lock.locked, model.windowChoices != nil {
                                                model.cancelWindowPicker()
                                            }
                                        })) {
                WindowPickerSheet(model: model, windows: model.windowChoices ?? [])
            }
            .overlay {
                if lock.locked {
                    LockedView(lock: lock)
                        .darkoProbe("darko.lockOverlay")
                        .transition(.opacity)
                }
            }
            .overlay {
                if PrivacyCover.isShown(scenePhase: scenePhase, lockCoverShown: lock.privacyCoverShown) {
                    PrivacyCover()
                }
            }
            .onChange(of: lock.locked, initial: true) { _, locked in
                presentation.pictureLocked = locked
                if locked {
                    presentation.releaseHeldInput()
                    // What was presented over the session goes with the lock, and doesn't come back by itself.
                    presentation.showingInfo = false
                    if model.multiScreen.showsOverview { model.multiScreen.closeOverview() }
                }
                model.setLocked(locked)
                // Mac Auto-Unlock reads the saved password with the app lock's own context (no second prompt).
                if !locked { model.appLockPassed() }
            }
            .onChange(of: lock.required) { model.pip.refresh() }
            .onChange(of: lock.relockAfter) { model.pip.refresh() }
            .onAppear {
                let lock = self.lock
                model.appLockContext = { [weak lock] in lock?.autoUnlockContext as? LAContext }
                model.appLockOn = { [weak lock] in lock?.required ?? false }
                model.pip.appLock = { [weak lock] in
                    guard let lock else { return DarkoPictureInPicture.AppLockInfo() }
                    return DarkoPictureInPicture.AppLockInfo(
                        required: lock.required, relockSeconds: lock.relockAfter.seconds, locked: lock.locked,
                        backgroundedAt: lock.backgroundedAt,
                        due: lock.relockDue)
                }
                model.pip.lockApp = { [weak lock] in lock?.lockNow() }
                model.pip.refresh()
            }
    }

    @ViewBuilder private var content: some View {
        if showsSession {
            SessionContainer(presentation: presentation, canvasOverride: canvasOverride)
                .transition(.opacity)
        } else if presentation.layout.isCover {
            CoverHostList(model: model)
        } else {
            ConnectScreen(model: model, lock: lock)
                .transition(.opacity)
        }
    }

    private var showsSession: Bool {
        canvasOverride != nil || (model.phase == .inSession && model.controller != nil && model.grid != nil)
    }

    // MARK: Layout

    struct LayoutInputs: Equatable {
        var posture: PostureInput
        var size: CGSize
        var compact: Bool
        /// The display's safe area (the status bar, the home indicator, a landscape iPhone's island).
        var insets = EdgeInsets()
    }

    private func resolve(_ inputs: LayoutInputs) {
        guard inputs.size.width > 0, inputs.size.height > 0 else { return }
        let harness = Self.harnessActive
        if inputs.posture.hingeReported, !harness, !knownDuo { knownDuo = true }
        let form = ClientLayoutResolver.deviceForm(isPad: UIDevice.current.userInterfaceIdiom == .pad && !harness,
                                                   hingeReported: inputs.posture.hingeReported,
                                                   knownDuo: knownDuo && !harness)
        let layout = ClientLayoutResolver.resolve(form: form, posture: inputs.posture, size: inputs.size,
                                                  horizontalSizeClass: inputs.compact ? .compact : .regular)
        presentation.layoutChanged(to: layout)
        model.notePane(Self.estimatedPane(layout: layout, size: inputs.size, insets: inputs.insets,
                                          showsDeck: presentation.showsDeck))
    }

    /// The picture pane a new connection asks for before the canvas has measured it: exactly the session's picture
    /// pane in this layout (`SessionContainer.pictureSlotSize`: the controls bar, the deck and its band, the side
    /// column, the safe area and the fold taken off), so the first picture needs no RESIZE (Carbon A.3).
    static func estimatedPane(layout: ClientLayout, size: CGSize, insets: EdgeInsets = EdgeInsets(),
                              showsDeck: Bool = true) -> CGSize {
        let slot = SessionContainer.pictureSlotSize(layout: layout, size: size, insets: insets, showsDeck: showsDeck)
        return CGSize(width: max(1, slot.width), height: max(1, slot.height))
    }

    /// SillPosture's reading as DarkoCore's input: the pose, and the fold band across (laptop) or down (book).
    static func postureInput(_ posture: DuoPosture, size: CGSize) -> PostureInput {
        let pose: PostureInput.Pose = switch posture.pose(size) {
        case .unknown: .unknown
        case .book: .book
        case .laptop: .laptop
        case .flatLandscape: .flatLandscape
        case .flatPortrait: .flatPortrait
        case .closedUpright: .closedUpright
        case .closedSide: .closedSide
        }
        let band = posture.info(in: size).band
        return PostureInput(pose: pose,
                            horizontalBand: pose == .laptop ? band : nil,
                            verticalBand: pose == .book ? band : nil,
                            hingeReported: posture.hinge != .unknown)
    }

    static var harnessActive: Bool {
        #if DEBUG
        LayoutHarness.isActive
        #else
        false
        #endif
    }
}

extension EnvironmentValues {
    /// The app lock is up (`RootRouter`): nothing under it presents a sheet, a popover or an alert, and anything
    /// presented goes at once.
    @Entry var appLocked = false
}
