// Derived from Sill (github.com/Saffsanity/sill) iOSClient/MacMenuState.swift at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display: public and Sendable; the source is the async MacMenuSource, so tokens, the waiting fetches and their keys, the choices awaiting answers, `expire` and `connectionReplaced` move out (MacMenuModel joins equal fetches and settles them; the glue owns tokens and the timeout), and `fetch` returns the request to make (`Fetch.ask`) or what the menu gets at once; a row carries its path ([Int]) and the app's PID instead of a string id; `receive` takes a MacMenuTop and drops one older than the current version (RFC 1982 serial arithmetic: `accepts`), and `content(for:version:)` turns a fetch's answer into a menu's content (rules 5, 7 and 10); `barMenuPath` is rule 11 by path. Pure: Foundation only, every platform.
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// One session's view of the Mac's menus: the top level the Host last sent, and the rules for what a
/// menu shows when it opens and when a row may be pressed. Pure logic (no UIKit), so macOS `swift test`
/// checks it; MacMenuModel owns one on the main actor, and MacMenuElements turns it into menus.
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
/// What the Mac sends is cleaned here as any text from the Mac is: titles to 100 characters,
/// shortcuts to 16, notes to 300. The top level keeps at most 32 menus, each with an index of 1…9999
/// that no earlier menu has: the iPad's bar gives each an identifier made from it, and two equal
/// identifiers in one build throw.
public struct MacMenuState: Equatable, Sendable {
    /// One row of a menu as the Viewer draws it.
    public struct Row: Equatable, Sendable {
        public enum Kind: Equatable, Sendable { case item, submenu, note }
        public enum Mark: Equatable, Sendable { case off, on, mixed }
        public var kind: Kind
        /// The Mac's path ([2, 9]); empty for a note.
        public var path: [Int]
        public var title: String
        /// The Mac's shortcut as text ("⇧⌘S"), shown as the row's subtitle, never a key command.
        public var key: String?
        public var enabled: Bool
        public var mark: Mark
        /// The tree version the row was sent in: its fetch or its press carries it, so the Host refuses
        /// one from an older tree instead of acting on whatever sits at that place now.
        public var version: UInt32?
        /// The app the row belongs to: a press carries it.
        public var appPID: Int32

        public init(kind: Kind, path: [Int] = [], title: String, key: String? = nil, enabled: Bool = true,
                    mark: Mark = .off, version: UInt32? = nil, appPID: Int32 = 0) {
            self.kind = kind; self.path = path; self.title = title; self.key = key
            self.enabled = enabled; self.mark = mark; self.version = version; self.appPID = appPID
        }

        /// "2.9": the path as one string (logs, the bar's identifiers).
        public var id: String { path.map(String.init).joined(separator: ".") }

        /// A disabled row of words: a note, "No items", "‹n› more on the Mac".
        public static func note(_ text: String) -> Row { Row(kind: .note, title: text, enabled: false) }
    }

    public typealias Section = [Row]

    /// What an opened menu gets: its sections (`more`: how many items the Mac left out), or words of
    /// the Viewer's own (a timeout, the menus changed, not connected).
    public enum Content: Equatable, Sendable {
        case sections([Section], more: Int)
        case message(String)
    }

    /// A press that was not made: the warning, the announcement and the console line.
    public struct Refusal: Equatable, Sendable {
        public let title: String
        public let id: String
        public let note: String
        /// The Host refused it; false: never sent (stale here).
        public let byMac: Bool
        public var announcement: String { "Couldn’t choose \(title). \(note)" }
        public init(title: String, id: String, note: String, byMac: Bool) {
            self.title = title; self.id = id; self.note = note; self.byMac = byMac
        }
    }

    /// What `fetch` makes of an opened menu.
    public enum Fetch: Equatable, Sendable {
        /// Ask the source for the menu at `path`, shown as `title`, in `version`.
        case ask(path: [Int], title: String, version: UInt32)
        /// Settled at once, nothing asked.
        case settled(Content)
    }

