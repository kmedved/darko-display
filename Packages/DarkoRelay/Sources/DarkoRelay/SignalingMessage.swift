// darko-display (MIT). The relay protocol v1's JSON frames (Server/SignalingWorker README "Protocol (v1)",
// src/core.ts `ServerMessage`). Every frame is one JSON object with a `"t"` type; base64 is standard with padding.
import Foundation
import GlassActWire

/// One STUN/TURN server as the Worker hands it out (`welcome.ice`, `incoming.ice`) and as `darko_ice_config_t`
/// takes it (`ice_servers_json`).
public struct ICEServer: Codable, Equatable, Sendable {
    public var urls: [String]
    public var username: String?
    public var credential: String?

    /// `ice_servers_json` for DarkoICE: `[{"urls":[…],"username":…,"credential":…}]`.
    static func json(_ servers: [ICEServer]) -> String {
        guard !servers.isEmpty, let data = try? SignalingMessage.encoder.encode(servers) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// One relay protocol frame, either direction.
public enum SignalingMessage: Equatable, Sendable {
    /// `sig.kind`: `cred` carries `{"ufrag","pwd"}`, `cand` a candidate string, `eoc` (end of candidates) nothing.
    public enum SigKind: String, Codable, Sendable { case cred, cand, eoc }

    /// `sig.data`, which the Worker forwards verbatim between two DarkoRelay ends.
    public enum SigData: Codable, Equatable, Sendable {
        case text(String)
        case fields([String: String])

        public init(from decoder: any Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let text = try? c.decode(String.self) {
                self = .text(text)
            } else {
                self = .fields(try c.decode([String: String].self))
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self {
            case .text(let text): try c.encode(text)
            case .fields(let fields): try c.encode(fields)
            }
        }
    }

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
        /// What the Host's list calls the device.
        public var dev: String

        /// Signs a hello for `room` with `signer`. The Worker takes at most 64 UTF-8 bytes of `dev` (src/core.ts
        /// `LIMITS.maxDev`): a longer name is cut.
        static func signed(role: RelayRole, room: String, nonce: String, timestampMS: Int64, signer: RelaySigner,
                           deviceName: String) throws -> Hello {
            let der = try signer.sign(RelayAuthMessage.payload(role: role, room: room, nonce: nonce,
                                                               timestampMS: timestampMS))
            return Hello(role: role, nonce: nonce, pub: signer.publicKeyX963.base64EncodedString(), ts: timestampMS,
                         sig: der.base64EncodedString(), dev: String(deviceName.utf8Prefix(64)))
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
    case sig(sid: String, kind: SigKind, data: SigData?)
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

    static let allowRollbackCode = "allow-rollback"

    /// The frame as JSON text.
    func encoded() throws -> String {
        String(decoding: try Self.encoder.encode(self), as: UTF8.self)
    }

    static func decode(_ text: String) throws -> SignalingMessage {
        try JSONDecoder().decode(SignalingMessage.self, from: Data(text.utf8))
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        return e
    }()
}

extension SignalingMessage: Codable {
    /// Every frame type's fields; nil ones stay off the wire.
    private struct Frame: Codable {
        var t: String
        var nonce: String?
        var exp: Int64?
        var role: RelayRole?
        var pub: String?
        var ts: Int64?
        var sig: String?
        var dev: String?
        var v: Int64?
        var fps: [String]?
        var sid: String?
        var ice: [ICEServer]?
        var viewerFp: String?
        var kind: SigKind?
        var data: SigData?
        var code: String?
    }

    public init(from decoder: any Decoder) throws {
        let f = try Frame(from: decoder)
        func required<Value>(_ value: Value?) throws -> Value {
            guard let value else {
                throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "\(f.t): a field is missing"))
            }
            return value
        }
        switch f.t {
        case "challenge": self = .challenge(nonce: try required(f.nonce), exp: try required(f.exp))
        case "hello":
            self = .hello(Hello(role: try required(f.role), nonce: try required(f.nonce), pub: try required(f.pub),
                                ts: try required(f.ts), sig: try required(f.sig), dev: f.dev ?? ""))
        case "ready": self = .ready(v: f.v ?? 0)
        case "allow": self = .allow(v: try required(f.v), fps: try required(f.fps))
        case "allow-ok": self = .allowOK(v: try required(f.v))
        case "welcome": self = .welcome(sid: try required(f.sid), ice: f.ice ?? [])
        case "incoming":
            self = .incoming(sid: try required(f.sid), viewerFp: try required(f.viewerFp), dev: f.dev ?? "",
                             ice: f.ice ?? [])
        case "sig": self = .sig(sid: try required(f.sid), kind: try required(f.kind), data: f.data)
        case "bye": self = .bye(sid: try required(f.sid))
        case "peer-gone": self = .peerGone(sid: try required(f.sid))
        case "host-offline": self = .hostOffline
        case "error": self = .error(code: try required(f.code), v: f.v, sid: f.sid)
        default: self = .unknown(type: f.t)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        let frame = switch self {
        case .challenge(let nonce, let exp): Frame(t: "challenge", nonce: nonce, exp: exp)
        case .hello(let h):
            Frame(t: "hello", nonce: h.nonce, role: h.role, pub: h.pub, ts: h.ts, sig: h.sig,
                  dev: h.dev.isEmpty ? nil : h.dev)
        case .ready(let v): Frame(t: "ready", v: v)
        case .allow(let v, let fps): Frame(t: "allow", v: v, fps: fps)
        case .allowOK(let v): Frame(t: "allow-ok", v: v)
        case .welcome(let sid, let ice): Frame(t: "welcome", sid: sid, ice: ice)
        case .incoming(let sid, let viewerFp, let dev, let ice):
            Frame(t: "incoming", dev: dev, sid: sid, ice: ice, viewerFp: viewerFp)
        case .sig(let sid, let kind, let data): Frame(t: "sig", sid: sid, kind: kind, data: data)
        case .bye(let sid): Frame(t: "bye", sid: sid)
        case .peerGone(let sid): Frame(t: "peer-gone", sid: sid)
        case .hostOffline: Frame(t: "host-offline")
        case .error(let code, let v, let sid): Frame(t: "error", v: v, sid: sid, code: code)
        case .unknown(let type): Frame(t: type)
        }
        try frame.encode(to: encoder)
    }
}
