// `DARKO_EXT` sub-ops for what the person at the Viewer does to the session itself: stop an agent (0x80–0x81), open one
// of the Mac's apps (0x82–0x85) and type composed text (0x86–0x88). `str8` is a u8 length plus UTF-8. Each kind is for
// a person who may control the Mac: the Host refuses a view-only key and an agent.
import Foundation

// MARK: - 0x80 AGENT_STATUS

/// `AGENT_STATUS.flags`. Unknown bits are ignored on decode.
public struct DarkoAgentFlags: OptionSet, Sendable, Hashable, DarkoWireField {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    /// An agent is driving the Mac.
    public static let active = DarkoAgentFlags(rawValue: 1 << 0)
    /// Its input is refused until it is resumed.
    public static let paused = DarkoAgentFlags(rawValue: 1 << 1)
    /// The Host's Allow Agent Control is on.
    public static let allowControl = DarkoAgentFlags(rawValue: 1 << 2)
    /// This peer may send `AGENT_CONTROL`: a person, not View Only.
    public static let canStop = DarkoAgentFlags(rawValue: 1 << 3)
    public static let known: DarkoAgentFlags = [.active, .paused, .allowControl, .canStop]
}

/// `0x80 AGENT_STATUS` (Host → Viewer): `flags u8 · label str8 (≤64 B) · reason str8 (≤160 B)`, after `EXT_HELLO` and
/// whenever it changes. `reason`: why the agent is paused, or empty.
public struct DarkoAgentStatus: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0x80
    public static let maxLabelBytes = 64
    public static let maxReasonBytes = 160

    public var flags: DarkoAgentFlags
    public private(set) var label: String
    public private(set) var reason: String

    /// Strings are cut to their caps at a character boundary.
    public init(flags: DarkoAgentFlags, label: String = "", reason: String = "") {
        self.flags = flags.intersection(.known)
        self.label = DarkoUTF8.truncated(label, maxBytes: Self.maxLabelBytes)
        self.reason = DarkoUTF8.truncated(reason, maxBytes: Self.maxReasonBytes)
    }

    public var active: Bool { flags.contains(.active) }
    public var paused: Bool { flags.contains(.paused) }
    public var canStop: Bool { flags.contains(.canStop) }

    init(wire r: inout DarkoByteReader) throws {
        try self.init(flags: r(), label: r.string(maxBytes: Self.maxLabelBytes),
                      reason: r.string(maxBytes: Self.maxReasonBytes))
    }

    func put(into w: inout DarkoByteWriter) {
        w(flags)
        w.string(label)
        w.string(reason)
    }
}

// MARK: - 0x81 AGENT_CONTROL

public enum DarkoAgentAction: UInt8, Sendable, CaseIterable, DarkoWireField {
    case pause = 0
    case resume = 1
}

/// `0x81 AGENT_CONTROL` (Viewer → Host): `seq u16 · action u8`. An `AGENT_STATUS` answers it, whether or not it was
/// allowed.
public struct DarkoAgentControl: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0x81
    public var seq: UInt16
    public var action: DarkoAgentAction

    public init(seq: UInt16, action: DarkoAgentAction) {
        self.seq = seq
        self.action = action
    }

    init(wire r: inout DarkoByteReader) throws { try self.init(seq: r(), action: r()) }
    func put(into w: inout DarkoByteWriter) { w(seq, action) }
}

// MARK: - 0x82 APP_LIST_REQUEST

/// `0x82 APP_LIST_REQUEST` (Viewer → Host): `token u16`.
public struct DarkoAppListRequest: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0x82
    public var token: UInt16

    public init(token: UInt16) { self.token = token }
    init(wire r: inout DarkoByteReader) throws { try self.init(token: r()) }
    func put(into w: inout DarkoByteWriter) { w(token) }
}

// MARK: - 0x83 APP_LIST

/// `APP_LIST.status`.
public enum DarkoAppListStatus: UInt8, Sendable, CaseIterable, DarkoWireField {
    case ok = 0
    case locked = 1
    /// A view-only key or an agent.
    case notAllowed = 2
    /// The Host doesn't offer it (`DarkoFeatures.appLaunch` not in force).
    case notOffered = 3
    case failed = 4
}

/// One installed app: `bundleID str8 (1…128 B) · name str8 (≤64 B)`.
public struct DarkoAppEntry: Equatable, Hashable, Sendable, Identifiable {
    public static let maxBundleIDBytes = 128
    public static let maxNameBytes = 64

    public private(set) var bundleID: String
    /// As shown on the Mac, cut to its cap at a character boundary.
    public private(set) var name: String

    public var id: String { bundleID }

    /// Nil for a bundle ID that is empty or over its cap (cut short, it would name another app).
    public init?(bundleID: String, name: String) {
        guard (1 ... Self.maxBundleIDBytes).contains(bundleID.utf8.count) else { return nil }
        self.bundleID = bundleID
        self.name = DarkoUTF8.truncated(name, maxBytes: Self.maxNameBytes)
    }

