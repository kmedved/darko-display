// Derived from Sill (github.com/Saffsanity/sill) Sources/SillHost/MenuPolicy.swift at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display: public and Sendable, compiled on every platform (pure: Foundation only); MenuCache keeps MirroredMenuItems; RequestRate serves one subscriber (the Glass Act session) instead of one per connection; MenuRefusal adds .locked (Sill's LockPolicy.menuNote) and .notAllowed (the session's last word before a press) and maps to MenuOutcome and MenuStatus, and its Accessibility note names Darko Host; RequestDeadline, SubmenuRecord, TopLevel, ShownTitle, PressDecision and MenuLog are Sill's rules unchanged; MenuLimits gathers the reader's and the mirror's caps (Sill's MenuReader.maxMenus/maxItems/readBudget and MenuMirror.maxKept), with darko-display's split Accessibility timeouts (0.25 s an attribute read, 1.0 s a menu's first children read and AXPress, where Sill used 1.0 s for every call).
// SPDX-License-Identifier: Apache-2.0

import Foundation

// The Mac's menus (Sill's docs/menu-bar-plan.md §4.2): the mirror's decisions as values, so they can
// be checked without Accessibility. Pure: Foundation only.

/// The caps every read keeps to, and the Accessibility timeouts it sets per element (never the
/// process-wide one, which would change every other Accessibility client of the Host's too).
public enum MenuLimits {
    /// The bar's menus read, the Apple menu not counted.
    public static let maxMenus = 32
    /// Items read of one menu; `more` counts the rest.
    public static let maxItems = 500
    /// The deepest path (a menu's or an item's).
    public static let maxDepth = MenuPath.maxDepth
    /// The elements the mirror keeps (for presses and for opening submenus) in one version.
    public static let maxKept = 5_000
    /// Seconds for one Accessibility attribute read of an element (its title, its role, the bar's
    /// children). The app answers on its main thread: a slow one (Blender: 6 ms a call) stays far
    /// inside it.
    public static let attributeTimeout: Float = 0.25
    /// Seconds for the first read of a menu's children, which makes the app validate the menu
    /// (`menuNeedsUpdate:`, `validateMenuItem:` for each item), and for AXPress, which an app may answer
    /// only after its action.
    public static let openTimeout: Float = 1.0
    /// Seconds for one menu's items: past it the read stops after the item in hand and `more` counts the
    /// rest. One call can take up to `openTimeout`, so a read ends by about 2.5 s, inside a Viewer's 4 s.
    public static let readBudget = 1.5
}

/// One menu's items as last read, per path, with the title the menu had then. AppKit validates a menu
/// when it is read and throttles that to about once a second per menu (measured): a read within the
/// second returns the state computed at the last one. So the cache answers only where a read now
/// would return the same thing: a read of less than a second ago made while the app was frontmost
/// answers any fetch; one made while it was not (an inactive app's states) answers only while the
/// app is still not frontmost. Once the app has been brought forward, the menu is read again when
/// `revalidation` has passed since that read, so that AppKit validates it anew for an active app.
/// And only a fetch that shows the menu under the title it was read under: a path is a place, and
/// what a Viewer asks for is the menu it was shown there.
public struct MenuCache: Sendable {
    /// A read answers fetches for this long.
    public static let lifetime = 1.0
    /// AppKit validates a menu again only after about a second: Sill's probe's reads 0.43 and 0.83 s
    /// after a validation got none, 1.03, 1.29 and 1.83 s after did.
    public static let revalidation = 1.05

    public struct Entry: Equatable, Sendable {
        /// The menu's own title when it was read (the item that opens it, as a Viewer is shown it).
        public let title: String
        public let items: [MirroredMenuItem]
        public let more: Int
        public let at: Double
        public let appWasFrontmost: Bool
        public init(title: String, items: [MirroredMenuItem], more: Int, at: Double, appWasFrontmost: Bool) {
            self.title = title; self.items = items; self.more = more; self.at = at; self.appWasFrontmost = appWasFrontmost
        }
    }

    private var entries: [String: Entry] = [:]

    public init() {}

    public mutating func store(_ id: String, _ entry: Entry) { entries[id] = entry }

