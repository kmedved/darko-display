// Derived from Sill (github.com/Saffsanity/sill) Sources/SillHost/MenuFormat.swift and Sources/StreamProtocol/MacMenu.swift (the item and its path) at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display.
// SPDX-License-Identifier: Apache-2.0

public import DarkoCore
import Foundation
import SillText

// What Accessibility gives for one menu item, turned into what a Viewer is sent, and the paths that name
// items. Pure.

/// What Accessibility gave for one menu item, before anything is decided about it.
public struct RawMenuItem: Equatable, Sendable {
    /// Nil: no AXTitle at all (NoValue); "" is a separator's.
    public var title: String?
    /// AXDescription (setAccessibilityLabel).
    public var description: String?
    public var enabled: Bool?
    /// AXMenuItemMarkChar.
    public var mark: String?
    /// AXMenuItemCmdChar.
    public var char: String?
    /// AXMenuItemCmdModifiers.
    public var modifiers: Int?
    /// AXMenuItemCmdVirtualKey.
    public var virtualKey: Int?
    /// AXMenuItemCmdGlyph.
    public var glyph: Int?
    public var childCount: Int
    /// "AXMenu" for a submenu.
    public var firstChildRole: String?

    public init(title: String? = nil, description: String? = nil, enabled: Bool? = nil, mark: String? = nil,
                char: String? = nil, modifiers: Int? = nil, virtualKey: Int? = nil, glyph: Int? = nil,
                childCount: Int = 0, firstChildRole: String? = nil) {
        self.title = title; self.description = description; self.enabled = enabled; self.mark = mark
        self.char = char; self.modifiers = modifiers; self.virtualKey = virtualKey; self.glyph = glyph
        self.childCount = childCount; self.firstChildRole = firstChildRole
    }
}

public enum MenuFormat {
    /// A title's and a shortcut's longest, in characters; the wire's byte caps hold too. A longer shortcut is
    /// not shown.
    private static let titleLimit = 100
    private static let keyLimit = 16

    /// The item as the Viewer gets it, or nil for one it never shows. In order:
    /// 1. A separator: a title of "" (empty, not missing), disabled, with no children. An enabled
    ///    item titled "" is not one: it is an image-only item, and rule 2 decides it.
    /// 2. The title: `displayTitle`. Empty after that: nil (a custom view such as Finder's Tags, an
    ///    image-only item, an untitled item with no description).
    /// 3. A submenu: children, the first an AXMenu. Children of any other role (a custom view's): nil.
    /// 4. Enabled: false only when Accessibility said false; a missing value counts as enabled.
    /// 5. The mark: its first character, cleaned ("✓", "-", "•"); "" when missing or over the wire's 4 bytes.
    /// 6. The key: `shortcut`, "" when there is none.
    ///
    /// `index` is its place among its menu's accessibility children (separators and hidden items count), so
    /// the item's path is its menu's path plus this.
    public static func item(_ raw: RawMenuItem, index: UInt16) -> DarkoMenuBarItem? {
        if raw.title == "", raw.enabled == false, raw.childCount == 0 { return .separator(index: index) }
        let title = displayTitle(title: raw.title, description: raw.description)
        guard !title.isEmpty else { return nil }
        var flags: DarkoMenuItemFlags = raw.enabled == false ? .disabled : []
        if raw.childCount > 0 {
            guard raw.firstChildRole == "AXMenu" else { return nil }
            flags.insert(.submenu)
        }
        return DarkoMenuBarItem(index: index, flags: flags, mark: SafeText.label(raw.mark ?? "", limit: 1), title: title,
                                key: shortcut(char: raw.char, modifiers: raw.modifiers, virtualKey: raw.virtualKey,
                                              glyph: raw.glyph) ?? "")
    }

    /// One of the bar's menus (the top level), or nil when it has no title to show. Every one is a
    /// submenu, read when the Viewer opens it.
    public static func topItem(_ raw: RawMenuItem, index: UInt16) -> DarkoMenuBarItem? {
        let title = displayTitle(title: raw.title, description: raw.description)
        guard !title.isEmpty else { return nil }
        return DarkoMenuBarItem(index: index, flags: raw.enabled == false ? [.disabled, .submenu] : .submenu, title: title)
    }

    /// The title a Viewer is shown, and the one a press found again by its path is compared with:
    /// AXTitle, else AXDescription (Chrome's untitled bookmarks), one clean line within the wire's cap, so a
    /// title a Viewer sends back is byte for byte the one it is compared with. A title of "" stays "": an
    /// image-only item's description does not stand in.
    public static func displayTitle(title: String?, description: String?) -> String {
        SafeText.label(title ?? description ?? "", limit: titleLimit, maxBytes: DarkoMenuWire.maxTitleBytes)
    }

