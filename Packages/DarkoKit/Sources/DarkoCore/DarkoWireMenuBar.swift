// darko-display's M3 Mac menu bar sub-ops (M3 blueprint §1.2–§1.3): `0x60 MENUBAR_REQUEST`, `0x61 MENUBAR_TREE`,
// `0x62 MENUBAR_INVOKE`, `0x63 MENUBAR_RESULT`. Little-endian, written and read with `DarkoByteWriter` /
// `DarkoByteReader`; `DarkoExtMessage` (DarkoWire.swift) dispatches to them. As for every other sub-op, bytes after
// the known fields are ignored, and a short payload, an out-of-range enum value, a string over its cap or not UTF-8
// is malformed. `str8` is a u8 length plus UTF-8.
//
// Menus are lazy: the top level (≤32 menus), then one menu at a time (≤500 items), never a whole-tree snapshot. A
// path is the accessibility child indices from the menu bar down: `path[0]` picks a top-level menu and is never 0
// (the Apple menu), and a path is at most 8 deep. A tree's payload goes inline as `DARKO_EXT 0x61` while it fits in
// 8 KiB with its sub byte; otherwise the same payload bytes ride the bulk stream (`0xDB`) as TLV `0x20`
// (`DarkoStreamType.menuTree`). The Host never makes a payload over 60 KiB (`DarkoMenuBarTree.fitting`).
import Foundation

/// The menu bar wire's numbers and the inline/bulk rule.
public enum DarkoMenuWire {
    /// The deepest path (`pathLen`) any message carries.
    public static let maxPathLength = 8
    /// At most this many top-level menus in a `.top` tree.
    public static let maxTopMenus = 32
    /// At most this many items in a `.menu` tree (`more` counts the rest).
    public static let maxMenuItems = 500
    /// String caps, in UTF-8 bytes.
    public static let maxTitleBytes = 255
    public static let maxMarkBytes = 4
    public static let maxKeyBytes = 32
    public static let maxAppBytes = 64
    public static let maxBundleIDBytes = 128
    public static let maxNoteBytes = 255
    /// A tree goes inline on the control stream when its `DARKO_EXT` body (sub byte + payload) is at most this.
    public static let inlineLimit = 8192
    /// The Host stops filling a tree at this payload size (60 KiB), well under the 64 KiB TLV body cap.
    public static let maxTreePayloadBytes = 61_440
    /// The Viewer gives up on an answer (by `(version, token)`, whichever channel it comes on) after this long.
    public static let answerTimeout: TimeInterval = 4

    /// Which stream a `MENUBAR_TREE` payload rides.
    public enum Channel: Equatable, Sendable {
        /// `DARKO_EXT 0x61` on the control stream.
        case control
        /// TLV `0x20` (`DarkoStreamType.menuTree`) on the bulk stream.
        case bulk
    }

    /// `payloadCount + 1 ≤ inlineLimit` goes on control; anything larger on the bulk stream.
    public static func channel(forPayloadCount payloadCount: Int) -> Channel {
        payloadCount + 1 <= inlineLimit ? .control : .bulk
    }

    /// At most 8 deep, and never through the Apple menu (`path[0] == 0`).
    public static func isValidPath(_ path: [UInt16], lengths: ClosedRange<Int> = 0 ... maxPathLength) -> Bool {
        lengths.contains(path.count) && path.count <= maxPathLength && path.first != 0
    }

    static func write(path: [UInt16], into w: inout DarkoByteWriter) {
        w.u8(UInt8(path.count))
        for p in path { w.u16(p) }
    }

    static func readPath(_ r: inout DarkoByteReader, lengths: ClosedRange<Int>) -> [UInt16]? {
        guard let n = r.u8(), lengths.contains(Int(n)), Int(n) <= maxPathLength else { return nil }
        var path: [UInt16] = []
        path.reserveCapacity(Int(n))
        for _ in 0 ..< n {
            guard let p = r.u16() else { return nil }
            path.append(p)
        }
        return isValidPath(path, lengths: lengths) ? path : nil
    }
}

