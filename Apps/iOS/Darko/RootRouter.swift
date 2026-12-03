// darko-display (MIT). The window's root (UI blueprint §8, §12): reads the Duo's posture (SillPosture's
// `DuoPosture.read`, or the DEBUG harness's stand-in), turns it into DarkoCore's `PostureInput`, resolves the layout
// (`ClientLayoutResolver`, with the sticky "known Duo" flag), and shows the session, the cover's host list or the
// connect screen. Over every layout, the cover included: the app lock (`LockedView`, which also pauses the picture),
// and the privacy cover whenever the scene isn't active, drawn synchronously so the app-switcher snapshot never shows
// a Mac.
import DarkoCore
import DuoDerived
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
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                // The whole display: the posture and the fold in the display's own space.
                GeometryReader { geo in
                    let inputs = LayoutInputs(posture: Self.postureInput(DuoPosture.read(geo, duoEnvironment),
                                                                         size: geo.size),
                                              size: geo.size, compact: sizeClass == .compact)
                    Color.clear
                        .onChange(of: inputs, initial: true) { _, new in resolve(new) }
                        .onAppear {
                            model.noteScreen(size: geo.size, scale: displayScale)
                            model.applyLaunchArguments(CommandLine.arguments)
                        }
                }
                .ignoresSafeArea()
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
                if locked { presentation.releaseHeldInput() }
                model.setLocked(locked)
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
        model.notePane(Self.estimatedPane(layout: layout, size: inputs.size))
    }

    /// The picture pane a new connection asks for before the canvas has measured it (the laptop's top half; the
    /// whole display otherwise).
    static func estimatedPane(layout: ClientLayout, size: CGSize) -> CGSize {
        if case let .duoLaptop(fold) = layout { return CGSize(width: size.width, height: max(1, fold.minY)) }
        return size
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
