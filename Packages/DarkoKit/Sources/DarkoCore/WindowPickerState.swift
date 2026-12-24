// What the window picker lists and how the window switcher moves (the Viewer's Single Window mode). Pure: the app's
// views draw it, its session model feeds it the Mac's WINDOW_LIST and APP_LIST.
import Foundation

/// The searchable picker: the windows used this session, the Mac's other open windows, and its installed apps.
public struct WindowPickerState: Equatable, Sendable {
    public struct Window: Equatable, Sendable, Identifiable {
        public var id: UInt32
        public var app: String
        public var title: String

        public init(id: UInt32, app: String, title: String) {
            self.id = id
            self.app = app
            self.title = title
        }
    }

    public var query = ""
    /// The Mac's open windows, in its own order (on screen first, then larger first).
    public private(set) var windows: [Window] = []
    /// The Mac's installed apps, by name.
    public private(set) var apps: [DarkoAppEntry] = []
    /// The windows shared this session, the latest first. Never saved.
    public private(set) var recentIDs: [UInt32] = []

    public init() {}

    /// A fresh WINDOW_LIST: a window that closed leaves the recents.
    public mutating func setWindows(_ new: [Window]) {
        windows = new
        recentIDs.removeAll { id in !new.contains { $0.id == id } }
    }

    public mutating func setApps(_ new: [DarkoAppEntry]) {
        apps = new.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// `window` is the one shared now (a launched app's window isn't in the last list yet).
    public mutating func used(_ window: Window) {
        if !windows.contains(where: { $0.id == window.id }) { windows.append(window) }
        recentIDs.removeAll { $0 == window.id }
        recentIDs.insert(window.id, at: 0)
    }

    // MARK: Sections (each window is in one of them)

    /// The recents that match, the latest first.
    public var recents: [Window] {
        let shown = recentIDs.compactMap { id in windows.first { $0.id == id } }
        return Self.matches(query, in: shown, fields: Self.fields)
    }

    /// The other open windows that match, the best match first.
    public var others: [Window] {
        Self.matches(query, in: windows.filter { !recentIDs.contains($0.id) }, fields: Self.fields)
    }

    /// The apps to offer: those that match a search, or all of them when the Mac has no window open.
    public var launchable: [DarkoAppEntry] {
        guard !Self.words(query).isEmpty || windows.isEmpty else { return [] }
        return Self.matches(query, in: apps) { [$0.name, $0.bundleID] }
    }

    private static func fields(_ window: Window) -> [String] { [window.app, window.title] }

    // MARK: Search

    /// The items whose fields hold every word of `query`, the best match first, equals in their own order. A word
    /// counts more in an earlier field, and at a field's start more than at a word's, there more than inside one.
    static func matches<Item>(_ query: String, in items: [Item], fields: (Item) -> [String]) -> [Item] {
        let words = words(query)
        guard !words.isEmpty else { return items }
        let ranked = items.compactMap { item -> (item: Item, rank: Int)? in
            let texts = fields(item).map(folded)
            var total = 0
            for word in words {
                guard let best = texts.enumerated().compactMap({ i, text in rank(word, in: text).map { 3 * i + $0 } })
                    .min() else { return nil }
                total += best
            }
            return (item, total)
        }
        return ranked.enumerated().sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }
            .map(\.element.item)
    }

    /// 0 at the start of `text`, 1 at the start of a word in it, 2 inside one; nil when it isn't there.
    private static func rank(_ word: String, in text: String) -> Int? {
        if text.hasPrefix(word) { return 0 }
        guard text.contains(word) else { return nil }
        return text.split { !$0.isLetter && !$0.isNumber }.contains { $0.hasPrefix(word) } ? 1 : 2
    }

    private static func words(_ query: String) -> [String] { folded(query).split(separator: " ").map(String.init) }

    private static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
}

/// The window switcher's place: the open windows in an order that stays put while windows are used, the one shared, and
/// the one whose picture is still on its way (input waits for it, so a tap never lands on the window it wasn't for).
public struct WindowSwitcher: Equatable, Sendable {
    /// The open windows: a new one goes last, a closed one leaves.
    public private(set) var order: [UInt32] = []
    /// The window shared, or just picked.
    public private(set) var currentID: UInt32?
    /// The window picked and not on screen yet.
    public private(set) var awaitingPictureForWindowID: UInt32?
    /// The window shared before the pick in flight.
    private var previousID: UInt32?
    /// Picks whose new canvas (the Mac's re-HELLO) hasn't come: a picture before the last one's is an earlier window's.
    private var canvasesPending = 0

    public init() {}

    /// The window `step` places on (1 next, -1 previous), around the ends. Nil with nowhere to go.
    public func neighbor(_ step: Int) -> UInt32? {
        guard let currentID, let i = order.firstIndex(of: currentID), order.count > 1 else { return nil }
        return order[((i + step) % order.count + order.count) % order.count]
    }

    /// The person picked `id`. False, with nothing changed: it isn't open any more, or it is the one shared.
    public mutating func pick(_ id: UInt32) -> Bool {
        guard order.contains(id), id != currentID else { return false }
        if awaitingPictureForWindowID == nil { previousID = currentID }
        currentID = id
        awaitingPictureForWindowID = id
        canvasesPending += 1
        return true
    }

    /// The Mac shares `id` by itself (a launched app's window), its new canvas already set up; `pictureShown`: with its
    /// picture in it.
    public mutating func adopt(_ id: UInt32, pictureShown: Bool) {
        if !order.contains(id) { order.append(id) }
        settle()
        currentID = id
        if !pictureShown { awaitingPictureForWindowID = id }
    }

    /// A fresh WINDOW_LIST. The Mac answers a pick of a window closed since the last one with it: true then, and the
    /// window shared before the pick, which still is, is `currentID` again.
    public mutating func listed(_ ids: [UInt32]) -> Bool {
        order = order.filter(ids.contains) + ids.filter { !order.contains($0) }
        guard let awaited = awaitingPictureForWindowID, !ids.contains(awaited) else { return false }
        currentID = previousID
        settle()
        return true
    }

    /// The canvas was set up again for a new picture.
    public mutating func canvasChanged() { canvasesPending = max(0, canvasesPending - 1) }

    /// A picture is in the canvas. True when it is the awaited window's: input may go again.
    public mutating func pictureReady() -> Bool {
        guard awaitingPictureForWindowID != nil, canvasesPending == 0 else { return false }
        settle()
        return true
    }

    /// Nothing is awaited any more (the picture came, or never will).
    public mutating func settle() {
        awaitingPictureForWindowID = nil
        previousID = nil
        canvasesPending = 0
    }

    /// No window is shared (Home, the lock): the order stays for the next pick.
    public mutating func stopped() {
        currentID = nil
        settle()
    }
}
