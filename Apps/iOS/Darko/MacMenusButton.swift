// darko-display (MIT). The session's Menus button (M3 blueprint §3.3, §4.4): the Mac's menus as a UIKit pull-down
// (`showsMenuAsPrimaryAction`), each opening asked of the Mac as it opens (SillMenuUI's `MacMenuElements`, deferred
// elements). On iPhone it is the only way to the Mac's menus; on iPad it sits beside the menu bar's copy, and is each
// window's own when several are open.
//
// Its window's scene is reported to `MacMenuHub` as it lands in one (as the canvas does), so the iPad menu bar has the
// Mac's menus whenever the button is up, the DEBUG fakes' no-Mac session screen included.
//
// iOS 27.2: a pull-down inside an interactive glass effect crashes, so nothing here (or around it in the session's
// controls) uses `.glassEffect(.regular.interactive(), …)`; the capsule's glass is the plain `.regular`.
import SillMenuUI
import SwiftUI
import UIKit

/// The Menus button, rebuilt whenever the Mac's top level changes.
struct MacMenusControl: View {
    let source: DarkoMenuSource

    var body: some View {
        MacMenusButton(model: source.model, revision: source.revision, lastPress: source.lastPress)
            .fixedSize()
    }
}

struct MacMenusButton: UIViewRepresentable {
    let model: MacMenuModel
    /// `DarkoMenuSource.revision`: a new top level rebuilds the menu.
    let revision: Int
    /// The last press and how it went (the accessibility value).
    let lastPress: String?

    final class Coordinator {
        var revision = -1
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// Reports the window's scene it lands in to the menu bar's hub (never its leaving: the canvas owns that).
    final class HubButton: UIButton {
        weak var menus: MacMenuModel?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let window, let menus else { return }
            MacMenuHub.shared.session(menus, window: window)
        }
    }

    func makeUIView(context: Context) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: "menubar.rectangle")
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 8)
        let button = HubButton(configuration: config)
        button.menus = model
        button.showsMenuAsPrimaryAction = true
        button.accessibilityIdentifier = "darko.menus"
        button.accessibilityLabel = "Mac Menus"
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        update(button, context: context)
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        update(button, context: context)
    }

    private func update(_ button: UIButton, context: Context) {
        button.accessibilityValue = lastPress
        guard context.coordinator.revision != revision else { return }
        context.coordinator.revision = revision
        let menus = MacMenuElements.topMenus(model, barIdentifiers: false)
        let children = menus.isEmpty ? [MacMenuElements.noteAction(MacMenuState.notConnected)] : menus
        button.menu = UIMenu(title: model.state.top.app ?? "", children: children)
    }
}
