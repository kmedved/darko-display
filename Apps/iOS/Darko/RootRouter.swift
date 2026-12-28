// darko-display (MIT). The window's root: turns the Duo's posture (or the DEBUG harness's stand-in) into a layout, and
// shows the session, the cover's host list or the connect screen in it. Over every layout: the Single Window picker,
// the app lock, and the privacy cover, drawn synchronously whenever the scene isn't active.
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
                // The whole display: the posture and the fold in the display's own space.
                WholeDisplayReader { display, insets in
                    let posture = Self.postureInput(DuoPosture.read(display, duoEnvironment), size: display.size)
                    Color.clear
                        .onChange(of: LayoutInputs(posture: posture, size: display.size,
                                                   compact: sizeClass == .compact, insets: insets),
                                  initial: true) { _, new in resolve(new) }
                        .onAppear {
                            model.noteScreen(size: display.size, scale: displayScale)
                            model.applyLaunchArguments(CommandLine.arguments)
                        }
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
            .onOpenURL { url in
                model.fileDrop.open(url, sendNow: !lock.locked && model.phase == .inSession && model.offersFileDrop)
            }
            .overlay(alignment: .bottom) {
                if !showsSession && !lock.locked && (model.fileDrop.hasBanner || model.fileFetch.hasBanner) {
                    VStack(spacing: 6) {
                        FileDropBanners(sender: model.fileDrop, connected: false, offered: false)
                        // A file already here outlives the session it came over.
                        if model.fileFetch.hasBanner { FileFetchBanner(fetcher: model.fileFetch, macName: "") }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 24)
                }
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
                    presentation.setComposing(false)
                    if model.multiScreen.showsOverview { model.multiScreen.closeOverview() }
                }
                model.setLocked(locked)
                // Mac Auto-Unlock reads the saved password with the app lock's own context (no second prompt).
                if !locked { model.appLockPassed() }
            }
            .onChange(of: lock.required) { model.pip.refresh() }
            .onChange(of: lock.relockAfter) { model.pip.refresh() }
            .onChange(of: model.controller.map(ObjectIdentifier.init)) { presentation.stopCanvasIfObsolete() }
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
                .connectionProgress(model)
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
        var insets: EdgeInsets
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
    /// column, the safe area and the fold taken off), so the first picture needs no RESIZE.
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
        let band = posture.band(in: size)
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
