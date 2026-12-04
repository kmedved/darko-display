// Derived from Sill (github.com/Saffsanity/sill) Sources/SillHost/MenuFormat.swift at 16a7d44 (and Sources/StreamProtocol/SafeText.swift's label, and Sources/StreamProtocol/MacMenu.swift's MacMenuItem). Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display: public and Sendable, compiled on every platform (pure: Foundation only); MenuFormat.item and topItem return the neutral MirroredMenuItem (an accessibility child index, flags and strings, as darko-display's MENUBAR_TREE carries them) instead of StreamProtocol's JSON MacMenuItem with a string id; MirroredMenu (a top level or one menu, with a MenuStatus) stands in for StreamProtocol's MacMenu; MenuStatus and MenuOutcome are new; SafeText.label is the internal MenuText.label, which also bounds a string's UTF-8 bytes (titles 255, keys 32, a mark 4) so every string fits the wire's str8; MenuPath also takes the wire's [Int] path.
// SPDX-License-Identifier: Apache-2.0

import Foundation

// The Mac's menus (Sill's docs/menu-bar-plan.md §4.1): what Accessibility gives for one menu item,
// turned into what a Viewer is sent (MirroredMenuItem), and the paths that name items. Pure:
// Foundation only, so it builds on iOS too and macOS `swift test` checks it directly.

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

/// One menu item (or one of the bar's menus) as a Viewer is sent it: MENUBAR_TREE's item, `index u16 ·
/// flags u8 (b0 separator, b1 disabled, b2 submenu) · mark str8 · title str8 · key str8`.
public struct MirroredMenuItem: Hashable, Sendable {
    /// Its index among its menu's accessibility children (separators and hidden items count), so the
    /// item's path is its menu's path plus this. For one of the bar's menus, its index in the bar (≥ 1:
    /// 0 is the Apple menu, never mirrored).
    public var index: Int
    /// "" for a separator; otherwise one clean line of at most 100 characters and 255 UTF-8 bytes.
    public var title: String
    public var separator: Bool
    public var enabled: Bool
    /// The Mac's mark, one character: "✓" (on), "-" (mixed), or another an app set; nil unmarked.
    public var mark: String?
    /// The shortcut as the Mac draws it: "⇧⌘S", "⌃⌘←", "F5", "fn ⌃F". Display only.
    public var key: String?
    /// Has items of its own, read when the Viewer opens it.
    public var submenu: Bool

    public init(index: Int, title: String, separator: Bool = false, enabled: Bool = true, mark: String? = nil,
                key: String? = nil, submenu: Bool = false) {
        self.index = index; self.title = title; self.separator = separator; self.enabled = enabled
        self.mark = mark; self.key = key; self.submenu = submenu
    }

    /// A separator at `index`: every string empty.
    public static func separator(index: Int) -> MirroredMenuItem {
        MirroredMenuItem(index: index, title: "", separator: true, enabled: false)
    }
}

/// Why a fetch or a top level carries no items, or carries them with a note. The raw values are
/// darko-display's DarkoMenuStatus (MENUBAR_TREE's `status`), so the glue maps by `rawValue`.
public enum MenuStatus: UInt8, Sendable, CaseIterable {
    case ok = 0, noMenus, notTrusted, changed, gone, notAnswering, tooMany, late, locked, notAllowed, failed, notOffered
}

/// A press's outcome. The raw values are darko-display's DarkoMenuOutcome (MENUBAR_RESULT's `outcome`).
public enum MenuOutcome: UInt8, Sendable, CaseIterable {
    case pressed = 0, pressedNoAnswer, disabled, changed, gone, notAnswering, notTrusted, tooMany, late, locked,
         notAllowed, failed, notOffered
}

/// What the mirror answers: the bar's menus (a top level: `path` nil) or one menu's items, in one
/// version. MENUBAR_TREE without its token and the wire's byte budget (the glue's).
public struct MirroredMenu: Hashable, Sendable {
    public enum Kind: UInt8, Sendable { case top = 0, menu = 1 }

    public var kind: Kind
    /// The tree this belongs to: paths are good within one version only.
    public var version: UInt32
    /// The app whose menus these are (0: none).
    public var appPID: Int32
    /// "Code" (at most 64 UTF-8 bytes); "" for none.
    public var app: String
    /// "com.microsoft.VSCode" (at most 128 UTF-8 bytes); "" for none.
    public var bundleID: String
    /// The menu's path; empty for a top level.
    public var path: [Int]
    public var items: [MirroredMenuItem]
    /// The items the Mac has past those sent (past 500, or left when the read's budget ran out).
    public var more: Int
    public var status: MenuStatus
    /// The app did not answer the last read in time: what shows may be old, and presses are refused
    /// until it answers again. The Viewer shows every item disabled.
    public var stale: Bool
    /// Words the Viewer shows as they are (at most 255 UTF-8 bytes): why there are no menus, why a menu
    /// could not be read.
    public var note: String