    /// The shortcut as the Mac draws it, or nil for none. The key, first match wins: the glyph when
    /// it has a name in `glyphs`; else the character (a special one from `characters`, U+F704–U+F726
    /// as F1–F35, any other private-use character as no key at all, a printable one as itself, as
    /// Accessibility gives it: uppercase letters, as the Mac draws them); else the virtual key from
    /// `virtualKeys`. A glyph not in the table (dictation's 150) falls to its character ("🎤").
    /// Then the modifiers in Apple's order: "fn " (bit 16), ⌃ (4), ⌥ (2), ⇧ (1), then ⌘ unless
    /// bit 8 (no Command) is set. Modifiers alone decide nothing: every item has them (0 or 8).
    /// Nil when longer than a shortcut may be.
    public static func shortcut(char: String?, modifiers: Int?, virtualKey: Int?, glyph: Int?) -> String? {
        let char = (char?.isEmpty ?? true) ? nil : char
        guard char != nil || virtualKey != nil || glyph != nil else { return nil }
        var key: String?
        if let glyph, let name = glyphs[glyph] {
            key = name
        } else if let char {
            if let name = characters[char] {
                key = name
            } else if let scalar = char.unicodeScalars.first, char.unicodeScalars.count == 1,
                      (0xF704...0xF726).contains(scalar.value) {
                key = "F\(scalar.value - 0xF704 + 1)"
            } else if char.unicodeScalars.contains(where: { $0.properties.generalCategory == .privateUse }) {
                return nil                   // a function key with no name here: nothing readable remains
            } else {
                let printable = SafeText.label(char, limit: keyLimit + 1)
                if !printable.isEmpty { key = printable }
            }
        }
        if key == nil, let virtualKey, let name = virtualKeys[virtualKey] { key = name }
        guard let key else { return nil }
        let m = modifiers ?? 0
        var text = ""
        if m & 16 != 0 { text += "fn " }
        if m & 4 != 0 { text += "⌃" }
        if m & 2 != 0 { text += "⌥" }
        if m & 1 != 0 { text += "⇧" }
        if m & 8 == 0 { text += "⌘" }
        text += key
        return text.count <= keyLimit && text.utf8.count <= DarkoMenuWire.maxKeyBytes ? text : nil
    }

    /// AXMenuItemCmdChar's special characters.
    private static let characters: [String: String] = [
        "\u{8}": "⌫", "\u{7f}": "⌫", "\u{1b}": "⎋", "\r": "↩", "\u{3}": "⌤", "\t": "⇥", " ": "Space",
        "\u{F700}": "↑", "\u{F701}": "↓", "\u{F702}": "←", "\u{F703}": "→", "\u{F728}": "⌦",
        "\u{F729}": "↖", "\u{F72B}": "↘", "\u{F72C}": "⇞", "\u{F72D}": "⇟",
    ]

    /// AXMenuItemCmdGlyph: Carbon's Menus.h glyph codes.
    private static let glyphs: [Int: String] = {
        var g: [Int: String] = [2: "⇥", 4: "⌤", 9: "Space", 10: "⌦", 11: "↩", 23: "⌫", 27: "⎋", 28: "⌧", 98: "⇞",
                                100: "←", 101: "→", 102: "↖", 104: "↑", 105: "↘", 106: "↓", 107: "⇟"]
        for n in 1...12 { g[110 + n] = "F\(n)" }           // 111–122: F1–F12
        for n in 13...15 { g[122 + n] = "F\(n)" }          // 135–137: F13–F15
        return g
    }()

    /// AXMenuItemCmdVirtualKey: Events.h key codes.
    private static let virtualKeys: [Int: String] = [
        36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 53: "⎋", 76: "⌤", 115: "↖", 116: "⇞", 117: "⌦", 119: "↘", 121: "⇟",
        123: "←", 124: "→", 125: "↓", 126: "↑",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10",
        103: "F11", 111: "F12",
    ]
}

/// A path: an item's indexes from the menu bar, [3, 4, 1], as Accessibility lists them (separators
/// count). One the wire can carry: 1 to 8 parts, the first never 0 (the Apple menu).
public struct MenuPath: Hashable, Sendable {
    public let indexes: [UInt16]

    public init?(_ indexes: [UInt16]) {
        guard DarkoMenuWire.isValidPath(indexes, lengths: 1...DarkoMenuWire.maxPathLength) else { return nil }
        self.indexes = indexes
    }

    /// "3.4.1", for logs.
    public var id: String { indexes.map(String.init).joined(separator: ".") }
    /// An item of this menu; nil past the deepest path.
    public func child(_ i: UInt16) -> MenuPath? { MenuPath(indexes + [i]) }
    /// Every menu on the way from the bar, this one last: [4, 21, 0] → 4, 4.21, 4.21.0.
    public var lineage: [MenuPath] { indexes.indices.compactMap { MenuPath(Array(indexes[...$0])) } }
}