    var encodedLength: Int { 2 + bundleID.utf8.count + name.utf8.count }

    init(wire r: inout DarkoByteReader) throws {
        self = try Self(bundleID: r.string(maxBytes: Self.maxBundleIDBytes),
                        name: r.string(maxBytes: Self.maxNameBytes)).orMalformed()
    }

    func put(into w: inout DarkoByteWriter) {
        w.string(bundleID)
        w.string(name)
    }
}

/// `0x83 APP_LIST` (Host → Viewer): `token u16 · status u8 · count u16 · entries`. Inline up to 8 KiB, else the same
/// payload on the bulk stream (TLV `0x21`, `DarkoStreamType.appList`), as `MENUBAR_TREE` goes.
public struct DarkoAppList: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0x83
    static let fixedLength = 5

    public var token: UInt16
    public var status: DarkoAppListStatus
    public private(set) var apps: [DarkoAppEntry]

    /// The apps that fit in 60 KiB (`DarkoMenuWire.maxTreePayloadBytes`: over a thousand), in order; the caller sees by
    /// `apps.count` whether any were left out.
    public init(token: UInt16, status: DarkoAppListStatus = .ok, apps: [DarkoAppEntry] = []) {
        self.token = token
        self.status = status
        var room = DarkoMenuWire.maxTreePayloadBytes - Self.fixedLength
        self.apps = Array(apps.prefix { app in
            room -= app.encodedLength
            return room >= 0
        })
    }

    public func route() -> DarkoBulkRoute? { route(bulk: .appList) }

    /// A bulk TLV `0x21` body (or a `DARKO_EXT 0x83` payload). Nil when malformed.
    public static func decode(body: Data) -> DarkoAppList? {
        var r = DarkoByteReader([UInt8](body)[...])
        return try? Self(wire: &r)
    }

    init(wire r: inout DarkoByteReader) throws {
        let token: UInt16 = try r(), status: DarkoAppListStatus = try r(), count: UInt16 = try r()
        self.init(token: token, status: status, apps: try (0 ..< count).map { _ in try DarkoAppEntry(wire: &r) })
    }

    func put(into w: inout DarkoByteWriter) {
        w(token, status, UInt16(apps.count))
        for app in apps { app.put(into: &w) }
    }
}

// MARK: - 0x84 APP_LAUNCH

/// `0x84 APP_LAUNCH` (Viewer → Host): `token u16 · shareWindow u8 (bool) · bundleID str8 (1…128 B)`. The Host opens
/// only an app it found itself (its own `APP_LIST`), and, with `shareWindow`, shares that app's front window once it
/// has one.
public struct DarkoAppLaunch: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0x84
    public var token: UInt16
    public var shareWindow: Bool
    public private(set) var bundleID: String

    /// Nil for a bundle ID that is empty or over 128 bytes.
    public init?(token: UInt16, shareWindow: Bool, bundleID: String) {
        guard (1 ... DarkoAppEntry.maxBundleIDBytes).contains(bundleID.utf8.count) else { return nil }
        self.token = token
        self.shareWindow = shareWindow
        self.bundleID = bundleID
    }

    init(wire r: inout DarkoByteReader) throws {
        self = try Self(token: r(), shareWindow: r(), bundleID: r.string(maxBytes: DarkoAppEntry.maxBundleIDBytes))
            .orMalformed()
    }

    func put(into w: inout DarkoByteWriter) {
        w(token, shareWindow)
        w.string(bundleID)
    }
}

// MARK: - 0x85 APP_LAUNCH_RESULT

/// `APP_LAUNCH_RESULT.status`.
public enum DarkoAppLaunchStatus: UInt8, Sendable, CaseIterable, DarkoWireField {
    /// Open, and its window shared if that was asked.
    case ok = 0
    /// Open, with no window to share in time.
    case launchedNoWindow = 1
    /// Not an app the Host lists.
    case notFound = 2
    case locked = 3
    /// A view-only key or an agent.
    case notAllowed = 4
    case notOffered = 5
    case failed = 6
    /// A newer `APP_LAUNCH` took its place.
    case busy = 7
}