// MARK: - 0x60 MENUBAR_REQUEST

/// `MENUBAR_REQUEST.flags`. Unknown bits are ignored on decode.
public struct DarkoMenuRequestFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    /// Keep sending the top level (token 0) whenever it changes.
    public static let subscribe = DarkoMenuRequestFlags(rawValue: 1 << 0)
    /// Stop those pushes.
    public static let unsubscribe = DarkoMenuRequestFlags(rawValue: 1 << 1)
    public static let known: DarkoMenuRequestFlags = [.subscribe, .unsubscribe]
}

/// `0x60 MENUBAR_REQUEST` (Viewer → Host): `token u16 · flags u8 · version u32 · pathLen u8 (0…8) · path u16×n ·
/// title str8 (≤255 B)`. `pathLen 0` asks for the top level (and subscribes); the Host ignores its `version` and
/// `title`. A path asks for the items of the menu there: `title` is that menu's opener as shown, never empty.
public struct DarkoMenuBarRequest: Equatable, Sendable {
    public var token: UInt16
    public var flags: DarkoMenuRequestFlags
    /// The tree version the opener was shown from.
    public var version: UInt32
    public private(set) var path: [UInt16]
    public private(set) var title: String

    /// Nil for a bad path (over 8 deep, or through the Apple menu), a title over 255 bytes, or an empty title on a
    /// path.
    public init?(token: UInt16, flags: DarkoMenuRequestFlags = [], version: UInt32, path: [UInt16], title: String) {
        guard DarkoMenuWire.isValidPath(path), title.utf8.count <= DarkoMenuWire.maxTitleBytes,
              path.isEmpty || !title.isEmpty else { return nil }
        self.token = token
        self.flags = flags.intersection(.known)
        self.version = version
        self.path = path
        self.title = title
    }

    /// The top level (`pathLen 0`), subscribing by default.
    public static func topLevel(token: UInt16, flags: DarkoMenuRequestFlags = .subscribe) -> DarkoMenuBarRequest {
        DarkoMenuBarRequest(token: token, flags: flags, version: 0, path: [], title: "")!
    }

    public var isTopLevel: Bool { path.isEmpty }

    func encode(into w: inout DarkoByteWriter) {
        w.u16(token)
        w.u8(flags.rawValue)
        w.u32(version)
        DarkoMenuWire.write(path: path, into: &w)
        w.string(title)
    }

    static func decode(_ r: inout DarkoByteReader) -> DarkoMenuBarRequest? {
        guard let token = r.u16(), let f = r.u8(), let version = r.u32(),
              let path = DarkoMenuWire.readPath(&r, lengths: 0 ... DarkoMenuWire.maxPathLength),
              let title = r.string(maxBytes: DarkoMenuWire.maxTitleBytes) else { return nil }
        return DarkoMenuBarRequest(token: token, flags: DarkoMenuRequestFlags(rawValue: f), version: version,
                                   path: path, title: title)
    }
}

// MARK: - 0x61 MENUBAR_TREE

/// `MENUBAR_TREE.kind`: the top level or one menu. Always `.top` exactly when the path is empty.
public enum DarkoMenuTreeKind: UInt8, Sendable, Codable, CaseIterable {
    case top = 0
    case menu = 1
}

/// `MENUBAR_TREE.status`.
public enum DarkoMenuStatus: UInt8, Sendable, Codable, CaseIterable {
    case ok = 0
    /// The app has no menus to show.
    case noMenus = 1
    /// The Host has no Accessibility permission.
    case notTrusted = 2
    /// The menus changed since the version asked about.
    case changed = 3
    /// The app (or the menu) is gone.
    case gone = 4
    /// The app did not answer in time.
    case notAnswering = 5
    case tooMany = 6
    case late = 7
    /// The Mac is locked or another user has the screen.
    case locked = 8
    /// A view-only key or an agent.
    case notAllowed = 9
    case failed = 10
    /// The Host doesn't offer the menu bar (`DarkoFeatures.menuBar` not in force).
    case notOffered = 11
}