    public init(kind: Kind, version: UInt32, appPID: Int32 = 0, app: String = "", bundleID: String = "",
                path: [Int] = [], items: [MirroredMenuItem] = [], more: Int = 0, status: MenuStatus = .ok,
                stale: Bool = false, note: String = "") {
        self.kind = kind; self.version = version; self.appPID = appPID; self.app = app; self.bundleID = bundleID
        self.path = path; self.items = items; self.more = more; self.status = status; self.stale = stale
        self.note = note
    }
}

public enum MenuFormat {
    /// A title's longest, in characters (SafeText.label); and in UTF-8 bytes (the wire's str8).
    public static let titleLimit = 100
    public static let titleBytes = 255
    /// A shortcut's longest, in characters and in UTF-8 bytes: a longer one is not shown.
    public static let keyLimit = 16
    public static let keyBytes = 32
    /// A mark's longest in UTF-8 bytes (one character).
    public static let markBytes = 4
    /// A note's longest in UTF-8 bytes; an app's name and a bundle ID's.
    public static let noteBytes = 255
    public static let appBytes = 64
    public static let bundleIDBytes = 128

    /// The item as the Viewer gets it, or nil for one it never shows. In order:
    /// 1. A separator: a title of "" (empty, not missing), disabled, with no children. An enabled
    ///    item titled "" is not one: it is an image-only item, and rule 2 decides it.
    /// 2. The title: `displayTitle`. Empty after that: nil (a custom view such as Finder's Tags, an
    ///    image-only item, an untitled item with no description).
    /// 3. A submenu: children, the first an AXMenu. Children of any other role (a custom view's): nil.
    /// 4. Enabled: false only when Accessibility said false; a missing value counts as enabled.
    /// 5. The mark: its first character, cleaned ("✓", "-", "•"); nil when missing, empty or over 4 bytes.
    /// 6. The key: `shortcut`, nil when there is none.
    public static func item(_ raw: RawMenuItem, index: Int) -> MirroredMenuItem? {
        if raw.title == "", raw.enabled == false, raw.childCount == 0 { return .separator(index: index) }
        let title = displayTitle(title: raw.title, description: raw.description)
        guard !title.isEmpty else { return nil }
        var submenu = false
        if raw.childCount > 0 {
            guard raw.firstChildRole == "AXMenu" else { return nil }
            submenu = true
        }
        let mark = MenuText.label(raw.mark ?? "", limit: 1)
        return MirroredMenuItem(index: index, title: title, enabled: raw.enabled != false,
                                mark: mark.isEmpty || mark.utf8.count > markBytes ? nil : mark,
                                key: shortcut(char: raw.char, modifiers: raw.modifiers, virtualKey: raw.virtualKey,
                                              glyph: raw.glyph),
                                submenu: submenu)
    }

    /// One of the bar's menus (the top level), or nil when it has no title to show. Every one is a
    /// submenu, read when the Viewer opens it.
    public static func topItem(_ raw: RawMenuItem, index: Int) -> MirroredMenuItem? {
        let title = displayTitle(title: raw.title, description: raw.description)
        guard !title.isEmpty else { return nil }
        return MirroredMenuItem(index: index, title: title, enabled: raw.enabled != false, submenu: true)
    }

    /// The title a Viewer is shown, and the one a press found again by its path is compared with:
    /// AXTitle, else AXDescription (Chrome's untitled bookmarks), one clean line of at most 100
    /// characters and 255 UTF-8 bytes. A title of "" stays "": an image-only item's description does
    /// not stand in.
    public static func displayTitle(title: String?, description: String?) -> String {
        MenuText.label(title ?? description ?? "", limit: titleLimit, maxBytes: titleBytes)
    }

