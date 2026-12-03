// darko-display (MIT). Aa (UI blueprint §7.3): how big the Mac's text is with Fit to Screen — device points per Mac
// point, five detents (0.5 … 1.5, no Off). Sill's `TextScaleControl` (SillTextScaleUI, Apache-2.0) draws the button and
// its ruler; the model snaps the value and, after `AaScale.debounce` (400 ms) without another change, resizes the
// virtual display in place. Dimmed, with a VoiceOver hint, for any other Source.
import DarkoCore
import SillTextScaleUI
import SwiftUI

struct AaStepper: View {
    let model: SessionModel
    /// The ruler is open (a finger is down): the capsule can fade its neighbours.
    @Binding var open: Bool
    var width: CGFloat = 52
    var height: CGFloat = 44

    static let unavailableHint = "Available with Fit to Screen"

    var body: some View {
        TextScaleControl(scale: Binding(get: { model.aa }, set: { model.setAa($0 ?? AaScale.padDefault) }),
                         open: $open,
                         width: width, height: height, radius: height / 2, pointsPerStep: 36,
                         offered: false, available: model.aaEnabled,
                         unavailableHint: Self.unavailableHint)
            .frame(minWidth: 44, minHeight: 44)
            .accessibilityIdentifier("darko.aa")
    }
}
