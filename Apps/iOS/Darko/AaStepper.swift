// darko-display (MIT). Aa (UI blueprint §7.3): how big the Mac's text is with Fit to Screen — device points per Mac
// point, five detents (0.5 … 1.5, no Off). Sill's `TextScaleControl` (SillTextScaleUI, Apache-2.0) draws the button and
// its ruler; the model snaps the value and, after `AaScale.debounce` (400 ms) without another change, resizes the
// virtual display in place. Dimmed, with a VoiceOver hint, for any other Source.
// M2 (extras blueprint §4.6): with Single Window on a Host that sizes windows (Per-Window Aa), the same control sets
// the shared window's Aa instead (`SessionModel.setWindowAa`, sent as `darko.setWindowAa` after the same 400 ms), and
// its ruler offers Off (the window back at its own size) unless the window is staged on the Mac's virtual display.
import DarkoCore
import SillTextScaleUI
import SwiftUI

struct AaStepper: View {
    let model: SessionModel
    /// The ruler is open (a finger is down): the capsule can fade its neighbours.
    @Binding var open: Bool
    var width: CGFloat = 52
    var height: CGFloat = 44

    static let unavailableHint = "Available with Fit to Screen, or a single window on a Mac that sizes windows"

    /// Per-Window Aa: a shared window on a Host that can size it.
    private var windowBranch: Bool { model.source.isWindow && model.hostSupportsWindowAa }

    var body: some View {
        TextScaleControl(scale: scale, open: $open,
                         width: width, height: height, radius: height / 2, pointsPerStep: 36,
                         offered: windowBranch && model.windowAaOffersOff, available: model.aaEnabled,
                         unavailableHint: Self.unavailableHint)
            .frame(minWidth: 44, minHeight: 44)
            .accessibilityIdentifier("darko.aa")
    }

    private var scale: Binding<Double?> {
        if windowBranch {
            return Binding(get: { model.windowAa }, set: { model.setWindowAa($0) })
        }
        return Binding(get: { model.aa }, set: { model.setAa($0 ?? AaScale.padDefault) })
    }
}
