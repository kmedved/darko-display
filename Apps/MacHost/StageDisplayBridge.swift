// Darko Host: per-window Aa's stage display (extras blueprint §4). SillDerived's `WindowStage` (Apache-2.0) never links
// GlassAct: it asks the app for an extended display through `StageDisplayProviding`, and this glue (MIT) answers with
// Glass Act's MIT `VirtualDisplay.make(widthPoints:heightPoints:scale:)` (vendor/glassact Apps/Host/VirtualDisplay.swift).
//
// The stage is an EXTENDED display: `VirtualDisplay.mirror(true)` is never called here (that is Glass Act's own
// Virtual Display geometry mode, which mirrors every other display onto its display; while it exists there is no
// stage at all, `hostVirtualDisplayActive`).

import CoreGraphics
import Foundation
import SillWindowResize

/// One Glass Act `VirtualDisplay` serving as the stage. The display lives as long as `display` does: removing the stage
/// drops it (`StageDisplayBridge.removeStageDisplay`).
@MainActor
final class StageVirtualDisplay: StageDisplay {
    let displayID: CGDirectDisplayID
    let widthPoints: Int
    let heightPoints: Int
    /// Nil once removed: the last reference to Glass Act's display goes with it.
    private(set) var display: VirtualDisplay?
    /// It came online in its mode once (a display that was never online isn't "lost").
    fileprivate(set) var cameOnline = false

    init(_ display: VirtualDisplay, widthPoints: Int, heightPoints: Int) {
        self.display = display
        displayID = display.displayID
        self.widthPoints = widthPoints
        self.heightPoints = heightPoints
    }

    /// Online now (the window server can tear a virtual display down on sleep or display arbitration).
    var isOnline: Bool { display?.isOnline ?? false }

    fileprivate func remove() { display = nil }
}

/// Glass Act's `VirtualDisplay` as `WindowStage`'s display source. Main actor, as the stage and `VirtualDisplay` are.
@MainActor
final class StageDisplayBridge: StageDisplayProviding {
    /// How often `waitUntilOnline` looks.
    static let onlinePoll: Duration = .milliseconds(50)

    /// Glass Act's own virtual display exists (`HostCaptureTarget.virtualDisplayID != nil`), as the capture target
    /// last said: its `mirror(true)` would mirror a stage too, so none is made meanwhile.
    var hostVirtualDisplayActive = false

    /// The stage display now, if any.
    private(set) weak var current: StageVirtualDisplay?

    var isAvailable: Bool { VirtualDisplay.isAvailable }

    func makeStageDisplay(widthPoints: Int, heightPoints: Int, scale: Int) -> (any StageDisplay)? {
        guard !hostVirtualDisplayActive, widthPoints > 0, heightPoints > 0,
              let display = VirtualDisplay.make(widthPoints: widthPoints, heightPoints: heightPoints, scale: scale)
        else { return nil }
        // Extended, never mirrored: no `display.mirror(true)`.
        let stage = StageVirtualDisplay(display, widthPoints: widthPoints, heightPoints: heightPoints)
        current = stage
        return stage
    }

    /// Online, in its w×h mode at its scale (`VirtualDisplay.selectMode` picks the HiDPI mode once it is offered).
    func waitUntilOnline(_ display: any StageDisplay, timeout: Double) async -> Bool {
        guard let stage = display as? StageVirtualDisplay else { return false }
        let deadline = ContinuousClock.now + .milliseconds(Int(max(timeout, 0) * 1000))
        while true {
            if let virtual = stage.display, virtual.isOnline, virtual.selectMode() {
                stage.cameOnline = true
                return true
            }
            guard stage.display != nil, ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: Self.onlinePoll)
        }
    }

    func isAlive(_ display: any StageDisplay) -> Bool {
        (display as? StageVirtualDisplay)?.isOnline ?? false
    }

    func removeStageDisplay(_ display: any StageDisplay) {
        guard let stage = display as? StageVirtualDisplay else { return }
        stage.remove()
        if current === stage { current = nil }
    }

    /// The stage display came online once and the window server no longer lists it (screen parameters changed).
    var stageWasLost: Bool {
        guard let current else { return false }
        return current.cameOnline && !current.isOnline
    }
}
