// Derived from Sill (github.com/Saffsanity/sill) Tests/checks/menus/main.swift (its MenuFormat and MenuPath checks) at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display.
// SPDX-License-Identifier: Apache-2.0
//
// MenuFormat: titles, shortcuts (⇧⌘S, ⌃⌘←, F5, fn), separators and custom views; MenuPath.

import DarkoCore
import SillMenuMirror
import Testing

@Suite("Menus: MenuFormat")
struct SillMenuFormatTests {
    func key(_ char: String? = nil, _ modifiers: Int? = 0, vk: Int? = nil, glyph: Int? = nil) -> String? {
        MenuFormat.shortcut(char: char, modifiers: modifiers, virtualKey: vk, glyph: glyph)
    }

    @Test("Shortcuts as the Mac draws them: ⇧⌘S, ⌃⌘←, F5, fn")
    func shortcuts() {
        #expect(key("S", 1) == "⇧⌘S")
        #expect(key("S", 0) == "⌘S")
        #expect(key("\u{F702}", 4) == "⌃⌘←")                 // AXMenuItemCmdChar's left arrow
        #expect(key("\u{F708}", 8) == "F5")                  // U+F704 + 4, bit 8: no Command
        #expect(key(nil, 8, vk: 96) == "F5")                 // the virtual key when there is no character
        #expect(key("F", 16 | 4 | 8) == "fn ⌃F")
        #expect(key("Q", 1 | 2 | 4) == "⌃⌥⇧⌘Q")              // Apple's order: ⌃ ⌥ ⇧ ⌘
        #expect(key(nil, 0, glyph: 23) == "⌘⌫")              // a glyph with a name wins
        #expect(key("x", 0, glyph: 111) == "⌘F1")
        #expect(key("\u{1b}", 8) == "⎋")
        #expect(key(" ", 0) == "⌘Space")
        #expect(key("🎤", 8, glyph: 150) == "🎤")             // a glyph not in the table falls to its character
    }

    @Test("No shortcut: nothing given, modifiers alone, an unnamed private-use key, too long")
    func noShortcut() {
        #expect(key(nil, 0) == nil)
        #expect(key("", 1) == nil)
        #expect(key("\u{F7FF}", 0) == nil)                   // private use with no name: nothing readable
        #expect(key(String(repeating: "W", count: 16), 0) == nil)   // 17 characters with ⌘
        #expect(key(String(repeating: "あ", count: 11), 8) == nil)  // 11 characters, 33 bytes: past the wire's 32
    }

    @Test("Titles: AXTitle, else AXDescription; one clean line, 100 characters and 255 bytes at most")
    func titles() {
        #expect(MenuFormat.displayTitle(title: "Save As…", description: "ignored") == "Save As…")
        #expect(MenuFormat.displayTitle(title: nil, description: "Bookmark") == "Bookmark")   // Chrome's untitled bookmarks
        #expect(MenuFormat.displayTitle(title: "", description: "image") == "")              // "" stays "": no stand-in
        #expect(MenuFormat.displayTitle(title: "  Open\n\tRecent  ", description: nil) == "Open Recent")
        #expect(MenuFormat.displayTitle(title: "a\u{202E}b\u{200B}c", description: nil) == "abc")   // bidi override, zero width
        #expect(MenuFormat.displayTitle(title: String(repeating: "x", count: 150), description: nil).count == 100)
        let wide = MenuFormat.displayTitle(title: String(repeating: "語", count: 100), description: nil)
        #expect(wide.utf8.count <= 255)
        #expect(wide.count == 85)
    }

    @Test("Items: separators, leaves, submenus, disabled, marks")
    func items() {
        #expect(MenuFormat.item(RawMenuItem(title: "", enabled: false), index: 3) == .separator(index: 3))
        #expect(MenuFormat.item(RawMenuItem(title: "", enabled: true), index: 3) == nil)   // image-only, not a separator
        let save = MenuFormat.item(RawMenuItem(title: "Save", enabled: true, char: "S", modifiers: 0), index: 4)
        #expect(save == DarkoMenuBarItem(index: 4, title: "Save", key: "⌘S"))
        let recent = MenuFormat.item(RawMenuItem(title: "Open Recent", childCount: 1, firstChildRole: "AXMenu"), index: 2)
        #expect(recent?.hasSubmenu == true)
        #expect(recent?.isEnabled == true)                                    // missing AXEnabled counts as enabled
        let off = MenuFormat.item(RawMenuItem(title: "Undo", enabled: false), index: 0)
        #expect(off?.isEnabled == false)
        let on = MenuFormat.item(RawMenuItem(title: "Wrap", mark: "✓"), index: 1)
        #expect(on?.mark == "✓")
        #expect(MenuFormat.item(RawMenuItem(title: "Plain", mark: ""), index: 1)?.mark == "")
        #expect(MenuFormat.item(RawMenuItem(title: "France", mark: "🇫🇷"), index: 1)?.mark == "", "over the wire's 4 bytes")
    }

    @Test("Custom views and untitled items are never shown")
    func customViews() {
        // Finder's Tags: a titled item whose child is a custom view (AXGroup), not an AXMenu.
        #expect(MenuFormat.item(RawMenuItem(title: "Tags", childCount: 1, firstChildRole: "AXGroup"), index: 9) == nil)
        #expect(MenuFormat.item(RawMenuItem(title: nil, description: nil), index: 9) == nil)
    }

    @Test("The bar's menus: a title, every one a submenu")
    func topItems() {
        #expect(MenuFormat.topItem(RawMenuItem(title: "File"), index: 2) == DarkoMenuBarItem(index: 2, flags: .submenu, title: "File"))
        #expect(MenuFormat.topItem(RawMenuItem(title: "Window", enabled: false), index: 6)?.isEnabled == false)
        #expect(MenuFormat.topItem(RawMenuItem(title: ""), index: 2) == nil)
    }

    @Test("MenuPath: 1 to 8 parts, the first at least 1")
    func paths() {
        #expect(MenuPath([0, 1]) == nil)                      // the Apple menu
        #expect(MenuPath([]) == nil)
        #expect(MenuPath(Array(repeating: 1, count: 9)) == nil)
        let p = MenuPath([4, 21, 0])
        #expect(p?.id == "4.21.0")
        #expect(p?.lineage.map(\.id) == ["4", "4.21", "4.21.0"])
        #expect(MenuPath(Array(repeating: 1, count: 8))?.child(2) == nil)
    }
}