/// `0x85 APP_LAUNCH_RESULT` (Host → Viewer): `token u16 · status u8 · windowID u32 · appName str8 (≤64 B) · windowTitle
/// str8 (≤128 B)`. `windowID`: the window now shared, or 0.
public struct DarkoAppLaunchResult: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0x85
    public static let maxTitleBytes = 128

    public var token: UInt16
    public var status: DarkoAppLaunchStatus
    public var windowID: UInt32
    public private(set) var appName: String
    public private(set) var windowTitle: String

    /// Strings are cut to their caps at a character boundary.
    public init(token: UInt16, status: DarkoAppLaunchStatus, windowID: UInt32 = 0, appName: String = "",
                windowTitle: String = "") {
        self.token = token
        self.status = status
        self.windowID = windowID
        self.appName = DarkoUTF8.truncated(appName, maxBytes: DarkoAppEntry.maxNameBytes)
        self.windowTitle = DarkoUTF8.truncated(windowTitle, maxBytes: Self.maxTitleBytes)
    }

    init(wire r: inout DarkoByteReader) throws {
        try self.init(token: r(), status: r(), windowID: r(), appName: r.string(maxBytes: DarkoAppEntry.maxNameBytes),
                      windowTitle: r.string(maxBytes: Self.maxTitleBytes))
    }

    func put(into w: inout DarkoByteWriter) {
        w(token, status, windowID)
        w.string(appName)
        w.string(windowTitle)
    }
}

// MARK: - 0x86 HUMAN_TEXT_SEND

/// `0x86 HUMAN_TEXT_SEND` (Viewer → Host): `seq u16 · flags u8 (bit0 pressReturn) · leaseGeneration u32 · leaseToken
/// u32 · textLen u16 (0…4096) · text`. Text the person composed, typed on the Mac as keys, then Return. Never Glass
/// Act's TEXT_INPUT (0x15), which is an agent's. The lease stamp is the person's Send (`DarkoMenuBarInvoke`'s rule): a
/// Send from before a blackout is never typed after it. The text may be anything they typed: it is never logged.
public struct DarkoHumanTextSend: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0x86
    public static let maxTextBytes = 4096

    public var seq: UInt16
    public var pressReturn: Bool
    public var leaseGeneration: UInt32
    public var leaseToken: UInt32
    public private(set) var text: String

    /// Nil for text over 4096 bytes.
    public init?(seq: UInt16, text: String, pressReturn: Bool, leaseGeneration: UInt32 = 0, leaseToken: UInt32 = 0) {
        guard text.utf8.count <= Self.maxTextBytes else { return nil }
        self.seq = seq
        self.text = text
        self.pressReturn = pressReturn
        self.leaseGeneration = leaseGeneration
        self.leaseToken = leaseToken
    }

    /// Something to type (Return alone counts), and no control characters but the ones Return and Tab make.
    public var isTypable: Bool {
        (pressReturn || !text.isEmpty) && text.unicodeScalars.allSatisfy {
            $0.properties.generalCategory != .control || $0 == "\n" || $0 == "\r" || $0 == "\t"
        }
    }

    init(wire r: inout DarkoByteReader) throws {
        let seq: UInt16 = try r(), flags: UInt8 = try r(), generation: UInt32 = try r(), token: UInt32 = try r()
        let count = try r(in: 0 ... UInt16(Self.maxTextBytes))
        self = try Self(seq: seq, text: r.utf8(Int(count)), pressReturn: flags & 1 != 0, leaseGeneration: generation,
                        leaseToken: token).orMalformed()
    }

    func put(into w: inout DarkoByteWriter) {
        w(seq, pressReturn, leaseGeneration, leaseToken, UInt16(text.utf8.count))
        w.bytes(text.utf8)
    }
}

// MARK: - 0x87 HUMAN_TEXT_RESULT

/// `HUMAN_TEXT_RESULT.status`. Anything but `ok`: nothing was typed.
public enum DarkoHumanTextStatus: UInt8, Sendable, CaseIterable, DarkoWireField {
    case ok = 0
    case locked = 1
    /// A password field has the Mac's keyboard (secure keyboard entry).
    case secureField = 2
    /// A view-only key or an agent.
    case notAllowed = 3
    case noAccessibility = 4
    /// Its lease stamp was stale: sent before a blackout or a switch, or without one.
    case late = 5
    case notOffered = 6
    /// Nothing to type, or a control character (`DarkoHumanTextSend.isTypable`).
    case invalidText = 7
    case failed = 8
}

/// `0x87 HUMAN_TEXT_RESULT` (Host → Viewer): `seq u16 · status u8`.
public struct DarkoHumanTextResult: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0x87
    public var seq: UInt16
    public var status: DarkoHumanTextStatus

    public init(seq: UInt16, status: DarkoHumanTextStatus) {
        self.seq = seq
        self.status = status
    }

    init(wire r: inout DarkoByteReader) throws { try self.init(seq: r(), status: r()) }
    func put(into w: inout DarkoByteWriter) { w(seq, status) }
}

// MARK: - 0x88 SECURE_INPUT_STATE

/// `0x88 SECURE_INPUT_STATE` (Host → Viewer): `secure u8 (bool)`, after `EXT_HELLO` and at each change: a password
/// field has the Mac's keyboard, so `HUMAN_TEXT_SEND` is refused.
public struct DarkoSecureInputState: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0x88
    public var secure: Bool

    public init(secure: Bool) { self.secure = secure }
    init(wire r: inout DarkoByteReader) throws { try self.init(secure: r()) }
    func put(into w: inout DarkoByteWriter) { w(secure) }
}
