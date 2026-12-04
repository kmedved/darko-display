// Adapted from Duo Desktop app/DuoDesktop/ComputerSync.swift at 8249be0 (`SyncedComputer` / `CloudComputer`).
// MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes (UI blueprint §13): one record per Host keyed by its P-256 key fingerprint instead of a
// sync id; an allow-list of addresses and display prefs only (never a secret, never the viewer identity); removal is
// a dated tombstone in the same record (`removed`) rather than a nil computer; choices stay raw words so a newer
// build's values still read. M2 (transport blueprint §3.5) adds `relay`, still `v: 1`: optional overrides only, so
// an M1 device that edits the record and drops the key does no harm. M3 (M3 blueprint §4.4) adds
// `curtainOnConnect` the same way: a per-Mac choice that follows the Host to every device, top-level rather than in
// `prefs` because a connection rewrites `prefs` from the session's own state.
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

/// The synced record (`DarkoHost`, encrypted `payload` field), JSON:
/// `{"v":1,"fp":…,"keyAlg":"p256-spki-sha256","name":…,"addrs":[…],"prefs":{…},"editedAt":"…Z","removed":false}`,
/// plus `"relay":{…}` only when an override is set and `"curtainOnConnect":…` only when chosen (each omitted when nil,
/// so an M1 or M2 record re-encodes byte for byte).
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

    public init(fp: String, name: String, addrs: [HostAddress] = [], prefs: HostPrefs = .empty, editedAt: Date,
                removed: Bool = false, keyAlg: String = HostRecordV1.keyAlgorithm, relay: RelayConfig? = nil,
                curtainOnConnect: Bool? = nil) {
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

    /// The synthesized `encode(to:)` writes optionals with `encodeIfPresent`, so a nil `relay` or `curtainOnConnect`
    /// writes no key.
    private enum CodingKeys: String, CodingKey {
        case v, fp, keyAlg, name, addrs, prefs, editedAt, removed, relay, curtainOnConnect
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
    }
}