    /// An entry to answer from: read less than `lifetime` ago while the app was frontmost; or while
    /// it was not, when `frontmostNow` is false too (AppKit would answer a read now from that same
    /// validation). Asked with `frontmostNow: true` before the app is brought forward, and again
    /// after with what that found. Only for `title`, the one the menu was read under.
    public func fresh(_ id: String, title: String, now: Double, frontmostNow: Bool) -> Entry? {
        guard let e = entries[id], ShownTitle.matches(now: e.title, shown: title), now - e.at < Self.lifetime,
              e.appWasFrontmost || !frontmostNow else { return nil }
        return e
    }

    /// How long to wait before reading `id` again, the app now frontmost: the rest of
    /// `revalidation` after a read made while it was not (a read sooner would return that inactive
    /// validation); else 0.
    public func wait(_ id: String, now: Double) -> Double {
        guard let e = entries[id], !e.appWasFrontmost, now - e.at < Self.revalidation else { return 0 }
        return Self.revalidation - (now - e.at)
    }

    public mutating func clear() { entries = [:] }
    public var isEmpty: Bool { entries.isEmpty }
}

/// Whether the item at a path is still the one a Viewer was shown there: its title now (as a Viewer
/// is shown it, `MenuFormat.displayTitle`) is the one the Viewer showed. An empty or missing title
/// never matches: no Viewer was shown one. A fetch's menu and a press's item are judged by this.
public enum ShownTitle {
    public static func matches(now: String?, shown: String?) -> Bool {
        guard let now, !now.isEmpty else { return false }
        return now == shown
    }
}

/// How long a Viewer waits for the answer to a fetch: 4 s, or four of its worst recent round trips
/// on a slow link. Requests are served one at a time, so a fetch can wait its turn behind others (a
/// pointer sweeping the iPad's bar opens a menu at a time, and a slow app takes a while each): one
/// whose answer could no longer reach its Viewer in time is not read at all, since the Viewer has
/// settled it and drops the answer, and a read stops in time for its answer to arrive. A press that
/// waited that long is refused (`late`) rather than made seconds after it was chosen.
public enum RequestDeadline {
    public static let deviceWait = 4.0
    /// An answer is sent at least this long before it would reach its Viewer too late.
    public static let margin = 0.1

    /// The Viewer's wait, from the connection's worst round trip of a recent second, in ms (nil or
    /// negative: none measured yet).
    public static func wait(rttMs: Int?) -> Double { max(deviceWait, 4 * seconds(rttMs)) }

    /// How long after a request arrived its answer can still go out: the Viewer's wait, less one
    /// round trip (its clock started half of one before the request arrived, and the answer takes
    /// the other half) and `margin`.
    public static func answerBy(rttMs: Int?) -> Double { wait(rttMs: rttMs) - seconds(rttMs) - margin }

    /// Whether a request that has waited `waited` seconds for its turn is past `answerBy`.
    public static func expired(waited: Double, rttMs: Int?) -> Bool { waited >= answerBy(rttMs: rttMs) }

    private static func seconds(_ rttMs: Int?) -> Double { Double(max(0, rttMs ?? 0)) / 1000 }
}

/// The submenus read in the current tree version: at each path, the title a Viewer was shown for it.
/// A path is a place (Accessibility's child indexes), and an app can add or remove items above a
/// submenu in place, which moves no top-level title: within one version a path must still name one
/// item, so a read that finds, among the places it covers, another title where a submenu was read, or
/// no submenu there, means the tree changed under the version, and the version moves (the mirror's
/// `treeChanged`). Leaves are not recorded: nothing is read below them, and a press checks its own
/// title. At most `limit` places: past that the version moves too, and the record starts again.
public struct SubmenuRecord: Sendable {
    public static let limit = 20_000
    /// The mirror keeps at most this many elements in one version (`MenuLimits.maxKept`).
    public static let maxKept = MenuLimits.maxKept
    /// By the menu's id, each submenu's title by its index there.
    private var byMenu: [String: [Int: String]] = [:]
    public private(set) var count = 0

    public init() {}