    /// What `press` makes of a chosen row.
    public enum Press: Equatable, Sendable {
        case send(path: [Int], title: String, version: UInt32, appPID: Int32)
        case refused(Refusal)
    }

    /// The top level as the bar and the Menus button draw it: a change here rebuilds the bar and
    /// replaces the button's menu.
    public struct Top: Equatable, Sendable {
        public var version: UInt32?
        public var app: String?
        public var menus: [Row]
        public var stale: Bool
        public var note: String?
    }

    public static let changedNote = "The menus changed. Open the menu again."
    public static let notConnected = "Not connected."
    public static let noItems = "No items"
    public static func noAnswer(mac: String) -> String { "\(mac.isEmpty ? "The Mac" : mac) didn’t answer. Open the menu again." }
    public static func moreOnTheMac(_ count: Int) -> String { "\(count) more on the Mac" }
    public static let maxMenus = 32
    public static let titleLimit = 100, keyLimit = 16, noteLimit = 300

    public private(set) var version: UInt32?
    public private(set) var app: String?
    public private(set) var appPID: Int32 = 0
    /// The top level, each a `.submenu` row, in the Mac's order.
    public private(set) var menus: [Row] = []
    public private(set) var stale = false
    public private(set) var note: String?

    public init() {}

    /// Whether the Menus button shows: menus, or a note to show (no Accessibility on the Mac).
    public var hasMenus: Bool { !menus.isEmpty || note != nil }
    public var top: Top { Top(version: version, app: app, menus: menus, stale: stale, note: note) }

    // MARK: From the Host

    /// Whether `version` is newer than `current`, or the same, in serial-number arithmetic (RFC 1982):
    /// forward by less than 2³¹, so 0 follows 2³² − 1. Exactly 2³¹ apart is behind.
    public static func isCurrentOrNewer(_ version: UInt32, than current: UInt32) -> Bool {
        Int32(bitPattern: version &- current) >= 0
    }

    /// Whether a top level would be taken (rule 2): the first one, the same version (a refresh), or a newer
    /// one; never one older than the current version.
    public func accepts(_ m: MacMenuTop) -> Bool {
        guard let current = version else { return true }
        return Self.isCurrentOrNewer(m.version, than: current)
    }

    /// A top level (rules 1 and 2). True when what the bar and the Menus button draw changed; one older
    /// than the current version (`accepts`) is dropped and changes nothing.
    public mutating func receive(_ m: MacMenuTop) -> Bool {
        guard accepts(m) else { return false }
        let before = top
        version = m.version
        appPID = m.appPID
        app = Self.clean(m.app, limit: 64)
        stale = m.stale
        note = Self.clean(m.note, limit: Self.noteLimit)
        if stale, note == nil { note = "\(app ?? "The app") isn’t responding." }
        menus = Self.topRows(m.menus, version: m.version, appPID: m.appPID)
        return top != before
    }

    /// What a fetch's answer shows (rules 5, 7 and 10): another version than the one asked for, or than
    /// the current top level's, says the menus changed.
    public func content(for answer: Result<MacMenuPage, MacMenuNote>, version asked: UInt32) -> Content {
        switch answer {
        case .failure(let note):
            return .message(Self.clean(note.text, limit: Self.noteLimit) ?? Self.changedNote)
        case .success(let page):
            guard page.version == asked, version == asked else { return .message(Self.changedNote) }
            let more = max(0, page.more)
            return .sections(Self.sections(page.items, path: page.path, stale: page.stale, note: page.note, more: more,
                                           version: asked, appPID: page.appPID), more: more)
        }
    }

    // MARK: From the Viewer

    /// A menu opened: the row's path and title, in the version the row came from. The request to make,
    /// or what it gets at once (rules 1, 5 and 7).
    public func fetch(path: [Int], title: String, version asked: UInt32?) -> Fetch {
        guard let current = version else { return .settled(.message(Self.notConnected)) }
        guard asked == current, !path.isEmpty else { return .settled(.message(Self.changedNote)) }
        if stale {
            return .settled(.sections(Self.sections([], path: path, stale: true, note: note, more: 0, version: current,
                                                    appPID: appPID), more: 0))
        }
        return .ask(path: path, title: title, version: current)
    }

