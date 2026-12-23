// Derived from Sill (github.com/Saffsanity/sill) iOSClient/MacMenuState.swift at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display.
// SPDX-License-Identifier: Apache-2.0

public import DarkoCore
import SillText

/// One session's view of the Mac's menus: the top level the Host last sent, and the rules for what a
/// menu shows when it opens and when a row may be pressed. Pure logic; MacMenuModel owns one on the main
/// actor, and MacMenuElements turns it into menus.
///
/// The rules:
/// 1. Nothing before the first top level: until one has arrived, for all this Viewer knows, the Host
///    is an older one. A menu opened then (only ever after a tear-down) is "Not connected.".
/// 2. A top level replaces the one before, unless it is older: versions only move forward within a
///    connection (serial-number arithmetic, RFC 1982, so a wrap past 2³² − 1 is still forward), and one
///    behind the current one (a large top level on the bulk stream overtaken by a newer small one on the
///    control stream) is dropped (`accepts`); the same version refreshes it (stale, its note). A new
///    version settles every waiting fetch of another version with "The menus changed. Open the menu
///    again." (MacMenuModel).
/// 3. One fetch per menu: opening a menu whose fetch is waiting joins it (UIKit may ask a provider
///    more than once), and one request goes out (MacMenuModel). It carries the title the menu was
///    shown under: the Host reads the menu only while the item at its path still has that title.
/// 5. An answer whose version is not the fetch's settles it with "The menus changed…". A menu whose
///    row came from another version than the current one is settled so at once, unasked: its path is
///    a place in an older tree.
/// 6. Timeout: the source's (the glue's), as a note.
/// 7. Stale (the Host reports the app not answering): no menu is fetched, each settles with the note
///    alone; an answer that is stale shows its rows, every one disabled, under the note.
/// 8. Presses: never for a disabled row, never before a top level; while stale, refused here with
///    the note, unsent. A refused press is told to the user; a pressed one is nothing: the Mac shows
///    the result.
/// 9. `reset` (every tear-down) empties everything (MacMenuModel settles what waits with
///    "Not connected.").
/// 10. `sections`: separators split the items into sections, leading, trailing and doubled ones
///    dropped; an item without a title is dropped; a mark "-" or "–" is mixed, any other mark on;
///    `more > 0` adds a last disabled row "‹n› more on the Mac"; no rows at all, no note and nothing
///    more gives one disabled row, "No items". A stale answer or a refusal carries its note.
/// 11. A menu of the top level asks by what it showed: UIKit rebuilds the iPad's bar lazily (at the
///    next key event or focus change, measured), so a bar menu can have been built from an older top
///    level than the current one, even another session's: versions start again at each launch of the
///    Host, so a reconnect, or another Mac, can reach the version it was built in with other menus.
///    So its own path only while the current top level's menu there has its title; else the path of
///    the current top level's first menu with the same title (the old app's File finds the new app's
///    File); with no such menu, none (`barMenuPath`).
///
/// What the Mac sends is cleaned here as any text from the Mac is. The top level keeps one menu per
/// index: the iPad's bar gives each an identifier made from it, and two equal identifiers in one build throw.
public struct MacMenuState: Equatable, Sendable {
    /// One row of a menu as the Viewer draws it.
    public struct Row: Equatable, Sendable {
        public enum Kind: Equatable, Sendable { case item, submenu, note }
        public enum Mark: Equatable, Sendable { case off, on, mixed }
        public var kind: Kind
        /// The Mac's path ([2, 9]); empty for a note.
        public var path: [UInt16] = []
        public var title: String
        /// The Mac's shortcut as text ("⇧⌘S"), shown as the row's subtitle, never a key command.
        public var key: String?
        public var enabled: Bool
        public var mark: Mark = .off
        /// The tree version the row was sent in: its fetch or its press carries it, so the Host refuses
        /// one from an older tree instead of acting on whatever sits at that place now.
        public var version: UInt32 = 0
        /// The app the row belongs to: a press carries it.
        public var appPID: Int32 = 0

        /// A disabled row of words: a note, "No items", "‹n› more on the Mac".
        static func note(_ text: String) -> Row { Row(kind: .note, title: text, enabled: false) }
    }

    /// What an opened menu gets: its sections, or words of the Viewer's own (a timeout, the menus changed,
    /// not connected).
    public enum Content: Equatable, Sendable {
        case sections([[Row]])
        case message(String)
    }

    public static let changedNote = "The menus changed. Open the menu again."
    public static let notConnected = "Not connected."
    public static func noAnswer(mac: String) -> String { "\(mac.isEmpty ? "The Mac" : mac) didn’t answer. Open the menu again." }

    public private(set) var version: UInt32?
    public private(set) var app: String?
    /// The top level, each a `.submenu` row, in the Mac's order.
    public private(set) var menus: [Row] = []
    /// The app did not answer the Mac's last read in time: every menu shows disabled, under `note`.
    public private(set) var stale = false
    public private(set) var note: String?

    public init() {}

    /// Whether the Menus button shows: menus, or a note to show (no Accessibility on the Mac).
    public var hasMenus: Bool { !menus.isEmpty || note != nil }