    /// A read of the menu `menu` found these items among its first `examined` children: each one's
    /// index, the title a Viewer is shown, and whether it opens a menu. False when a submenu recorded
    /// at one of those places is not there now, or not under its title: the tree changed, and
    /// nothing is recorded. Otherwise every submenu found is recorded.
    public mutating func read(menu: String, found: [(index: Int, title: String, submenu: Bool)], examined: Int) -> Bool {
        let recorded = byMenu[menu] ?? [:]
        var now: [Int: String] = [:]
        for f in found where f.submenu && now[f.index] == nil { now[f.index] = f.title }
        for (index, title) in recorded where index < examined && now[index] != title { return false }
        let merged = recorded.merging(now) { _, new in new }
        let added = merged.count - recorded.count
        guard count + added <= Self.limit else { return false }
        count += added
        byMenu[menu] = merged
        return true
    }

    /// The title recorded for the submenu at `id` ("4.21"), or nil: none read there in this version
    /// (or `id` is one of the bar's menus, which the top level has).
    public func title(of id: String) -> String? {
        guard let dot = id.lastIndex(of: "."), let index = Int(id[id.index(after: dot)...]) else { return nil }
        return byMenu[String(id[..<dot])]?[index]
    }

    public mutating func clear() { byMenu = [:]; count = 0 }
}

/// The subscriber's requests of the last second: at most 20 fetches and 4 presses (a sweep across the
/// iPad's bar opens a menu at a time; a person chooses far fewer), and one "ignored" line a second at
/// most. What is refused does not count.
public struct RequestRate: Sendable {
    public static let fetchesPerSecond = 20, pressesPerSecond = 4

    private var fetches: [Double] = []
    private var presses: [Double] = []
    private var lastIgnoredLine: Double?

    public init() {}

    public mutating func allowFetch(now: Double) -> Bool { Self.allow(&fetches, limit: Self.fetchesPerSecond, now: now) }
    public mutating func allowPress(now: Double) -> Bool { Self.allow(&presses, limit: Self.pressesPerSecond, now: now) }

    /// True at most once a second: whether an "ignored" line may print now.
    public mutating func ignoredLineDue(now: Double) -> Bool {
        if let last = lastIgnoredLine, now - last < 1 { return false }
        lastIgnoredLine = now
        return true
    }

    private static func allow(_ arrivals: inout [Double], limit: Int, now: Double) -> Bool {
        arrivals.removeAll { now - $0 >= 1 }
        guard arrivals.count < limit else { return false }
        arrivals.append(now)
        return true
    }
}

/// The bar's menus as last read: only a change here (with the app's own change) moves the version.
public struct TopLevel: Equatable, Sendable {
    public var titles: [String]
    public var enabled: [Bool]
    public init(titles: [String], enabled: [Bool]) { self.titles = titles; self.enabled = enabled }
}

/// Why a fetch or a press was not served: the words the Viewer shows (`note`), and the log line's.
public enum MenuRefusal: Equatable, Sendable {
    /// The item is disabled.
    case disabled
    /// Another version, a path that names nothing, or an item whose title is not the one shown.
    case changed
    /// The app quit.
    case gone
    /// The app did not answer Accessibility within the timeout (or is shown stale meanwhile).
    case notAnswering
    /// This Mac has not given Darko Host Accessibility.
    case notTrusted
    /// Over `RequestRate`'s limits.
    case tooMany
    /// A press whose turn came this many seconds after it arrived, past its Viewer's wait
    /// (`RequestDeadline`): refused rather than made so late.
    case late(Double)
    /// The Mac is locked or off console: Accessibility presses still reach apps behind the lock screen,
    /// so nothing is read or pressed.
    case locked
    /// The session's peer may not use the menus (a view-only key or an agent): the session's own last
    /// word right before a press (`MenuMirror.canCommit`).
    case notAllowed
    /// Any other Accessibility error, by its name.
    case failed(String)

    public static let changedNote = "The menus changed. Open the menu again."
    public static let unavailableNote = "It isn’t available right now."
    public static let tooManyNote = "Too many requests. Open the menu again."
    public static let lockedNote = "The Mac is locked."
    public static let notAllowedNote = "This connection can’t use the Mac’s menus."
    /// The Host's macOS names the pane: "System & App Protection Override" from 27.3 (the Accessibility TCC
    /// service), "Accessibility" before macOS 27. The Viewer can't tell which, so it names both.
    public static let noAccessNote = "Allow Darko Host to control the Mac (System Settings › Privacy & Security › System & App Protection Override, or Accessibility on older macOS)."
    public static func notRespondingNote(_ app: String) -> String { "\(app.isEmpty ? "The app" : app) isn’t responding." }
    public static func goneNote(_ app: String) -> String { "\(app.isEmpty ? "The app" : app) is no longer open." }

