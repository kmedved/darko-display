// darko-display (MIT). The menu item both Mac apps' darko-display menus are made of.

import AppKit

/// A menu item that runs a closure; without an `action`, a line of status. `refresh` runs each time the menu opens: it
/// brings the item up to date and says whether it's enabled.
@MainActor
final class ActionMenuItem: NSMenuItem, NSMenuItemValidation {
    private let refresh: ((ActionMenuItem) -> Bool)?
    private let handler: (() -> Void)?

    init(_ title: String, symbol: String? = nil, subtitle: String? = nil, toolTip: String? = nil, key: String = "",
         modifiers: NSEvent.ModifierFlags = .command, isOn: Bool = false, action: (() -> Void)? = nil,
         refresh: ((ActionMenuItem) -> Bool)? = nil) {
        self.refresh = refresh
        handler = action
        super.init(title: title, action: nil, keyEquivalent: key)
        if action != nil || refresh != nil { // only an item with an action is validated
            self.action = #selector(fire)
            target = self
        }
        keyEquivalentModifierMask = modifiers
        image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        self.subtitle = subtitle
        self.toolTip = toolTip
        self.isOn = isOn
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("ActionMenuItem is made in code")
    }

    /// The checkmark.
    var isOn: Bool {
        get { state == .on }
        set { state = newValue ? .on : .off }
    }

    @objc private func fire() { handler?() }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { refresh?(self) ?? true }
}
