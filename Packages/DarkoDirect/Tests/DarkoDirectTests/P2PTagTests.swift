// darko-display (MIT). The Direct Wireless privacy tag (M3 blueprint §3.3). The golden vectors come from Python's
// `hmac` / `hashlib` / `base64.urlsafe_b64encode`:
//   key = sha256(b"darko-display.p2p.v1|" + fp).digest()
//   tag = urlsafe_b64encode(nonce + hmac.new(key, nonce, sha256).digest()[:8]).rstrip("=")
@testable import DarkoDirect
import Testing

struct P2PTagTests {
    static let fpA = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
    static let fpB = String(repeating: "ab", count: 32)

    @Test func goldenVectors() {
        #expect(P2PTag.make(fingerprint: Self.fpA, nonce: [0, 1, 2, 3, 4, 5, 6, 7]) == "AAECAwQFBgdXoowoY1oV8A")
        #expect(P2PTag.make(fingerprint: Self.fpA, nonce: [UInt8](repeating: 0xFF, count: 8)) == "___________0H4ORkS8lLw")
        #expect(P2PTag.make(fingerprint: Self.fpB, nonce: [0, 1, 2, 3, 4, 5, 6, 7]) == "AAECAwQFBgcuTr--WURJow")
        #expect(P2PTag.make(fingerprint: Self.fpB, nonce: [0xFB, 0xFF, 0xBF, 0xFE, 0x3E, 0x3F, 0xFC, 0x00])
                == "-_-__j4__AB8segCIhPs8g")
        // Fingerprints compare canonically (trimmed, lower-case).
        #expect(P2PTag.make(fingerprint: " " + Self.fpB.uppercased() + " ", nonce: [0, 1, 2, 3, 4, 5, 6, 7])
                == "AAECAwQFBgcuTr--WURJow")
    }

    @Test func tagIs22CharacterBase64URL() {
        for _ in 0..<200 {
            let tag = P2PTag.make(fingerprint: Self.fpA)
            #expect(tag.count == P2PTag.length)
            #expect(tag.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }, "\(tag)")
            #expect(P2PTag.verify(tag, fingerprint: Self.fpA))
        }
    }

    @Test func tagRotatesWithItsNonce() {
        let tags = Set((0..<100).map { _ in P2PTag.make(fingerprint: Self.fpA) })
        #expect(tags.count == 100, "a fresh nonce every registration")
        #expect(tags.allSatisfy { P2PTag.verify($0, fingerprint: Self.fpA) })
    }

    @Test func wrongFingerprintNeverMatches() {
        let tag = P2PTag.make(fingerprint: Self.fpA)
        #expect(!P2PTag.verify(tag, fingerprint: Self.fpB))
        #expect(P2PTag.match(tag, among: [Self.fpB]) == nil)
        #expect(P2PTag.match(tag, among: [Self.fpB, Self.fpA.uppercased()]) == Self.fpA)
        #expect(P2PTag.match(tag, among: [String]()) == nil)
        // Tampering with any character, or a malformed tag, never verifies.
        for index in [0, 7, 12, 21] {
            var chars = Array(tag)
            chars[index] = chars[index] == "A" ? "B" : "A"
            #expect(!P2PTag.verify(String(chars), fingerprint: Self.fpA), "character \(index)")
        }
        // The last character carries 4 spare bits: a non-canonical spelling of a valid tag is refused too.
        #expect(P2PTag.verify("AAECAwQFBgdXoowoY1oV8A", fingerprint: Self.fpA))
        #expect(!P2PTag.verify("AAECAwQFBgdXoowoY1oV8B", fingerprint: Self.fpA))
        for bad in ["", "AAECAwQFBgdXoowoY1oV8", "AAECAwQFBgdXoowoY1oV8AA", "AAECAwQFBgdXoowoY1oV8=",
                    "AAECAwQFBgdXoowoY1oV+A", "!!ECAwQFBgdXoowoY1oV8A"] {
            #expect(!P2PTag.verify(bad, fingerprint: Self.fpA), "\(bad)")
        }
    }

    @Test func constantTimeCompare() {
        let a: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8]
        #expect(P2PTag.constantTimeEqual(a, a))
        #expect(!P2PTag.constantTimeEqual(a, [0, 2, 3, 4, 5, 6, 7, 8]), "differs first")
        #expect(!P2PTag.constantTimeEqual(a, [1, 2, 3, 4, 5, 6, 7, 9]), "differs last")
        #expect(!P2PTag.constantTimeEqual(a, Array(a.prefix(7))), "lengths differ")
        #expect(P2PTag.constantTimeEqual([], []))
    }
}