/// `MENUBAR_TREE.flags`. Unknown bits are ignored on decode.
public struct DarkoMenuTreeFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    /// Served from the Host's cache past its revalidation.
    public static let stale = DarkoMenuTreeFlags(rawValue: 1 << 0)
    /// Items were left out to keep the payload within `DarkoMenuWire.maxTreePayloadBytes` (`more` counts them).
    public static let truncatedByBytes = DarkoMenuTreeFlags(rawValue: 1 << 1)
    public static let known: DarkoMenuTreeFlags = [.stale, .truncatedByBytes]
}

/// One item's flags. Unknown bits are ignored on decode.
public struct DarkoMenuItemFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let separator = DarkoMenuItemFlags(rawValue: 1 << 0)
    public static let disabled = DarkoMenuItemFlags(rawValue: 1 << 1)
    /// Opens a menu of its own (fetched when opened); never pressed.
    public static let submenu = DarkoMenuItemFlags(rawValue: 1 << 2)
    public static let known: DarkoMenuItemFlags = [.separator, .disabled, .submenu]
}

/// One item of a `MENUBAR_TREE`: `index u16 · flags u8 · mark str8 (≤4 B, at most one character) · title str8
/// (≤255 B) · key str8 (≤32 B)`. `index` is its accessibility child index (the next element of a path into it). A
/// separator has all three strings empty.
public struct DarkoMenuBarItem: Equatable, Sendable {
    public var index: UInt16
    public private(set) var flags: DarkoMenuItemFlags
    /// The check mark as shown (`AXMenuItemMarkChar`, e.g. "✓"), or empty.
    public private(set) var mark: String
    public private(set) var title: String
    /// The shortcut as display text (e.g. "⇧⌘S"), or empty.
    public private(set) var key: String

    /// Strings are cut to their caps at a character boundary (the mark to its first character); a separator's are
    /// emptied.
    public init(index: UInt16, flags: DarkoMenuItemFlags = [], mark: String = "", title: String = "",
                key: String = "") {
        self.index = index
        self.flags = flags.intersection(.known)
        let separator = flags.contains(.separator)
        self.mark = separator ? "" : DarkoUTF8.truncated(mark.first.map(String.init) ?? "",
                                                         maxBytes: DarkoMenuWire.maxMarkBytes)
        self.title = separator ? "" : DarkoUTF8.truncated(title, maxBytes: DarkoMenuWire.maxTitleBytes)
        self.key = separator ? "" : DarkoUTF8.truncated(key, maxBytes: DarkoMenuWire.maxKeyBytes)
    }

    public static func separator(index: UInt16) -> DarkoMenuBarItem {
        DarkoMenuBarItem(index: index, flags: .separator)
    }

    public var isSeparator: Bool { flags.contains(.separator) }
    public var isEnabled: Bool { !flags.contains(.disabled) }
    public var hasSubmenu: Bool { flags.contains(.submenu) }

    /// Its bytes on the wire.
    public var encodedLength: Int { 6 + mark.utf8.count + title.utf8.count + key.utf8.count }

    func encode(into w: inout DarkoByteWriter) {
        w.u16(index)
        w.u8(flags.rawValue)
        w.string(mark)
        w.string(title)
        w.string(key)
    }

    static func decode(_ r: inout DarkoByteReader) -> DarkoMenuBarItem? {
        guard let index = r.u16(), let f = r.u8(),
              let mark = r.string(maxBytes: DarkoMenuWire.maxMarkBytes), mark.count <= 1,
              let title = r.string(maxBytes: DarkoMenuWire.maxTitleBytes),
              let key = r.string(maxBytes: DarkoMenuWire.maxKeyBytes) else { return nil }
        let flags = DarkoMenuItemFlags(rawValue: f)
        guard !flags.contains(.separator) || (mark.isEmpty && title.isEmpty && key.isEmpty) else { return nil }
        return DarkoMenuBarItem(index: index, flags: flags, mark: mark, title: title, key: key)
    }
}

