// darko-display (MIT). The relay hello's key handling against Glass Act and the Worker (src/auth.ts).
import CryptoKit
@testable import DarkoRelay
import DarkoTestSupport
import Foundation
import GlassActTransport
import Security
import Testing

@Suite struct RelaySignerTests {
    // P-256 generator G as an X9.63 point, and the Worker's shell-computed goldens (test/auth.test.ts).
    static let g = "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296"
        + "4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5"
    static let gFingerprint = "5cd252fb0ce8932436faf8ccd1040981b89ee4ad6b9fe9e2a2b7e71aacb27cd3"
    static let gRoom = "e9199dbed96e66a8689adfc8278496fb7245702daa07d0aa9d313c9892fc6c0d"

    @Test func fingerprintAndRoomMatchTheWorkerGoldens() {
        #expect(QUICIdentity.fingerprint(p256PublicKey: Data(hex: Self.g)) == Self.gFingerprint)
        #expect(RelayRoom.id(hostFingerprint: Self.gFingerprint) == Self.gRoom)
        #expect(RelayRoom.id(hostFingerprint: Self.gFingerprint.uppercased()) == Self.gRoom, "canonicalized")
        #expect(RelayRoom.id(hostFingerprint: QUICIdentity.keyString(Self.gFingerprint)) == Self.gRoom, "ga1 key")
    }

    @Test func authMessageIsTheWorkersString() {
        let room = String(repeating: "ab", count: 32)
        #expect(RelayAuthMessage.payload(role: .viewer, room: room, nonce: "bm9uY2U=", timestampMS: 1_764_763_200_000)
            == Data("darko-display.relay.v1|auth|viewer|\(room)|bm9uY2U=|1764763200000".utf8))
    }

    @Test func identitySignerMatchesGlassActAndVerifiesWithCryptoKit() throws {
        let (identity, fingerprint) = try makeIdentity("host")
        let signer = try RelaySigner(identity: identity)
        #expect(signer.fingerprint == fingerprint, "the same key ID Glass Act pins")
        #expect(signer.publicKeyX963.count == 65 && signer.publicKeyX963.first == 0x04)
        let message = RelayAuthMessage.payload(role: .host, room: RelayRoom.id(hostFingerprint: fingerprint),
                                               nonce: "AAAA", timestampMS: 1)
        let der = try signer.sign(message)
        let key = try P256.Signing.PublicKey(x963Representation: signer.publicKeyX963)
        #expect(key.isValidSignature(try P256.Signing.ECDSASignature(derRepresentation: der), for: message))
        #expect(!key.isValidSignature(try P256.Signing.ECDSASignature(derRepresentation: der),
                                      for: message + Data("!".utf8)))
    }

    @Test func onlyAnUncompressedP256PointIsAKey() {
        #expect(throws: RelaySignerError.self) { try RelaySigner(publicKeyX963: Data(count: 64)) { $0 } }
        #expect(throws: RelaySignerError.self) { try RelaySigner(publicKeyX963: Data(count: 65)) { $0 } }
    }

    @Test func signedHelloCarriesTheKeyAndAVerifiableSignature() throws {
        let signer = RelaySigner.ephemeral()
        let hello = try SignalingMessage.Hello.signed(role: .viewer, room: "room", nonce: "n0nce==", timestampMS: 42,
                                                      signer: signer, deviceName: String(repeating: "d", count: 80))
        #expect(hello.dev.count == 64, "the Worker's dev limit")
        #expect(Data(base64Encoded: hello.pub) == signer.publicKeyX963)
        let der = try #require(Data(base64Encoded: hello.sig))
        let key = try P256.Signing.PublicKey(x963Representation: signer.publicKeyX963)
        #expect(key.isValidSignature(
            try .init(derRepresentation: der),
            for: RelayAuthMessage.payload(role: .viewer, room: "room", nonce: "n0nce==", timestampMS: 42)))
    }
}

extension Data {
    init(hex: String) {
        var bytes: [UInt8] = []
        var it = hex.makeIterator()
        while let hi = it.next(), let lo = it.next() { bytes.append(UInt8(String([hi, lo]), radix: 16)!) }
        self.init(bytes)
    }
}
