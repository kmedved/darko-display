// Adapted from Duo Desktop app/DuoDesktop/ComputerSync.swift at 8249be0 (`SyncedComputer` / `CloudComputer`).
// MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes (UI blueprint §13): one record per Host keyed by its P-256 key fingerprint instead of a
// sync id; an allow-list of addresses and display prefs only (never a secret, never the viewer identity); removal is
// a dated tombstone in the same record (`removed`) rather than a nil computer; choices stay raw words so a newer
// build's values still read. M2 (transport blueprint §3.5) adds `relay`, still `v: 1`: optional overrides only, so
// an M1 device that edits the record and drops the key does no harm. M3 (M3 blueprint §4.4) adds
// `curtainOnConnect` the same way: a per-Mac choice that follows the Host to every device, top-level rather than in
// `prefs` because a connection rewrites `prefs` from the session's own state. The M3 review adds `stamps` the same way
// (when each part last changed), so the directory merges per field instead of taking the newest whole record.
import CryptoKit
import DarkoCore
import Foundation

/// One way to reach a Host.
public struct HostAddress: Codable, Equatable, Hashable, Sendable {
    /// Raw word, so a newer build's kind still reads.
    public struct Kind: RawRepresentable, Codable, Equatable, Hashable, Sendable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public init(from decoder: any Decoder) throws {
            rawValue = try decoder.singleValueContainer().decode(String.self)
        }
        public func encode(to encoder: any Encoder) throws {
            var c = encoder.singleValueContainer()
            try c.encode(rawValue)
        }
        public static let lan = Kind(rawValue: "lan")
        public static let tailscale = Kind(rawValue: "tailscale")
        public static let magicDNS = Kind(rawValue: "magicdns")
    }

    public var kind: Kind
    public var host: String
    public var port: UInt16

    public init(kind: Kind, host: String, port: UInt16 = 4433) {
        self.kind = kind
        self.host = host
        self.port = port
    }

    /// The address as a pin key (`KnownHosts` keys by host and port): trimmed, lower-cased, no trailing dot.
    public var pinKey: String {
        let h = host.trimmingCharacters(in: .whitespaces).lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return "\(h):\(port)"
    }
}

/// Display choices that follow the Host to every device. Every field optional: a record from an older or newer
/// build may lack one, and the device's own default applies.
public struct HostPrefs: Codable, Equatable, Sendable {
    /// "display" | "window".
    public var source: String?
    /// "fit" | "follow".
    public var view: String?
    /// `FidelityMode.rawValue`.
    public var fidelity: UInt8?
    public var aa: Double?
    public var audio: Bool?

    public init(source: String? = nil, view: String? = nil, fidelity: UInt8? = nil, aa: Double? = nil,
                audio: Bool? = nil) {
        self.source = source
        self.view = view
        self.fidelity = fidelity
        self.aa = aa
        self.audio = audio
    }

    public static let empty = HostPrefs()
}

/// Relay overrides (transport blueprint §3.5). Every field optional and nil-means-default, because an M1 device that
/// edits the record re-encodes it without this key (F8): losing it must only ever mean "use the defaults".
public struct RelayConfig: Codable, Equatable, Sendable {
    /// The signaling Worker's URL. Nil: `RelayDefaults.signalingURL`.
    public var url: String?
    /// The relay room. Nil: `hex(SHA256("darko-display.relay.v1|" + fp))`, a domain apart from `recordName`.
    public var room: String?
    /// Nil: try the relay (the Worker answers host-offline in under 300 ms); false turns it off for this Host.
    public var enabled: Bool?

    public init(url: String? = nil, room: String? = nil, enabled: Bool? = nil) {
        self.url = url
        self.room = room
        self.enabled = enabled
    }
}

/// When each part of a record last changed, so the directory merges per field (M3 review F): a device that edits one
/// field never reverts another device's newer edit of a different one, and a removal is undone only by a re-add on a
/// device that saw it. Every stamp is optional and the whole object is omitted when nil: a record without it (M1–M3,
/// or a Host not edited since it was added) reads every stamp as its `editedAt`. An older build that edits the record
/// drops the key, which only ever means "everything as of `editedAt`" (the old whole-record rule), and can't undo a
/// removal at all.
public struct HostFieldStamps: Codable, Equatable, Sendable {
    public var name: Date?
    public var prefs: Date?
    public var relay: Date?
    public var curtain: Date?
    /// The address list's order (or membership) last changed.
    public var order: Date?
    /// The latest removal. On a live record, the removal that `restored` undid.
    public var removed: Date?
    /// A device holding the tombstone added the Host back. Only this undoes a removal: a live copy from a device that
    /// never saw the removal (a connect there, an edit there, a clock running ahead) never does.
    public var restored: Date?
    /// Per address `pinKey`: when each present address was added.
    public var addrsAdded: [String: Date]?
    /// Per address `pinKey`: when it was last removed (kept, so a device that still lists it can't bring it back).
    public var addrsRemoved: [String: Date]?