/// `0x61 MENUBAR_TREE` (Host → Viewer): `token u16 (0 = an unsolicited top-level push) · version u32 · appPID u32
/// (pid_t bits) · kind u8 (0 top, 1 menu) · status u8 · flags u8 · pathLen u8 (0…8) · path u16×n · more u16 · app str8
/// (≤64 B) · bundleID str8 (≤128 B) · note str8 (≤255 B) · count u16 (top ≤32, menu ≤500) · items`. Inline or bulk
/// by `DarkoMenuWire.channel(forPayloadCount:)`; the payload bytes are the same either way.
public struct DarkoMenuBarTree: Equatable, Sendable {
    /// Fixed bytes: everything but the path, the three strings and the items.
    public static let fixedLength = 21

    public var token: UInt16
    public var version: UInt32
    public var appPID: Int32
    public var status: DarkoMenuStatus
    public var flags: DarkoMenuTreeFlags
    public private(set) var path: [UInt16]
    /// Items not sent (over the count cap, or over the byte budget with `flags.truncatedByBytes`).
    public var more: UInt16
    /// The app's name as shown.
    public private(set) var app: String
    public private(set) var bundleID: String
    /// A word for the Viewer when `status` isn't `ok` (or empty).
    public private(set) var note: String
    public private(set) var items: [DarkoMenuBarItem]

    /// Nil for a bad path (over 8 deep, through the Apple menu), more items than the kind allows (32 top, 500 in a
    /// menu), or a top-level item at index 0 (the Apple menu). Strings are cut to their caps at a character boundary.
    public init?(token: UInt16, version: UInt32, appPID: Int32, status: DarkoMenuStatus = .ok,
                 flags: DarkoMenuTreeFlags = [], path: [UInt16] = [], more: UInt16 = 0, app: String = "",
                 bundleID: String = "", note: String = "", items: [DarkoMenuBarItem] = []) {
        guard DarkoMenuWire.isValidPath(path), items.count <= Self.maxItems(top: path.isEmpty),
              !path.isEmpty || items.allSatisfy({ $0.index != 0 }) else { return nil }
        self.token = token
        self.version = version
        self.appPID = appPID
        self.status = status
        self.flags = flags.intersection(.known)
        self.path = path
        self.more = more
        self.app = DarkoUTF8.truncated(app, maxBytes: DarkoMenuWire.maxAppBytes)
        self.bundleID = DarkoUTF8.truncated(bundleID, maxBytes: DarkoMenuWire.maxBundleIDBytes)
        self.note = DarkoUTF8.truncated(note, maxBytes: DarkoMenuWire.maxNoteBytes)
        self.items = items
    }

    /// The tree that fits (Host side): at most the kind's item cap, then as many items as keep the payload within
    /// `budget` bytes. Items over the cap add to `more`; items over the budget add to `more` and set
    /// `flags.truncatedByBytes`. `more` saturates at 65,535. Nil for a bad path or an Apple-menu top-level item.
    public static func fitting(token: UInt16, version: UInt32, appPID: Int32, status: DarkoMenuStatus = .ok,
                               flags: DarkoMenuTreeFlags = [], path: [UInt16] = [], more: UInt16 = 0,
                               app: String = "", bundleID: String = "", note: String = "",
                               items: [DarkoMenuBarItem] = [],
                               budget: Int = DarkoMenuWire.maxTreePayloadBytes) -> DarkoMenuBarTree? {
        guard !path.isEmpty || items.allSatisfy({ $0.index != 0 }) else { return nil }
        let capped = Array(items.prefix(maxItems(top: path.isEmpty)))
        guard var tree = DarkoMenuBarTree(token: token, version: version, appPID: appPID, status: status,
                                          flags: flags, path: path, more: more, app: app, bundleID: bundleID,
                                          note: note, items: []) else { return nil }
        var used = tree.encodedLength
        var kept = 0
        for item in capped {
            guard used + item.encodedLength <= budget else { break }
            used += item.encodedLength
            kept += 1
        }
        tree.items = Array(capped.prefix(kept))
        let cutByBytes = capped.count - kept
        if cutByBytes > 0 { tree.flags.insert(.truncatedByBytes) }
        tree.more = UInt16(min(Int(UInt16.max), Int(more) + (items.count - capped.count) + cutByBytes))
        return tree
    }

