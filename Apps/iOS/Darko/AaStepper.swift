// darko-display (MIT). Aa: how big the Mac's text is, in device points per Mac point. It sizes the virtual display with
// Fit to Screen, or the shared window on a Host that sizes windows (Per-Window Aa, whose ruler also offers Off); dimmed
// for any other Source. Sill's `TextScaleControl` (SillTextScaleUI, Apache-2.0) draws the button and its ruler.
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
