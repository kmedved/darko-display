// darko-display (MIT). The relay protocol v1's JSON frames (Server/SignalingWorker README "Protocol (v1)",
// src/core.ts `ServerMessage`). Every frame is one JSON object with a `"t"` type; base64 is standard with padding.
import Foundation

/// Any JSON value: the opaque `data` of a `sig` frame, which the Worker forwards verbatim.
public enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }
}

/// One STUN/TURN server as the Worker hands it out (`welcome.ice`, `incoming.ice`) and as `darko_ice_config_t`
/// takes it (`ice_servers_json`). `urls` may arrive as one string or a list.
public struct ICEServer: Codable, Equatable, Sendable {
    public var urls: [String]
    public var username: String?
    public var credential: String?

    public init(urls: [String], username: String? = nil, credential: String? = nil) {
        self.urls = urls
        self.username = username
        self.credential = credential
    }

    private enum CodingKeys: String, CodingKey { case urls, username, credential }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let list = try? c.decode([String].self, forKey: .urls) {
            urls = list
        } else {
            urls = [try c.decode(String.self, forKey: .urls)]
        }
        username = try c.decodeIfPresent(String.self, forKey: .username)
        credential = try c.decodeIfPresent(String.self, forKey: .credential)
    }

    /// `ice_servers_json` for DarkoICE: `[{"urls":[…],"username":…,"credential":…}]`.
    public static func json(_ servers: [ICEServer]) -> String {
        guard !servers.isEmpty, let data = try? SignalingMessage.encoder.encode(servers) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// One relay protocol frame, either direction.
public enum SignalingMessage: Equatable, Sendable {
    /// `sig.kind`. darko-display's payloads (both ends are DarkoRelay; the Worker forwards `data` verbatim):
    /// `cred` / `restart` carry `{"ufrag","pwd"}`, `cand` a candidate string, `eoc` nothing.
    public enum SigKind: String, Codable, Sendable { case cred, cand, eoc, restart }

    /// The one unauthenticated client frame, signed over `RelayAuthMessage` (README step 2).
    public struct Hello: Equatable, Sendable {
        public var role: RelayRole
        /// The challenge nonce, echoed exactly.
        public var nonce: String
        /// Base64 X9.63 public key (65 bytes).
        public var pub: String
        /// Unix ms.
        public var ts: Int64
        /// Base64 X9.62 DER signature.
        public var sig: String
        /// ≤ 64 UTF-8 bytes (`maxDeviceBytes`); what the Host's list calls the device.
        public var dev: String

        /// The Worker's `hello.dev` limit, in UTF-8 bytes (src/core.ts `LIMITS.maxDev`).
        public static let maxDeviceBytes = 64

        public init(role: RelayRole, nonce: String, pub: String, ts: Int64, sig: String, dev: String) {
            self.role = role
            self.nonce = nonce
            self.pub = pub
            self.ts = ts
            self.sig = sig
            self.dev = dev
        }

        /// Signs a hello for `room` with `signer` (`dev` is cut to the Worker's 64 bytes: `deviceField`).
        public static func signed(role: RelayRole, room: String, nonce: String, timestampMS: Int64,
                                  signer: any RelaySigning, deviceName: String) throws -> Hello {
            let der = try signer.sign(RelayAuthMessage.payload(role: role, room: room, nonce: nonce,
                                                               timestampMS: timestampMS))
            return Hello(role: role, nonce: nonce, pub: signer.publicKeyX963.base64EncodedString(), ts: timestampMS,
                         sig: der.base64EncodedString(), dev: deviceField(deviceName))
        }

        /// `name` cut to whole Characters within `maxDeviceBytes` of UTF-8, as the Worker counts it: a name of
        /// emoji or accented letters that is 64 Characters long can be several times that many bytes.
        public static func deviceField(_ name: String) -> String {
            var field = ""
            var bytes = 0
            for character in name {
                bytes += character.utf8.count
                guard bytes <= maxDeviceBytes else { break }
                field.append(character)
            }
            return field
        }
    }

    /// server → client on connect: sign `nonce` before `exp` (Unix ms).
    case challenge(nonce: String, exp: Int64)
    case hello(Hello)
    /// server → host: authenticated; `v` is the stored allowlist version (0 if none).
    case ready(v: Int64)
    /// host → server: the allowlist (`v` strictly increasing).
    case allow(v: Int64, fps: [String])
    case allowOK(v: Int64)
    /// server → viewer: a session and this viewer's TURN credential.
    case welcome(sid: String, ice: [ICEServer])
    /// server → host: a viewer joined `sid`; `ice` is the host's own credential.
    case incoming(sid: String, viewerFp: String, dev: String, ice: [ICEServer])
    /// Either direction, relayed to the session's peer only.
    case sig(sid: String, kind: SigKind, data: JSONValue?)
    /// client → server: end `sid` and revoke both TURN usernames now.
    case bye(sid: String)
    /// server → survivor: the relay can no longer signal for `sid`. It does NOT mean the media path is dead.
    case peerGone(sid: String)
    /// server → viewer: the Host isn't online (close 4404 follows); nothing was minted.
    case hostOffline
    /// server → client. `allow-rollback` carries the stored `v`; `unknown-session` the `sid`.
    case error(code: String, v: Int64? = nil, sid: String? = nil)
    /// A type this build doesn't know (a newer Worker).
    case unknown(type: String)

    public static let allowRollbackCode = "allow-rollback"

    /// The frame as JSON text.
    public func encoded() throws -> String {
        String(decoding: try Self.encoder.encode(self), as: UTF8.self)
    }

    public static func decode(_ text: String) throws -> SignalingMessage {
        try decoder.decode(SignalingMessage.self, from: Data(text.utf8))
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        return e
    }()

    static let decoder = JSONDecoder()
}

extension SignalingMessage: Codable {
    private enum Key: String, CodingKey {
        case t, nonce, exp, role, pub, ts, sig, dev, v, fps, sid, ice, viewerFp, kind, data, code
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        let type = try c.decode(String.self, forKey: .t)
        switch type {
        case "challenge":
            self = .challenge(nonce: try c.decode(String.self, forKey: .nonce), exp: try c.decode(Int64.self, forKey: .exp))
        case "hello":
            self = .hello(Hello(role: try c.decode(RelayRole.self, forKey: .role),
                                nonce: try c.decode(String.self, forKey: .nonce),
                                pub: try c.decode(String.self, forKey: .pub),
                                ts: try c.decode(Int64.self, forKey: .ts),
                                sig: try c.decode(String.self, forKey: .sig),
                                dev: try c.decodeIfPresent(String.self, forKey: .dev) ?? ""))
        case "ready":
            self = .ready(v: try c.decodeIfPresent(Int64.self, forKey: .v) ?? 0)
        case "allow":
            self = .allow(v: try c.decode(Int64.self, forKey: .v), fps: try c.decode([String].self, forKey: .fps))
        case "allow-ok":
            self = .allowOK(v: try c.decode(Int64.self, forKey: .v))
        case "welcome":
            self = .welcome(sid: try c.decode(String.self, forKey: .sid),
                            ice: try c.decodeIfPresent([ICEServer].self, forKey: .ice) ?? [])
        case "incoming":
            self = .incoming(sid: try c.decode(String.self, forKey: .sid),
                             viewerFp: try c.decode(String.self, forKey: .viewerFp),
                             dev: try c.decodeIfPresent(String.self, forKey: .dev) ?? "",
                             ice: try c.decodeIfPresent([ICEServer].self, forKey: .ice) ?? [])
        case "sig":
            let data = try c.decodeIfPresent(JSONValue.self, forKey: .data)
            self = .sig(sid: try c.decode(String.self, forKey: .sid), kind: try c.decode(SigKind.self, forKey: .kind),
                        data: data == .null ? nil : data)
        case "bye":
            self = .bye(sid: try c.decode(String.self, forKey: .sid))
        case "peer-gone":
            self = .peerGone(sid: try c.decode(String.self, forKey: .sid))
        case "host-offline":
            self = .hostOffline
        case "error":
            self = .error(code: try c.decode(String.self, forKey: .code),
                          v: try c.decodeIfPresent(Int64.self, forKey: .v),
                          sid: try c.decodeIfPresent(String.self, forKey: .sid))
        default:
            self = .unknown(type: type)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        switch self {
        case .challenge(let nonce, let exp):
            try c.encode("challenge", forKey: .t)
            try c.encode(nonce, forKey: .nonce)
            try c.encode(exp, forKey: .exp)
        case .hello(let h):
            try c.encode("hello", forKey: .t)
            try c.encode(h.role, forKey: .role)
            try c.encode(h.nonce, forKey: .nonce)
            try c.encode(h.pub, forKey: .pub)
            try c.encode(h.ts, forKey: .ts)
            try c.encode(h.sig, forKey: .sig)
            if !h.dev.isEmpty { try c.encode(h.dev, forKey: .dev) }
        case .ready(let v):
            try c.encode("ready", forKey: .t)
            try c.encode(v, forKey: .v)
        case .allow(let v, let fps):
            try c.encode("allow", forKey: .t)
            try c.encode(v, forKey: .v)
            try c.encode(fps, forKey: .fps)
        case .allowOK(let v):
            try c.encode("allow-ok", forKey: .t)
            try c.encode(v, forKey: .v)
        case .welcome(let sid, let ice):
            try c.encode("welcome", forKey: .t)
            try c.encode(sid, forKey: .sid)
            try c.encode(ice, forKey: .ice)
        case .incoming(let sid, let viewerFp, let dev, let ice):
            try c.encode("incoming", forKey: .t)
            try c.encode(sid, forKey: .sid)
            try c.encode(viewerFp, forKey: .viewerFp)
            try c.encode(dev, forKey: .dev)
            try c.encode(ice, forKey: .ice)
        case .sig(let sid, let kind, let data):
            try c.encode("sig", forKey: .t)
            try c.encode(sid, forKey: .sid)
            try c.encode(kind, forKey: .kind)
            try c.encodeIfPresent(data, forKey: .data)
        case .bye(let sid):
            try c.encode("bye", forKey: .t)
            try c.encode(sid, forKey: .sid)
        case .peerGone(let sid):
            try c.encode("peer-gone", forKey: .t)
            try c.encode(sid, forKey: .sid)
        case .hostOffline:
            try c.encode("host-offline", forKey: .t)
        case .error(let code, let v, let sid):
            try c.encode("error", forKey: .t)
            try c.encode(code, forKey: .code)
            try c.encodeIfPresent(v, forKey: .v)
            try c.encodeIfPresent(sid, forKey: .sid)
        case .unknown(let type):
            try c.encode(type, forKey: .t)
        }
    }
}