    public init(name: Date? = nil, prefs: Date? = nil, relay: Date? = nil, curtain: Date? = nil, order: Date? = nil,
                removed: Date? = nil, restored: Date? = nil, addrsAdded: [String: Date]? = nil,
                addrsRemoved: [String: Date]? = nil) {
        let q: (Date?) -> Date? = { $0.map(HostRecordV1.quantized) }
        self.name = q(name)
        self.prefs = q(prefs)
        self.relay = q(relay)
        self.curtain = q(curtain)
        self.order = q(order)
        self.removed = q(removed)
        self.restored = q(restored)
        self.addrsAdded = addrsAdded?.mapValues(HostRecordV1.quantized)
        self.addrsRemoved = addrsRemoved?.mapValues(HostRecordV1.quantized)
    }

    private enum CodingKeys: String, CodingKey {
        case name, prefs, relay, curtain, order, removed, restored, addrsAdded, addrsRemoved
    }

    /// Every date to whole milliseconds, as `editedAt`, so a decoded stamp compares equal to the one encoded.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(name: try c.decodeIfPresent(Date.self, forKey: .name),
                  prefs: try c.decodeIfPresent(Date.self, forKey: .prefs),
                  relay: try c.decodeIfPresent(Date.self, forKey: .relay),
                  curtain: try c.decodeIfPresent(Date.self, forKey: .curtain),
                  order: try c.decodeIfPresent(Date.self, forKey: .order),
                  removed: try c.decodeIfPresent(Date.self, forKey: .removed),
                  restored: try c.decodeIfPresent(Date.self, forKey: .restored),
                  addrsAdded: try c.decodeIfPresent([String: Date].self, forKey: .addrsAdded),
                  addrsRemoved: try c.decodeIfPresent([String: Date].self, forKey: .addrsRemoved))
    }
}

/// The synced record (`DarkoHost`, encrypted `payload` field), JSON:
/// `{"v":1,"fp":…,"keyAlg":"p256-spki-sha256","name":…,"addrs":[…],"prefs":{…},"editedAt":"…Z","removed":false}`,
/// plus `"relay":{…}` only when an override is set, `"curtainOnConnect":…` only when chosen and `"stamps":{…}` only
/// once edited (each omitted when nil, so an M1, M2 or M3 record re-encodes byte for byte).
///
/// `==` compares what the record says, not `stamps` (when each part changed); `isIdentical(to:)` compares both.
public struct HostRecordV1: Codable, Equatable, Sendable {
    public static let version = 1
    public static let keyAlgorithm = "p256-spki-sha256"
    static let recordNameDomain = "darko-display.host.v1|"

    public var v: Int
    /// The Host's key fingerprint: 64 lower-case hex digits (`QUICIdentity.fingerprint`, SHA-256 of the P-256 SPKI).
    public var fp: String
    public var keyAlg: String
    public var name: String
    public var addrs: [HostAddress]
    public var prefs: HostPrefs
    /// When the user last changed the Host (millisecond precision, so it survives the JSON round trip exactly).
    public var editedAt: Date
    /// A tombstone: removed from every device at `editedAt` (so an older offline edit cannot bring it back).
    public var removed: Bool
    /// Relay overrides (M2). Nil: every relay setting at its default.
    public var relay: RelayConfig?
    /// "Curtain this Mac's screen while I'm connected" (M3): sent as `CURTAIN_SET` after `EXT_HELLO` when true. Nil:
    /// the default (off). An M1/M2 device that edits the record drops it, which only ever means the default.
    public var curtainOnConnect: Bool?
    /// When each part last changed (the per-field merge). Nil: every part as of `editedAt`. Kept by the directory
    /// (`HostDirectorySnapshot`); an edit passed to a save needn't carry it.
    public var stamps: HostFieldStamps?

    public init(fp: String, name: String, addrs: [HostAddress] = [], prefs: HostPrefs = .empty, editedAt: Date,
                removed: Bool = false, keyAlg: String = HostRecordV1.keyAlgorithm, relay: RelayConfig? = nil,
                curtainOnConnect: Bool? = nil, stamps: HostFieldStamps? = nil) {
        v = Self.version
        self.fp = Self.canonicalFingerprint(fp)
        self.keyAlg = keyAlg
        self.name = name
        self.addrs = addrs
        self.prefs = prefs
        self.editedAt = Self.quantized(editedAt)
        self.removed = removed
        self.relay = relay
        self.curtainOnConnect = curtainOnConnect
        self.stamps = stamps
    }

    /// What the record says; `stamps` (when each part changed) aside.
    public static func == (a: HostRecordV1, b: HostRecordV1) -> Bool {
        a.v == b.v && a.fp == b.fp && a.keyAlg == b.keyAlg && a.name == b.name && a.addrs == b.addrs
            && a.prefs == b.prefs && a.editedAt == b.editedAt && a.removed == b.removed && a.relay == b.relay
            && a.curtainOnConnect == b.curtainOnConnect
    }

    /// The same record and the same stamps, a missing stamp read as `editedAt`: nothing to send or take.
    public func isIdentical(to other: HostRecordV1) -> Bool {
        self == other && resolvedStamps == other.resolvedStamps
    }