    /// An answer with no items (a refusal, or `noMenus`), echoing a request's token, version and path.
    public static func answer(to request: DarkoMenuBarRequest, status: DarkoMenuStatus, appPID: Int32 = 0,
                              note: String = "") -> DarkoMenuBarTree {
        DarkoMenuBarTree(token: request.token, version: request.version, appPID: appPID, status: status,
                         path: request.path, note: note)!
    }

    static func maxItems(top: Bool) -> Int { top ? DarkoMenuWire.maxTopMenus : DarkoMenuWire.maxMenuItems }

    /// `.top` exactly when the path is empty.
    public var kind: DarkoMenuTreeKind { path.isEmpty ? .top : .menu }

    /// The payload's length, without encoding it.
    public var encodedLength: Int {
        Self.fixedLength + 2 * path.count + app.utf8.count + bundleID.utf8.count + note.utf8.count
            + items.reduce(0) { $0 + $1.encodedLength }
    }

    /// The bytes after the sub byte (inline) and the bulk TLV's body: they are the same.
    public func encodePayload() -> [UInt8] {
        var w = DarkoByteWriter()
        encode(into: &w)
        return w.bytes
    }

    /// The whole bulk TLV (type `0x20`). Nil over the 64 KiB body cap, which `fitting` never makes.
    public func encodeTLV() -> Data? {
        DarkoStream.encodeTLV(type: DarkoStreamType.menuTree.rawValue, body: Data(encodePayload()))
    }

    /// Where it goes and its bytes: the `DARKO_EXT 0x61` payload when it fits inline, else the whole bulk TLV.
    /// Nil only for a payload over the 64 KiB body cap.
    public func route() -> DarkoMenuTreeRoute? {
        let payload = encodePayload()
        switch DarkoMenuWire.channel(forPayloadCount: payload.count) {
        case .control:
            return .control(payload: payload)
        case .bulk:
            return DarkoStream.encodeTLV(type: DarkoStreamType.menuTree.rawValue, body: Data(payload))
                .map { .bulk(tlv: $0) }
        }
    }

    /// A bulk TLV `0x20` body (or a `DARKO_EXT 0x61` payload). Nil when malformed.
    public static func decode(body: Data) -> DarkoMenuBarTree? {
        let bytes = [UInt8](body)
        var r = DarkoByteReader(bytes[...])
        return decode(&r)
    }

    func encode(into w: inout DarkoByteWriter) {
        w.u16(token)
        w.u32(version)
        w.u32(UInt32(bitPattern: appPID))
        w.u8(kind.rawValue)
        w.u8(status.rawValue)
        w.u8(flags.rawValue)
        DarkoMenuWire.write(path: path, into: &w)
        w.u16(more)
        w.string(app)
        w.string(bundleID)
        w.string(note)
        w.u16(UInt16(items.count))
        for item in items { item.encode(into: &w) }
    }