    /// The shortcut as the Mac draws it, or nil for none. The key, first match wins: the glyph when
    /// it has a name in `glyphs`; else the character (a special one from `characters`, U+F704–U+F726
    /// as F1–F35, any other private-use character as no key at all, a printable one as itself, as
    /// Accessibility gives it: uppercase letters, as the Mac draws them); else the virtual key from
    /// `virtualKeys`. A glyph not in the table (dictation's 150) falls to its character ("🎤").
    /// Then the modifiers in Apple's order: "fn " (bit 16), ⌃ (4), ⌥ (2), ⇧ (1), then ⌘ unless
    /// bit 8 (no Command) is set. Modifiers alone decide nothing: every item has them (0 or 8).
    /// At most `keyLimit` characters and `keyBytes` UTF-8 bytes, else nil.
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
                let printable = MenuText.label(char, limit: keyLimit + 1)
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
        return text.count <= keyLimit && text.utf8.count <= keyBytes ? text : nil
    }

    /// AXMenuItemCmdChar's special characters.
    public static let characters: [String: String] = [
        "\u{8}": "⌫", "\u{7f}": "⌫", "\u{1b}": "⎋", "\r": "↩", "\u{3}": "⌤", "\t": "⇥", " ": "Space",
        "\u{F700}": "↑", "\u{F701}": "↓", "\u{F702}": "←", "\u{F703}": "→", "\u{F728}": "⌦",
        "\u{F729}": "↖", "\u{F72B}": "↘", "\u{F72C}": "⇞", "\u{F72D}": "⇟",
    ]

    /// AXMenuItemCmdGlyph: Carbon's Menus.h glyph codes.
    public static let glyphs: [Int: String] = {
        var g: [Int: String] = [2: "⇥", 4: "⌤", 9: "Space", 10: "⌦", 11: "↩", 23: "⌫", 27: "⎋", 28: "⌧", 98: "⇞",
                                100: "←", 101: "→", 102: "↖", 104: "↑", 105: "↘", 106: "↓", 107: "⇟"]
        for n in 1...12 { g[110 + n] = "F\(n)" }           // 111–122: F1–F12
        for n in 13...15 { g[122 + n] = "F\(n)" }          // 135–137: F13–F15
        return g
    }()

    /// AXMenuItemCmdVirtualKey: Events.h key codes.
    public static let virtualKeys: [Int: String] = [
        36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 53: "⎋", 76: "⌤", 115: "↖", 116: "⇞", 117: "⌦", 119: "↘", 121: "⇟",
        123: "←", 124: "→", 125: "↓", 126: "↑",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10",
        103: "F11", 111: "F12",
    ]
}

/// A path: an item's indexes from the menu bar, [3, 4, 1], as Accessibility lists them (separators
/// count). The first is at least 1 (0 is the Apple menu, never mirrored); 1 to 8 parts, each 0…9999.
/// Its `id` ("3.4.1") names it in logs, caches and records; Sill's id strings (1 to 4 ASCII digits a
/// part, no leading zeros) parse with `init?(_:)`, so each item has exactly one id.
public struct MenuPath: Hashable, Sendable {
    public static let maxDepth = 8
    public let indexes: [Int]

    public init?(_ id: String) {
        let parts = id.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...Self.maxDepth).contains(parts.count) else { return nil }
        var indexes: [Int] = []
        for part in parts {
            guard (1...4).contains(part.count),
                  part.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }),
                  part == "0" || part.first != "0",
                  let n = Int(part) else { return nil }
            indexes.append(n)
        }
        guard indexes[0] >= 1 else { return nil }
        self.indexes = indexes
    }

    public init?(indexes: [Int]) {
        guard (1...Self.maxDepth).contains(indexes.count), indexes[0] >= 1,
              indexes.allSatisfy({ (0...9999).contains($0) }) else { return nil }
        self.indexes = indexes
    }

    public var id: String { indexes.map(String.init).joined(separator: ".") }
    /// The menu it is in: nil for one of the bar's menus.
    public var parent: MenuPath? { indexes.count > 1 ? MenuPath(indexes: Array(indexes.dropLast())) : nil }
    /// An item of this menu; nil past the depth or index limits.
    public func child(_ i: Int) -> MenuPath? { MenuPath(indexes: indexes + [i]) }
    /// Every menu on the way from the bar, this one last: [4, 21, 0] → 4, 4.21, 4.21.0.
    public var lineage: [MenuPath] {
        (1...indexes.count).compactMap { MenuPath(indexes: Array(indexes.prefix($0))) }
    }
}

/// Text from another app (a menu's title, its shortcut, an app's name) before it reaches the Viewer,
/// a log line or a cache: Sill's SafeText.label. Whitespace of every kind becomes one space, other
/// control and format characters are removed (the bidirectional overrides and isolates among them,
/// and zero-width characters), runs of spaces collapse to one, the ends are trimmed, and at most
/// `limit` characters (grapheme clusters) and `maxBytes` UTF-8 bytes are kept.
enum MenuText {
    static let labelLimit = 64

    static func label(_ text: String, limit: Int = labelLimit, maxBytes: Int = .max) -> String {
        var scalars = String.UnicodeScalarView()
        var pendingSpace = false
        for s in text.unicodeScalars {
            if s.properties.isWhitespace || s.properties.generalCategory == .lineSeparator
                || s.properties.generalCategory == .paragraphSeparator {
                pendingSpace = !scalars.isEmpty
                continue
            }
            switch s.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned:
                continue
            default:
                break
            }
            if pendingSpace { scalars.append(" "); pendingSpace = false }
            scalars.append(s)
        }
        var out = String(scalars)
        if out.count > limit {
            // By characters, so a letter and its combining marks or an emoji stay whole.
            out = String(out.prefix(limit))
            while out.last == " " { out.removeLast() }
        }
        while out.utf8.count > maxBytes {
            out.removeLast()
            while out.last == " " { out.removeLast() }
        }
        return out
    }

    /// `text` cleaned for a log line or the wire, at most `maxBytes` UTF-8 bytes.
    static func bounded(_ text: String, maxBytes: Int, limit: Int = .max) -> String {
        label(text, limit: limit, maxBytes: maxBytes)
    }
}