    /// Every stamp spelled out (a missing one is `editedAt`; `addrsAdded` lists exactly the present addresses).
    public var effectiveStamps: HostFieldStamps { resolvedStamps.stored }

    var resolvedStamps: ResolvedStamps {
        let s = stamps, e = editedAt
        var added: [String: Date] = [:]
        for a in addrs where added[a.pinKey] == nil { added[a.pinKey] = s?.addrsAdded?[a.pinKey] ?? e }
        return ResolvedStamps(name: s?.name ?? e, prefs: s?.prefs ?? e, relay: s?.relay ?? e,
                              curtain: s?.curtain ?? e, order: s?.order ?? e,
                              removed: removed ? (s?.removed ?? e) : s?.removed, restored: s?.restored,
                              added: added, addrsRemoved: s?.addrsRemoved ?? [:])
    }

    /// The CloudKit record name: `"h-" + hex(SHA256("darko-display.host.v1|" + fp))[0..<32]`. Deterministic, so two
    /// devices adding the same Mac converge on one record, and the raw key id is never a record name.
    public var recordName: String { Self.recordName(fingerprint: fp) }

    public static func recordName(fingerprint: String) -> String {
        let digest = SHA256.hash(data: Data((recordNameDomain + canonicalFingerprint(fingerprint)).utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "h-" + hex.prefix(32)
    }

    /// Fingerprints compare as trimmed lower-case hex.
    public static func canonicalFingerprint(_ fp: String) -> String { HostFingerprint.canonical(fp) }

    /// The name a Mac is saved under when nothing names it (its first address): "studio.local" → "studio",
    /// "studio.tailnet.ts.net" → "studio"; an IP address stays as it is.
    public static func defaultName(for host: String) -> String {
        let h = host.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if h.contains(":") || h.split(separator: ".").allSatisfy({ UInt8($0) != nil }) { return h }
        return h.split(separator: ".").first.map(String.init) ?? h
    }

    /// Whole milliseconds (the JSON date's precision).
    public static func quantized(_ date: Date) -> Date {
        Date(timeIntervalSinceReferenceDate: (date.timeIntervalSinceReferenceDate * 1000).rounded() / 1000)
    }

    // MARK: JSON

    public func jsonData() throws -> Data { try Self.makeEncoder().encode(self) }

    public static func decode(json data: Data) throws -> HostRecordV1 {
        try makeDecoder().decode(HostRecordV1.self, from: data)
    }

    /// ISO 8601 UTC with milliseconds (`2026-12-03T12:00:00.000Z`); keys sorted, so equal records encode equally.
    public static func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(date.formatted(Self.fractionalISO))
        }
        return e
    }

    /// Reads ISO 8601 with or without fractional seconds.
    public static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            let s = try c.decode(String.self)
            if let date = try? Date(s, strategy: Self.fractionalISO) { return date }
            if let date = try? Date(s, strategy: Date.ISO8601FormatStyle()) { return date }
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Not an ISO 8601 date: \(s)")
        }
        return d
    }

    private static let fractionalISO = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    // MARK: Decoding with defaults

    /// The synthesized `encode(to:)` writes optionals with `encodeIfPresent`, so a nil `relay`, `curtainOnConnect` or
    /// `stamps` writes no key.
    private enum CodingKeys: String, CodingKey {
        case v, fp, keyAlg, name, addrs, prefs, editedAt, removed, relay, curtainOnConnect, stamps
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decode(Int.self, forKey: .v)
        fp = Self.canonicalFingerprint(try c.decode(String.self, forKey: .fp))
        keyAlg = try c.decodeIfPresent(String.self, forKey: .keyAlg) ?? Self.keyAlgorithm
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        addrs = try c.decodeIfPresent([HostAddress].self, forKey: .addrs) ?? []
        prefs = try c.decodeIfPresent(HostPrefs.self, forKey: .prefs) ?? .empty
        editedAt = Self.quantized(try c.decode(Date.self, forKey: .editedAt))
        removed = try c.decodeIfPresent(Bool.self, forKey: .removed) ?? false
        relay = try c.decodeIfPresent(RelayConfig.self, forKey: .relay)
        curtainOnConnect = try c.decodeIfPresent(Bool.self, forKey: .curtainOnConnect)
        stamps = try c.decodeIfPresent(HostFieldStamps.self, forKey: .stamps)
    }
}

/// A record's stamps with every gap filled (the merge works on these).
struct ResolvedStamps: Equatable {
    var name: Date
    var prefs: Date
    var relay: Date
    var curtain: Date
    var order: Date
    var removed: Date?
    var restored: Date?
    var added: [String: Date]
    var addrsRemoved: [String: Date]

    var stored: HostFieldStamps {
        HostFieldStamps(name: name, prefs: prefs, relay: relay, curtain: curtain, order: order, removed: removed,
                        restored: restored, addrsAdded: added.isEmpty ? nil : added,
                        addrsRemoved: addrsRemoved.isEmpty ? nil : addrsRemoved)
    }
}