    static func decode(_ r: inout DarkoByteReader) -> DarkoMenuBarTree? {
        guard let token = r.u16(), let version = r.u32(), let pid = r.u32(),
              let k = r.u8(), let kind = DarkoMenuTreeKind(rawValue: k),
              let s = r.u8(), let status = DarkoMenuStatus(rawValue: s), let f = r.u8(),
              let path = DarkoMenuWire.readPath(&r, lengths: 0 ... DarkoMenuWire.maxPathLength),
              (kind == .top) == path.isEmpty, let more = r.u16(),
              let app = r.string(maxBytes: DarkoMenuWire.maxAppBytes),
              let bundleID = r.string(maxBytes: DarkoMenuWire.maxBundleIDBytes),
              let note = r.string(maxBytes: DarkoMenuWire.maxNoteBytes),
              let count = r.u16(), Int(count) <= maxItems(top: path.isEmpty) else { return nil }
        var items: [DarkoMenuBarItem] = []
        items.reserveCapacity(Int(count))
        for _ in 0 ..< count {
            guard let item = DarkoMenuBarItem.decode(&r) else { return nil }
            items.append(item)
        }
        return DarkoMenuBarTree(token: token, version: version, appPID: Int32(bitPattern: pid), status: status,
                                flags: DarkoMenuTreeFlags(rawValue: f), path: path, more: more, app: app,
                                bundleID: bundleID, note: note, items: items)
    }
}

/// How a `MENUBAR_TREE` goes out (`DarkoMenuBarTree.route()`).
public enum DarkoMenuTreeRoute: Equatable, Sendable {
    /// `DARKO_EXT` sub `0x61` with this payload, on the control stream.
    case control(payload: [UInt8])
    /// This whole TLV (type `0x20`), on the bulk stream.
    case bulk(tlv: Data)
}

// MARK: - 0x62 MENUBAR_INVOKE

/// `0x62 MENUBAR_INVOKE` (Viewer → Host): `token u16 · version u32 · appPID u32 · pathLen u8 (2…8) · path u16×n ·
/// title str8 (1…255 B) · leaseGeneration u32 · leaseToken u32`. Presses the item at `path` (a top-level menu, then
/// at least one item down) if its title still equals `title`, the title shown.
///
/// The lease stamp (`DarkoFeatures.inputLease`): the Viewer's input freshness lease when the person chose the item,
/// taken where it was chosen (`DarkoViewerSession.sendMenuBarInvoke`), exactly as an `INPUT_STAMP` vouches for a
/// click. The Host rechecks it against its own gate at receipt and again right before the press
/// (`DarkoHostSession.canCommitMenuInvoke`), so a press chosen before a blackout is never made after it: its age
/// runs from the lease's issue on the Host's clock, not from the invoke's receipt. `leaseGeneration` carries the
/// lease's u16 generation widened to u32; `0, 0` is unstamped (the Host refuses it while the lease is in force).
/// The stamp is trailing: an older Viewer's invoke ends at `title` and decodes as `0, 0`, and an older Host ignores
/// the 8 bytes as trailing.
public struct DarkoMenuBarInvoke: Equatable, Sendable {
    public static let pathLengths: ClosedRange<Int> = 2 ... DarkoMenuWire.maxPathLength

    public var token: UInt16
    public var version: UInt32
    public var appPID: Int32
    public private(set) var path: [UInt16]
    public private(set) var title: String
    /// The input lease's generation when the item was chosen (0: unstamped).
    public var leaseGeneration: UInt32
    /// The input lease's token when the item was chosen (0: unstamped).
    public var leaseToken: UInt32

    /// Nil for a path shorter than 2 or over 8, a path through the Apple menu, or a title empty or over 255 bytes.
    public init?(token: UInt16, version: UInt32, appPID: Int32, path: [UInt16], title: String,
                 leaseGeneration: UInt32 = 0, leaseToken: UInt32 = 0) {
        guard DarkoMenuWire.isValidPath(path, lengths: Self.pathLengths), !title.isEmpty,
              title.utf8.count <= DarkoMenuWire.maxTitleBytes else { return nil }
        self.token = token
        self.version = version
        self.appPID = appPID
        self.path = path
        self.title = title
        self.leaseGeneration = leaseGeneration
        self.leaseToken = leaseToken
    }

