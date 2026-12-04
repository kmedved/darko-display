// darko-display (MIT). Relay constants and small helpers shared by the Host and the Viewers (transport blueprint
// §3.4, §3.5). Every string here that reaches the Worker is part of the wire contract with
// Server/SignalingWorker/src/auth.ts: change one side, change both.
import CryptoKit
import DarkoICEC
public import DarkoSync
public import Foundation
public import GlassActTransport

public enum RelayDefaults {
    /// The signaling Worker every build uses unless overridden (Server/SignalingWorker, `npx wrangler deploy`):
    /// `wss://darko-signaling.<your-subdomain>.workers.dev`, or your custom domain. Nil until a Worker is deployed:
    /// the relay then needs a per-host `HostRecordV1.relay.url` or a `signalingURLOverrideKey` override, and
    /// without one `ConnectionPathSelector` races direct addresses only.
    public static let signalingURL: URL? = nil

    /// UserDefaults key: a self-hosted Worker's base URL (`wss://…`, `https://…` is accepted and rewritten).
    public static let signalingURLOverrideKey = "DarkoRelay.signalingURL"
    /// UserDefaults key: false turns the relay off on this device (the "Internet relay" setting).
    public static let relayEnabledKey = "DarkoRelay.enabled"

    /// The base URL to signal through for a Host: its record's override, then this device's override, then
    /// `signalingURL`. Nil: no relay is configured.
    public static func signalingBaseURL(for relay: RelayConfig? = nil, defaults: UserDefaults = .standard) -> URL? {
        if let text = relay?.url, let url = normalizedBaseURL(text) { return url }
        if let text = defaults.string(forKey: signalingURLOverrideKey), let url = normalizedBaseURL(text) { return url }
        return signalingURL
    }

    /// Stores (or with nil, clears) this device's Worker override. Returns false for a URL `normalizedBaseURL` refuses.
    @discardableResult
    public static func setSignalingURLOverride(_ text: String?, defaults: UserDefaults = .standard) -> Bool {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            defaults.removeObject(forKey: signalingURLOverrideKey)
            return true
        }
        guard let url = normalizedBaseURL(text) else { return false }
        defaults.set(url.absoluteString, forKey: signalingURLOverrideKey)
        return true
    }

    /// Whether to try the relay for a Host: the record's `enabled` (nil: yes), this device's setting (unset: yes),
    /// and a configured URL.
    public static func isRelayEnabled(for relay: RelayConfig? = nil, defaults: UserDefaults = .standard) -> Bool {
        if relay?.enabled == false { return false }
        if defaults.object(forKey: relayEnabledKey) != nil, !defaults.bool(forKey: relayEnabledKey) { return false }
        return signalingBaseURL(for: relay, defaults: defaults) != nil
    }

    /// `wss://host[/prefix]` from what a person typed: http(s) becomes ws(s), a trailing slash goes, and anything
    /// without a host or with another scheme is refused. Cleartext `ws://` / `http://` is accepted only for a
    /// loopback host (`localhost`, `127.0.0.1`, `::1`: a local `wrangler dev` Worker or a test): the Worker hands
    /// out TURN credentials, which must never cross the internet unencrypted.
    public static func normalizedBaseURL(_ text: String) -> URL? {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while t.hasSuffix("/") { t.removeLast() }
        guard var parts = URLComponents(string: t), let scheme = parts.scheme?.lowercased(),
              let host = parts.host, !host.isEmpty else { return nil }
        switch scheme {
        case "wss", "https": parts.scheme = "wss"
        case "ws", "http":
            guard isLoopback(host: host) else { return nil }
            parts.scheme = "ws"
        default: return nil
        }
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }

    /// `localhost`, `127.0.0.1` or `::1` (bracketed or not, any case, an optional trailing dot on `localhost`).
    static func isLoopback(host: String) -> Bool {
        var h = host.lowercased()
        if h.hasPrefix("["), h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        return h == "localhost" || h == "localhost." || h == "127.0.0.1" || h == "::1"
    }

    /// The room's WebSocket: `<base>/v1/rooms/<room>/ws`.
    public static func roomURL(base: URL, room: String) -> URL {
        base.appendingPathComponent("v1").appendingPathComponent("rooms")
            .appendingPathComponent(room).appendingPathComponent("ws")
    }
}

/// Relay room IDs: one room per Host key (Server/SignalingWorker `roomFor`).
public enum RelayRoom {
    /// The domain separator of every relay hash and signature.
    public static let domain = "darko-display.relay.v1|"

    /// `hex(SHA256("darko-display.relay.v1|" + fp))`, `fp` canonicalized as `QUICIdentity.normalize` does (64
    /// lower-case hex digits; a `ga1…` key string or colons are accepted).
    public static func id(hostFingerprint: String) -> String {
        let fp = QUICIdentity.normalize(hostFingerprint)
        return SHA256.hash(data: Data((domain + fp).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// A Host's room: its record's override when set, else `id(hostFingerprint:)`.
    public static func id(for record: HostRecordV1) -> String {
        if let room = record.relay?.room?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           room.count == 64, room.allSatisfy(\.isHexDigit) {
            return room
        }
        return id(hostFingerprint: record.fp)
    }
}

/// How a session's path reads in the UI (blueprint §3.4 "Indicator").
public enum RelayPathLabel {
    /// "Direct · LAN", "Direct · Tailscale", "Direct · USB", "Direct · P2P Wi-Fi" (Direct Wireless, AWDL),
    /// "Internet · P2P", "Internet · Relayed (UDP)" / "(TCP)" / "(TLS 443)" / "(DTLS)", or "Internet · Relayed" when
    /// only the peer is relayed. `directKind`: what the dialed address was for a direct UDP path (nil: inferred from
    /// `directHost`, else LAN).
    public static func text(for info: PacketPathInfo, directKind: HostAddress.Kind? = nil,
                            directHost: String? = nil) -> String {
        switch info.kind {
        case .ice:
            guard info.route == .relayed else { return "Internet · P2P" }
            switch info.relayProtocol {
            case .udp: return "Internet · Relayed (UDP)"
            case .tcp: return "Internet · Relayed (TCP)"
            case .tls: return "Internet · Relayed (TLS 443)"
            case .dtls: return "Internet · Relayed (DTLS)"
            case .none: return "Internet · Relayed"
            }
        case .udp:
            let kind = directKind ?? directHost.map(inferredKind(forHost:)) ?? .lan
            return kind == .lan ? "Direct · LAN" : "Direct · Tailscale"
        case .peerToPeer:
            return "Direct · P2P Wi-Fi"
        case .usb:
            return "Direct · USB"
        }
    }

    /// Tailscale for its CGNAT range (100.64.0.0/10), its ULA prefix (fd7a:115c:a1e0::/48) and MagicDNS names
    /// (`*.ts.net`); LAN otherwise.
    public static func inferredKind(forHost host: String) -> HostAddress.Kind {
        let h = host.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")).lowercased()
        if h.hasSuffix(".ts.net") || h.hasSuffix(".ts.net.") { return .magicDNS }
        if h.hasPrefix("fd7a:115c:a1e0:") { return .tailscale }
        let octets = h.split(separator: ".")
        if octets.count == 4, let a = UInt8(octets[0]), let b = UInt8(octets[1]), a == 100, (64...127).contains(b) {
            return .tailscale
        }
        return .lan
    }
}

/// `darko_ice_version()`: "DarkoICE <version> (pion/ice v4.4.10; <go version>)". A link smoke test.
public func darkoICEVersion() -> String {
    String(cString: darko_ice_version())
}
