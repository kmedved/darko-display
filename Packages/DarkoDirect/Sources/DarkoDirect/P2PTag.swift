// darko-display (MIT). The Direct Wireless advertisement's privacy tag (M3 blueprint §3.3).
//
// `t = base64url(nonce8 ‖ HMAC-SHA256(key: SHA256("darko-display.p2p.v1|" + fp64hex), nonce8)[0..<8])`, 22 characters,
// unpadded. The nonce is fresh on every registration (at least every 15 minutes while idle:
// `DirectWirelessHostCore.idleRotationInterval`) and the instance name is random, so a passive listener can't
// follow a Mac from place to place; a Viewer that saved the Host's fingerprint recognises it. Limitation: anyone who
// once completed a TLS handshake with the Host knows the fingerprint and can recognise the tag too.
import CryptoKit
import DarkoSync
import Foundation

public enum P2PTag {
    /// The HMAC key's domain (kept apart from the record name's and the relay room's).
    public static let domain = "darko-display.p2p.v1|"
    public static let nonceBytes = 8
    public static let macBytes = 8
    /// 16 bytes, base64url without padding.
    public static let length = 22

    /// The tag for `fingerprint` with a fresh random nonce.
    public static func make(fingerprint: String) -> String {
        var generator = SystemRandomNumberGenerator()
        return make(fingerprint: fingerprint, nonce: (0..<nonceBytes).map { _ in UInt8.random(in: 0...255, using: &generator) })
    }

    /// The tag for `fingerprint` with this nonce (8 bytes; a shorter one is zero-padded, a longer one cut).
    public static func make(fingerprint: String, nonce: [UInt8]) -> String {
        let nonce = Array((nonce + [UInt8](repeating: 0, count: nonceBytes)).prefix(nonceBytes))
        return base64URL(nonce + mac(key: key(fingerprint: fingerprint), nonce: nonce))
    }

    /// Whether `tag` was made from `fingerprint` (constant time in the MAC).
    public static func verify(_ tag: String, fingerprint: String) -> Bool {
        guard let (nonce, mac) = split(tag) else { return false }
        return constantTimeEqual(Self.mac(key: key(fingerprint: fingerprint), nonce: nonce), mac)
    }

    /// The saved fingerprint (canonical) `tag` was made from, if any. Every candidate is checked in full whatever
    /// matches, so the time taken doesn't say which one did.
    public static func match(_ tag: String, among fingerprints: some Sequence<String>) -> String? {
        guard let (nonce, mac) = split(tag) else { return nil }
        var found: String?
        for fingerprint in fingerprints {
            let fp = HostRecordV1.canonicalFingerprint(fingerprint)
            if constantTimeEqual(Self.mac(key: key(fingerprint: fp), nonce: nonce), mac), found == nil { found = fp }
        }
        return found
    }

    /// Equal length and contents, touching every byte whatever differs.
    public static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for i in a.indices { difference |= a[i] ^ b[i] }
        return difference == 0
    }

    // MARK: - Pieces

    static func key(fingerprint: String) -> SymmetricKey {
        let canonical = HostRecordV1.canonicalFingerprint(fingerprint)
        return SymmetricKey(data: SHA256.hash(data: Data((domain + canonical).utf8)))
    }

    static func mac(key: SymmetricKey, nonce: [UInt8]) -> [UInt8] {
        Array(HMAC<SHA256>.authenticationCode(for: nonce, using: key).prefix(macBytes))
    }

    /// The nonce and the MAC of a well-formed tag: 22 characters in canonical base64url (the last character's
    /// 4 spare bits zero), so one tag has exactly one spelling.
    static func split(_ tag: String) -> (nonce: [UInt8], mac: [UInt8])? {
        guard tag.utf8.count == length, let bytes = decodeBase64URL(tag), bytes.count == nonceBytes + macBytes,
              base64URL(bytes) == tag else {
            return nil
        }
        return (Array(bytes.prefix(nonceBytes)), Array(bytes.suffix(macBytes)))
    }

    static func base64URL(_ bytes: [UInt8]) -> String {
        var text = Data(bytes).base64EncodedString()
        text = text.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        while text.hasSuffix("=") { text.removeLast() }
        return text
    }

    static func decodeBase64URL(_ text: String) -> [UInt8]? {
        guard text.utf8.allSatisfy({ $0 != UInt8(ascii: "+") && $0 != UInt8(ascii: "/") && $0 != UInt8(ascii: "=") })
        else { return nil }
        var standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while standard.utf8.count % 4 != 0 { standard += "=" }
        return Data(base64Encoded: standard).map(Array.init)
    }
}
