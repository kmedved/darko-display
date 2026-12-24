// darko-display (MIT). Single Window's bar: Home (the window goes back to the Mac), the window before and after, and
// the shared window's name, which opens the picker. A swipe across it moves between windows too. The order and the
// wait for the new window's picture are DarkoCore's `WindowSwitcher`.
import DuoDerived
import SwiftUI

struct WindowSwitcherBar: View {
    let presentation: SessionPresentationModel

    /// A swipe this far sideways moves one window on.
    private static let swipe: CGFloat = 40

    private var model: SessionModel { presentation.model }

    var body: some View {
        HStack(spacing: 4) {
            Button("Home", systemImage: "house") { model.goHomeFromSingleWindow() }
                .accessibilityHint("Gives this window back to the Mac and shows its windows.")
                .switcherTarget("home")
            step(-1, "Previous Window", symbol: "chevron.left", name: "prevWindow")
            Button { model.openWindowPicker() } label: { name }
                .accessibilityLabel("Window: \(model.sharedWindowApp ?? "")")
                .accessibilityValue(waiting ? "Opening" : model.sharedWindowTitle ?? "")
                .accessibilityHint("Shows the Mac’s windows and apps.")
                .switcherTarget("windowName")
            step(1, "Next Window", symbol: "chevron.right", name: "nextWindow")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .font(.title3)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .contentShape(.capsule)
        // Before the buttons: a swipe that starts on one is no tap.
        .highPriorityGesture(DragGesture(minimumDistance: 16).onEnded { drag in
            let d = drag.translation
            guard abs(d.width) >= Self.swipe, abs(d.width) > abs(d.height) else { return }
            presentation.switchWindow(d.width < 0 ? 1 : -1)
        })
        .glassEffect(.regular, in: .capsule)
        .frame(maxWidth: 480)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("darko.windowSwitcher")
        .darkoProbe("darko.windowSwitcher")
    }

    private var waiting: Bool { model.switcher.awaitingPictureForWindowID != nil }

    private func step(_ step: Int, _ title: String, symbol: String, name: String) -> some View {
        Button(title, systemImage: symbol) { presentation.switchWindow(step) }
            .disabled(model.switcher.neighbor(step) == nil)
            .switcherTarget(name)
    }

    private var name: some View {
        HStack(spacing: 8) {
            if waiting { ProgressView() }
            VStack(spacing: 0) {
                Text(model.sharedWindowApp ?? "Window").font(.callout.weight(.semibold))
                if let title = model.sharedWindowTitle, !title.isEmpty, title != model.sharedWindowApp {
                    Text(title).font(.caption2).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }
}

private extension View {
    /// A 44 pt target with its probe.
    func switcherTarget(_ name: String) -> some View {
        frame(minWidth: KeyLook.minTouch, minHeight: KeyLook.minTouch)
            .contentShape(.rect)
            .accessibilityIdentifier("darko.switcher.\(name)")
            .darkoProbe("darko.control.\(name)")
    }
}