    /// Rule 11: the path a menu of the top level built as `builtPath` under `title` asks for now: its own
    /// while the current top level's menu there has that title, else the current top level's first menu
    /// of that title; nil when there is none (or no top level).
    public func barMenuPath(builtPath: [Int], title: String) -> [Int]? {
        guard version != nil else { return nil }
        if menus.contains(where: { $0.path == builtPath && $0.title == title }) { return builtPath }
        return menus.first { $0.title == title }?.path
    }

    /// A row chosen: the press to send, carrying the version and the app the row came from, or a refusal
    /// made here (stale). Nil for a row that cannot be chosen (disabled, not an item, before a top level):
    /// nothing happens.
    public func press(_ row: Row) -> Press? {
        guard version != nil, row.kind == .item, row.enabled, !row.path.isEmpty, let v = row.version else { return nil }
        if stale { return .refused(Refusal(title: row.title, id: row.id, note: note ?? Self.changedNote, byMac: false)) }
        return .send(path: row.path, title: row.title, version: v, appPID: row.appPID)
    }

    /// The connection ended: nothing of it is kept.
    public mutating func reset() { self = MacMenuState() }

    // MARK: Rows

    /// A menu's items as rows in sections (rule 10), every row disabled when `stale`, each carrying
    /// `version` and `appPID`; an item's path is `path` plus its index.
    public static func sections(_ items: [MacMenuItem], path: [Int], stale: Bool, note: String?, more: Int,
                                version: UInt32?, appPID: Int32) -> [Section] {
        var out: [Section] = []
        if let note = clean(note, limit: noteLimit) { out.append([.note(note)]) }
        var section: Section = []
        for item in items {
            if item.separator {
                if !section.isEmpty { out.append(section) }
                section = []
                continue
            }
            guard let title = clean(item.title, limit: titleLimit) else { continue }
            let kind: Row.Kind = item.submenu ? .submenu : .item
            section.append(Row(kind: kind, path: path + [item.index], title: title,
                               key: kind == .item ? clean(item.key, limit: keyLimit) : nil,
                               enabled: item.enabled && !stale, mark: mark(item.mark), version: version, appPID: appPID))
        }
        if !section.isEmpty { out.append(section) }
        if more > 0 { out.append([.note(moreOnTheMac(more))]) }
        if out.isEmpty { out = [[.note(noItems)]] }
        return out
    }

    /// The Mac's mark: "-" or "–" mixed, any other on, none off.
    public static func mark(_ raw: String?) -> Row.Mark {
        guard let m = clean(raw, limit: 1) else { return .off }
        return m == "-" || m == "–" ? .mixed : .on
    }

    /// The top level's rows: those with a title and an index of 1…9999 that no earlier menu has, at most 32.
    public static func topRows(_ items: [MacMenuItem], version: UInt32?, appPID: Int32) -> [Row] {
        var rows: [Row] = []
        var seen = Set<Int>()
        for item in items where rows.count < maxMenus {
            guard isTopIndex(item.index), !seen.contains(item.index), !item.separator,
                  let title = clean(item.title, limit: titleLimit) else { continue }
            seen.insert(item.index)
            rows.append(Row(kind: .submenu, path: [item.index], title: title, enabled: item.enabled, version: version,
                            appPID: appPID))
        }
        return rows
    }

    /// One of the bar's menus: 1…9999 (the Apple menu, 0, is never sent).
    public static func isTopIndex(_ index: Int) -> Bool { (1...9999).contains(index) }

    /// `text` as one line of at most `limit` characters; nil when nothing is left.
    public static func clean(_ text: String?, limit: Int) -> String? {
        guard let text else { return nil }
        let s = MacMenuText.label(text, limit: limit)
        return s.isEmpty ? nil : s
    }
}