    /// What the Viewer shows as it is.
    public func note(app: String) -> String {
        switch self {
        case .disabled, .failed: Self.unavailableNote
        case .changed: Self.changedNote
        case .gone: Self.goneNote(app)
        case .notAnswering: Self.notRespondingNote(app)
        case .notTrusted: Self.noAccessNote
        case .tooMany, .late: Self.tooManyNote
        case .locked: Self.lockedNote
        case .notAllowed: Self.notAllowedNote
        }
    }

    /// The press's outcome on the wire.
    public var outcome: MenuOutcome {
        switch self {
        case .disabled: .disabled
        case .changed: .changed
        case .gone: .gone
        case .notAnswering: .notAnswering
        case .notTrusted: .notTrusted
        case .tooMany: .tooMany
        case .late: .late
        case .locked: .locked
        case .notAllowed: .notAllowed
        case .failed: .failed
        }
    }

    /// A fetch's status on the wire.
    public var status: MenuStatus {
        switch self {
        case .disabled, .changed: .changed
        case .gone: .gone
        case .notAnswering: .notAnswering
        case .notTrusted: .notTrusted
        case .tooMany: .tooMany
        case .late: .late
        case .locked: .locked
        case .notAllowed: .notAllowed
        case .failed: .failed
        }
    }

    /// The end of the Host's "Menu … refused: …" line.
    public func logReason(app: String) -> String {
        switch self {
        case .disabled: "disabled"
        case .changed: "the menus changed"
        case .gone: "\(app) is no longer open"
        case .notAnswering: "\(app) is not answering Accessibility"
        case .notTrusted: "no Accessibility permission"
        case .tooMany: "too many requests"
        case .late(let waited): "it waited \(String(format: "%.1f", waited)) s behind other requests"
        case .locked: "this Mac is locked"
        case .notAllowed: "this connection may not use the menus"
        case .failed(let error): "Accessibility refused it (\(error))"
        }
    }
}

public enum PressDecision: Equatable, Sendable {
    /// The kept element, its title still the one shown.
    case press
    /// Found again by its path, its title the one shown.
    case pressFound
    case refuse(MenuRefusal)

    /// `elementValid`: the kept element answered; `current`: the item's title now (the kept
    /// element's, or the one found at the path; nil: nothing there); `shown`: the Viewer's;
    /// `enabled`: its AXEnabled; `hasChildren`: it has a submenu (or a custom view's children).
    /// In order:
    /// 1. The title now must be the one shown, for a kept element as for one found again: a
    ///    delegate that fills its menu with `menu:updateItem:atIndex:shouldCancel:` keeps its
    ///    NSMenuItems and rewrites them, so after the validation the press's own read sets off the
    ///    same element can stand for another command. An empty or missing title never matches: no
    ///    Viewer was shown one. An item retitled meanwhile ("Undo Typing" → "Undo Paste") is
    ///    refused too, which is what a Viewer that showed the old title should hear.
    /// 2. A leaf only: AXPress on an item with children opens its menu on the Mac, and the app then
    ///    sits in menu tracking until someone closes it.
    /// 3. Enabled: a disabled item is refused (after the title, so a retitled and disabled item
    ///    reads as changed).
    public static func decide(elementValid: Bool, current: String?, shown: String?, enabled: Bool?,
                              hasChildren: Bool) -> PressDecision {
        guard ShownTitle.matches(now: current, shown: shown) else { return .refuse(.changed) }
        if hasChildren { return .refuse(.changed) }
        if enabled == false { return .refuse(.disabled) }
        return elementValid ? .press : .pressFound
    }
}

/// The Host's own words for an item in a log line: the app, then each menu on the way and the item,
/// "Code › File › Save", each cleaned to 64 characters. Nil when any is unknown: the line then gives
/// the path's id.
public enum MenuLog {
    public static func path(app: String, titles: [String?]) -> String? {
        var parts = [MenuText.label(app)]
        for t in titles {
            guard let t else { return nil }
            let clean = MenuText.label(t)
            guard !clean.isEmpty else { return nil }
            parts.append(clean)
        }
        return parts.joined(separator: " › ")
    }
}