    /// Carries a lease stamp (either field non-zero).
    public var isLeaseStamped: Bool { leaseGeneration != 0 || leaseToken != 0 }

    func encode(into w: inout DarkoByteWriter) {
        w.u16(token)
        w.u32(version)
        w.u32(UInt32(bitPattern: appPID))
        DarkoMenuWire.write(path: path, into: &w)
        w.string(title)
        w.u32(leaseGeneration)
        w.u32(leaseToken)
    }

    static func decode(_ r: inout DarkoByteReader) -> DarkoMenuBarInvoke? {
        guard let token = r.u16(), let version = r.u32(), let pid = r.u32(),
              let path = DarkoMenuWire.readPath(&r, lengths: pathLengths),
              let title = r.string(maxBytes: DarkoMenuWire.maxTitleBytes) else { return nil }
        // The stamp only when all 8 bytes are there: a shorter tail (an older Viewer's, or nothing) is unstamped.
        var stamp = r
        var leaseGeneration: UInt32 = 0, leaseToken: UInt32 = 0
        if let generation = stamp.u32(), let leaseTokenRead = stamp.u32() {
            leaseGeneration = generation
            leaseToken = leaseTokenRead
            r = stamp
        }
        return DarkoMenuBarInvoke(token: token, version: version, appPID: Int32(bitPattern: pid), path: path,
                                  title: title, leaseGeneration: leaseGeneration, leaseToken: leaseToken)
    }
}

// MARK: - 0x63 MENUBAR_RESULT

/// `MENUBAR_RESULT.outcome`.
public enum DarkoMenuOutcome: UInt8, Sendable, Codable, CaseIterable {
    case pressed = 0
    /// Pressed, and the app hasn't answered the press yet (it may still act).
    case pressedNoAnswer = 1
    case disabled = 2
    /// The title, version or tree changed: nothing pressed.
    case changed = 3
    case gone = 4
    case notAnswering = 5
    case notTrusted = 6
    case tooMany = 7
    case late = 8
    case locked = 9
    case notAllowed = 10
    case failed = 11
    case notOffered = 12

    /// The Host pressed the item.
    public var pressedItem: Bool { self == .pressed || self == .pressedNoAnswer }
}

/// `0x63 MENUBAR_RESULT` (Host → Viewer): `token u16 · version u32 · outcome u8 · note str8 (≤255 B)`.
public struct DarkoMenuBarResult: Equatable, Sendable {
    public var token: UInt16
    public var version: UInt32
    public var outcome: DarkoMenuOutcome
    public private(set) var note: String

    /// `note` is cut to 255 bytes at a character boundary.
    public init(token: UInt16, version: UInt32, outcome: DarkoMenuOutcome, note: String = "") {
        self.token = token
        self.version = version
        self.outcome = outcome
        self.note = DarkoUTF8.truncated(note, maxBytes: DarkoMenuWire.maxNoteBytes)
    }

    /// The answer to `invoke`.
    public init(answering invoke: DarkoMenuBarInvoke, outcome: DarkoMenuOutcome, note: String = "") {
        self.init(token: invoke.token, version: invoke.version, outcome: outcome, note: note)
    }

    func encode(into w: inout DarkoByteWriter) {
        w.u16(token)
        w.u32(version)
        w.u8(outcome.rawValue)
        w.string(note)
    }

    static func decode(_ r: inout DarkoByteReader) -> DarkoMenuBarResult? {
        guard let token = r.u16(), let version = r.u32(), let o = r.u8(),
              let outcome = DarkoMenuOutcome(rawValue: o),
              let note = r.string(maxBytes: DarkoMenuWire.maxNoteBytes) else { return nil }
        return DarkoMenuBarResult(token: token, version: version, outcome: outcome, note: note)
    }
}
