// darko-display (MIT). The DEBUG posture harness (UI blueprint §14): simctl has no hinge control, so a headless run
// is put in a Duo pose with launch arguments, read by SillPosture's `DuoPosture.HarnessStandIn` (Apache-2.0):
//
//   -DarkoLayout 669x951 -DarkoHinge half      the inner display upright, half open: the laptop pose
//   -DarkoLayout 951x669 -DarkoHinge half      sideways: the book pose
//   -DarkoLayout 466x678 -DarkoHinge closed    the cover display
//
// The app's root is drawn in a fake display of that size, which defines `DuoPosture.displaySpace` and carries the
// stand-in's hinge and fold as `\.duoEnvironment` (closer to the content than `readsDuoPosture()`, so the device's own
// hinge never reaches a harnessed screen). Release builds have none of it.
import SillPosture
import SwiftUI

#if DEBUG
enum LayoutHarness {
    /// This process's stand-in (nil without a valid `-DarkoLayout`). Read once.
    static let standIn: DuoPosture.HarnessStandIn? = DuoPosture.HarnessStandIn.launched

    static var isActive: Bool { standIn != nil }
}

/// The fake display: `standIn.size` points, centred in the real window, black around it, with the Duo display's safe
/// area at its four sizes (`insets(streamScreen:)`).
struct LayoutHarnessDisplay<Content: View>: View {
    let standIn: DuoPosture.HarnessStandIn
    @ViewBuilder let content: () -> Content

    var body: some View {
        let insets = standIn.insets(streamScreen: true)
        ZStack {
            Color.black.ignoresSafeArea()
            content()
                .safeAreaPadding(EdgeInsets(top: insets?.top ?? 0, leading: insets?.leading ?? 0,
                                            bottom: insets?.bottom ?? 0, trailing: insets?.trailing ?? 0))
                .frame(width: standIn.size.width, height: standIn.size.height)
                .clipped()
                .coordinateSpace(.named(DuoPosture.displaySpace))
                .environment(\.duoEnvironment, standIn.environment)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("darko.harness")
        }
        .ignoresSafeArea()
    }
}
#endif

extension View {
    /// In DEBUG with `-DarkoLayout`, the view in the harness's fake display; otherwise the view itself.
    @ViewBuilder func layoutHarness() -> some View {
        #if DEBUG
        if let standIn = LayoutHarness.standIn {
            LayoutHarnessDisplay(standIn: standIn) { self }
        } else {
            self
        }
        #else
        self
        #endif
    }
}
