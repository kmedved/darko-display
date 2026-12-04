// Derived from Sill (github.com/Saffsanity/sill) Sources/StreamProtocol/MacMenu.swift and Sources/StreamProtocol/SafeText.swift at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display: MacMenu's three JSON shapes become the neutral MacMenuTop (a top level) and MacMenuPage (one menu), MacMenuItem carries its accessibility child index and plain Bools instead of a string id and optionals, the kind 25 and 27 requests become the async MacMenuSource protocol (fetch and press, each returning its own answer, so the glue owns tokens and the timeout), MacMenuNote and MacMenuPressOutcome are new; SafeText.label is the internal MacMenuText.label. Pure: Foundation only, every platform.
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// One menu or item, as the Mac drew it and the Host sent it.
public struct MacMenuItem: Hashable, Sendable {
    /// Its index among its menu's accessibility children (the item's path is its menu's path plus
    /// this); for one of the bar's menus, its index in the bar (≥ 1: 0 is the Apple menu, never sent).
    public var index: Int
    public var title: String
    /// A separator: no title.
    public var separator: Bool
    public var enabled: Bool
    /// The Mac's mark: "✓" (on), "-" (mixed), or another single character an app set; nil unmarked.
    public var mark: String?
    /// The shortcut as the Mac draws it: "⇧⌘S", "⌃⌘←", "F5", "fn ⌃F". Display only: never a key command.
    public var key: String?
    /// Has items of its own, fetched when the menu opens.
    public var submenu: Bool

    public init(index: Int, title: String, separator: Bool = false, enabled: Bool = true, mark: String? = nil,
                key: String? = nil, submenu: Bool = false) {
        self.index = index; self.title = title; self.separator = separator; self.enabled = enabled
        self.mark = mark; self.key = key; self.submenu = submenu
    }
}

/// The streamed app's menu bar, as the Host last sent it (MENUBAR_TREE of kind top).
public struct MacMenuTop: Hashable, Sendable {
    /// The tree this belongs to: a path is good within one version only.
    public var version: UInt32
    /// The app whose menus these are (a press carries it; 0: none).
    public var appPID: Int32
    /// "Code"; "" for no app.
    public var app: String
    /// The bar's menus in the Mac's order, the Apple menu left out. Empty when there are none (nothing
    /// streams, no menu bar, no Accessibility: `note` says which when the Viewer should show it).
    public var menus: [MacMenuItem]
    /// The app did not answer the last read in time: every menu shows disabled, under `note`.
    public var stale: Bool
    public var note: String?

    public init(version: UInt32, appPID: Int32 = 0, app: String = "", menus: [MacMenuItem] = [], stale: Bool = false,
                note: String? = nil) {
        self.version = version; self.appPID = appPID; self.app = app; self.menus = menus; self.stale = stale
        self.note = note
    }
}

/// One menu's items, the answer to a fetch.
public struct MacMenuPage: Hashable, Sendable {
    public var version: UInt32
    public var appPID: Int32
    /// The menu's path from the bar.
    public var path: [Int]
    /// At most 500.
    public var items: [MacMenuItem]
    /// How many more items the Mac has.
    public var more: Int
    /// The app did not answer: whatever rows came show disabled, under `note`.
    public var stale: Bool
    public var note: String?

    public init(version: UInt32, appPID: Int32 = 0, path: [Int], items: [MacMenuItem] = [], more: Int = 0,
                stale: Bool = false, note: String? = nil) {
        self.version = version; self.appPID = appPID; self.path = path; self.items = items; self.more = more
        self.stale = stale; self.note = note
    }
}

/// Words a menu shows instead of its items: the Host's refusal ("The menus changed. Open the menu
/// again."), or the glue's own (a timeout, not connected).
public struct MacMenuNote: Error, Hashable, Sendable {
    public var text: String
    public init(_ text: String) { self.text = text }
}

/// What came of a press.
public enum MacMenuPressOutcome: Hashable, Sendable {
    /// The Host pressed it (or the app took longer than the timeout to answer: a dialog may be open).
    /// Nothing is shown: the Mac's picture says what happened.
    case pressed
    /// Not pressed, and why, in words the user is told (VoiceOver's announcement, a haptic).
    case refused(MacMenuNote)
}

/// Where the Mac's menus come from: darko-display's session glue (DarkoMenuSource over
/// DarkoViewerSession's MENUBAR_REQUEST / MENUBAR_INVOKE), or a stand-in. Main actor. Each call
/// returns exactly once: its answer, the Host's refusal, or the glue's timeout (4 s, or four of the
/// worst recent round trips) as a note.
@MainActor
public protocol MacMenuSource: AnyObject {
    /// The items of the menu at `path`, which the Viewer shows under `shownTitle`, in `version`. The Host
    /// reads it only while the item at `path` still has that title.
    func fetch(path: [Int], shownTitle: String, version: UInt32) async -> Result<MacMenuPage, MacMenuNote>
    /// Press the item at `path`, shown as `shownTitle`, in `version`, of the app `appPID`. The Host
    /// presses it only while its title is still that one.
    func press(path: [Int], shownTitle: String, version: UInt32, appPID: Int32) async -> MacMenuPressOutcome
}

/// Text from the Mac before it is shown: Sill's SafeText.label. Whitespace of every kind becomes one
/// space, other control and format characters are removed (the bidirectional overrides among them),
/// runs of spaces collapse to one, the ends are trimmed, and at most `limit` characters are kept.
enum MacMenuText {
    static func label(_ text: String, limit: Int) -> String {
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
            out = String(out.prefix(limit))
            while out.last == " " { out.removeLast() }
        }
        return out
    }
}