    // MARK: From the Host

    /// Whether `version` is newer than `current`, or the same, in serial-number arithmetic (RFC 1982):
    /// forward by less than 2³¹, so 0 follows 2³² − 1. Exactly 2³¹ apart is behind.
    public static func isCurrentOrNewer(_ version: UInt32, than current: UInt32) -> Bool {
        Int32(bitPattern: version &- current) >= 0
    }

    /// Whether a top level would be taken (rule 2): the first one, the same version (a refresh), or a newer
    /// one; never one older than the current version.
    public func accepts(_ top: DarkoMenuBarTree) -> Bool {
        version.map { Self.isCurrentOrNewer(top.version, than: $0) } ?? true
    }

    /// A top level (rules 1 and 2), with the words to show for it when there are any. True when what the bar
    /// and the Menus button draw changed; one older than the current version (`accepts`) is dropped and
    /// changes nothing.
    public mutating func receive(_ top: DarkoMenuBarTree, note words: String?) -> Bool {
        guard accepts(top) else { return false }
        let before = self
        version = top.version
        app = Self.clean(top.app, limit: 64)
        stale = top.flags.contains(.stale)
        note = Self.clean(words)
        if stale, note == nil { note = "\(app ?? "The app") isn’t responding." }
        menus = top.status == .ok ? Self.topRows(top) : []
        return self != before
    }

    /// What a fetch's answer shows (rules 5, 7 and 10): another version than the one asked for, or than
    /// the current top level's, says the menus changed.
    public func content(for answer: Result<DarkoMenuBarTree, MacMenuNote>, version asked: UInt32) -> Content {
        switch answer {
        case .failure(let note):
            return .message(Self.clean(note.text) ?? Self.changedNote)
        case .success(let menu):
            guard menu.version == asked, version == asked else { return .message(Self.changedNote) }
            return .sections(Self.sections(menu))
        }
    }

    // MARK: From the Viewer

    /// What a menu opened at `path`, its row from version `asked`, gets at once (rules 1, 5 and 7); nil: ask
    /// the Mac.
    public func settled(path: [UInt16], version asked: UInt32) -> Content? {
        guard let version else { return .message(Self.notConnected) }
        guard asked == version, !path.isEmpty else { return .message(Self.changedNote) }
        return stale ? .sections([[.note(note ?? Self.changedNote)]]) : nil
    }

    /// Rule 11: the path a menu of the top level built as `builtPath` under `title` asks for now: its own
    /// while the current top level's menu there has that title, else the current top level's first menu
    /// of that title; nil when there is none (or no top level).
    public func barMenuPath(builtPath: [UInt16], title: String) -> [UInt16]? {
        if menus.contains(where: { $0.path == builtPath && $0.title == title }) { return builtPath }
        return menus.first { $0.title == title }?.path
    }

    /// Whether a chosen row can be pressed at all (rule 8): an enabled item, once there is a top level.
    public func canPress(_ row: Row) -> Bool { version != nil && row.kind == .item && row.enabled }

    // MARK: Rows

    /// A menu's items as rows in sections (rule 10), every row disabled when it is stale.
    static func sections(_ menu: DarkoMenuBarTree) -> [[Row]] {
        var out: [[Row]] = []
        if let note = clean(menu.note) { out.append([.note(note)]) }
        for group in menu.items.split(whereSeparator: \.isSeparator) {
            let rows = group.compactMap { row($0, of: menu) }
            if !rows.isEmpty { out.append(rows) }
        }
        if menu.more > 0 { out.append([.note("\(menu.more) more on the Mac")]) }
        return out.isEmpty ? [[.note("No items")]] : out
    }

    /// The top level's rows: those with a title and an index no earlier menu has.
    private static func topRows(_ top: DarkoMenuBarTree) -> [Row] {
        var seen = Set<UInt16>()
        return top.items.filter { !$0.isSeparator }.compactMap { row($0, of: top) }.filter { seen.insert($0.path[0]).inserted }
    }

    /// One item of `tree` as a row; nil without a title.
    private static func row(_ item: DarkoMenuBarItem, of tree: DarkoMenuBarTree) -> Row? {
        guard let title = clean(item.title, limit: 100) else { return nil }
        let isTop = tree.path.isEmpty
        let kind: Row.Kind = item.hasSubmenu || isTop ? .submenu : .item
        let mark = clean(item.mark, limit: 1)
        return Row(kind: kind, path: tree.path + [item.index], title: title, key: kind == .item ? clean(item.key, limit: 16) : nil,
                   enabled: item.isEnabled && (isTop || !tree.flags.contains(.stale)),
                   mark: mark == nil ? .off : mark == "-" || mark == "–" ? .mixed : .on, version: tree.version, appPID: tree.appPID)
    }

    /// `text` as one line of at most `limit` characters; nil when nothing is left.
    static func clean(_ text: String?, limit: Int = 300) -> String? {
        let line = SafeText.label(text ?? "", limit: limit)
        return line.isEmpty ? nil : line
    }
}
