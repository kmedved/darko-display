// darko-display (MIT). The relay hello's key handling against Glass Act and the Worker (src/auth.ts), and the Swift
// golden vectors the Worker's Vitest suite verifies (Server/SignalingWorker/test/vectors/swift-p256.json).
import CryptoKit
@testable import DarkoRelay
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
        #expect(RelayAuthMessage.string(role: .viewer, room: room, nonce: "bm9uY2U=", timestampMS: 1_764_763_200_000)
            == "darko-display.relay.v1|auth|viewer|\(room)|bm9uY2U=|1764763200000")
        #expect(RelayAuthMessage.payload(role: .host, room: "r", nonce: "n", timestampMS: 7)
            == Data("darko-display.relay.v1|auth|host|r|n|7".utf8))
    }

    @Test func secIdentitySignerMatchesGlassActAndVerifiesWithCryptoKit() throws {
        let (identity, fingerprint) = try makeIdentity("host")
        let signer = try SecIdentityRelaySigner(identity: identity)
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

    @Test func closureAndEphemeralSignersAgree() throws {
        let inner = EphemeralRelaySigner()
        let wrapped = try ClosureRelaySigner(publicKeyX963: inner.publicKeyX963) { try? inner.sign($0) }
        #expect(wrapped.fingerprint == inner.fingerprint)
        #expect(wrapped.fingerprint == QUICIdentity.fingerprint(p256PublicKey: inner.publicKeyX963))
        let message = Data("hello".utf8)
        let der = try wrapped.sign(message)
        #expect(inner.privateKey.publicKey.isValidSignature(try .init(derRepresentation: der), for: message))
        #expect(throws: RelaySignerError.notP256) { try ClosureRelaySigner(publicKeyX963: Data(count: 64)) { _ in nil } }
        let refusing = try ClosureRelaySigner(publicKeyX963: inner.publicKeyX963) { _ in nil }
        #expect(throws: RelaySignerError.self) { try refusing.sign(message) }
    }

    @Test func signedHelloCarriesTheKeyAndAVerifiableSignature() throws {
        let signer = EphemeralRelaySigner()
        let hello = try SignalingMessage.Hello.signed(role: .viewer, room: "room", nonce: "n0nce==", timestampMS: 42,
                                                      signer: signer, deviceName: String(repeating: "d", count: 80))
        #expect(hello.dev.count == 64, "the Worker's dev limit")
        #expect(Data(base64Encoded: hello.pub) == signer.publicKeyX963)
        let der = try #require(Data(base64Encoded: hello.sig))
        #expect(signer.privateKey.publicKey.isValidSignature(
            try .init(derRepresentation: der),
            for: RelayAuthMessage.payload(role: .viewer, room: "room", nonce: "n0nce==", timestampMS: 42)))
    }
}

/// `swift-p256.json`: real Swift signatures (SecKeyCreateSignature, a Glass Act SecIdentity, CryptoKit) that the
/// Worker's `derToRaw` + WebCrypto verify must accept, including the DER edge cases: an `r` / `s` with a leading
/// 0x00 sign byte (33-byte INTEGER) and an `r` / `s` that encodes in 31 bytes or fewer.
///
/// The file is generated when missing (or with `DARKO_RELAY_REGENERATE_VECTORS=1`) and verified on every run;
/// signatures are randomized, so regenerating rewrites every line.
@Suite struct RelaySignerVectorTests {
    static let generator = "DarkoRelayTests.RelaySignerVectorTests"
    static let file = repositoryRoot.appendingPathComponent("Server/SignalingWorker/test/vectors/swift-p256.json")

    struct Vector: Codable, Equatable {
        var name: String
        var pub: String
        var message: String
        var der: String
        var fingerprint: String?
        var room: String?
    }

    struct VectorFile: Codable {
        var generator: String
        var vectors: [Vector]
    }

    /// Lengths of r and s in an X9.62 DER signature, and whether each has a 0x00 sign byte.
    struct Shape: Equatable {
        var rLength: Int, sLength: Int
        var rLeadingZero: Bool { rLength == 33 }
        var sLeadingZero: Bool { sLength == 33 }
        var rShort: Bool { rLength <= 31 }
        var sShort: Bool { sLength <= 31 }

        init?(_ der: Data) {
            let b = [UInt8](der)
            guard b.count >= 8, b[0] == 0x30, Int(b[1]) == b.count - 2, b[2] == 0x02 else { return nil }
            let r = Int(b[3])
            guard 4 + r + 2 <= b.count, b[4 + r] == 0x02 else { return nil }
            let s = Int(b[5 + r])
            guard 6 + r + s == b.count else { return nil }
            rLength = r
            sLength = s
        }
    }

    @Test func goldenVectorsExistAndVerify() throws {
        let regenerate = ProcessInfo.processInfo.environment["DARKO_RELAY_REGENERATE_VECTORS"] == "1"
        if regenerate || !FileManager.default.fileExists(atPath: Self.file.path) {
            try Self.write(try Self.generate())
        }
        let file = try JSONDecoder().decode(VectorFile.self, from: Data(contentsOf: Self.file))
        #expect(file.generator == Self.generator)
        #expect(file.vectors.count >= 6)
        var shapes: [Shape] = []
        for v in file.vectors {
            let pub = try #require(Data(base64Encoded: v.pub), "\(v.name)")
            let der = try #require(Data(base64Encoded: v.der), "\(v.name)")
            let message = Data(v.message.utf8)
            let key = try P256.Signing.PublicKey(x963Representation: pub)
            let signature = try P256.Signing.ECDSASignature(derRepresentation: der)
            #expect(key.isValidSignature(signature, for: message), "\(v.name)")
            #expect(!key.isValidSignature(signature, for: message + Data("!".utf8)), "\(v.name)")
            #expect(Self.secKeyVerifies(pub: pub, message: message, der: der), "\(v.name): Security agrees")
            if let fp = v.fingerprint {
                #expect(fp == QUICIdentity.fingerprint(p256PublicKey: pub), "\(v.name)")
                if let room = v.room { #expect(room == RelayRoom.id(hostFingerprint: fp), "\(v.name)") }
            }
            shapes.append(try #require(Shape(der), "\(v.name): strict DER"))
        }
        #expect(shapes.contains { $0.rLeadingZero }, "an r with a leading 0x00")
        #expect(shapes.contains { $0.sLeadingZero }, "an s with a leading 0x00")
        #expect(shapes.contains { $0.rShort }, "an r of 31 bytes or fewer")
        #expect(shapes.contains { $0.sShort }, "an s of 31 bytes or fewer")
    }

    // MARK: Generation

    static func generate() throws -> VectorFile {
        let (identity, identityFP) = try makeIdentity("vector-host")
        let identitySigner = try SecIdentityRelaySigner(identity: identity)
        #expect(identitySigner.fingerprint == identityFP)
        let secKeySigner = try SecIdentityRelaySigner(privateKey: try softwareKey())
        let cryptoKitSigner = EphemeralRelaySigner()

        var vectors: [Vector] = []
        func add(_ name: String, _ signer: any RelaySigning, role: RelayRole, roomOf owner: any RelaySigning,
                 until accept: (Shape) -> Bool = { _ in true }) throws {
            let room = RelayRoom.id(hostFingerprint: owner.fingerprint)
            for attempt in 0..<20_000 {
                let nonce = Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
                let message = RelayAuthMessage.string(role: role, room: room, nonce: nonce,
                                                      timestampMS: 1_764_763_200_000 + Int64(attempt))
                let der = try signer.sign(Data(message.utf8))
                guard let shape = Shape(der), accept(shape) else { continue }
                vectors.append(Vector(name: name, pub: signer.publicKeyX963.base64EncodedString(), message: message,
                                      der: der.base64EncodedString(), fingerprint: signer.fingerprint,
                                      room: RelayRoom.id(hostFingerprint: signer.fingerprint)))
                return
            }
            Issue.record("no signature of shape \(name) in 20000 tries")
        }
        try add("SecIdentity (QUICIdentity.loadOrCreate) host hello", identitySigner, role: .host,
                roomOf: identitySigner) { $0.rLength == 32 && $0.sLength == 32 }
        try add("SecKeyCreateSignature viewer hello", secKeySigner, role: .viewer, roomOf: identitySigner)
        try add("r has a leading 0x00", secKeySigner, role: .viewer, roomOf: identitySigner) {
            $0.rLeadingZero && !$0.sLeadingZero
        }
        try add("s has a leading 0x00", identitySigner, role: .host, roomOf: identitySigner) {
            $0.sLeadingZero && !$0.rLeadingZero
        }
        try add("r and s both have a leading 0x00", cryptoKitSigner, role: .viewer, roomOf: identitySigner) {
            $0.rLeadingZero && $0.sLeadingZero
        }
        try add("r encodes in 31 bytes or fewer", cryptoKitSigner, role: .viewer, roomOf: identitySigner) { $0.rShort }
        try add("s encodes in 31 bytes or fewer", cryptoKitSigner, role: .viewer, roomOf: identitySigner) { $0.sShort }
        return VectorFile(generator: generator, vectors: vectors)
    }

    static func write(_ file: VectorFile) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(file)
        data.append(0x0A)
        try data.write(to: Self.file, options: .atomic)
    }

    /// A software P-256 key (not stored), signed through Security like a keychain or Secure Enclave key.
    static func softwareKey() throws -> SecKey {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw error!.takeRetainedValue() as any Error
        }
        return key
    }

    static func secKeyVerifies(pub: Data, message: Data, der: Data) -> Bool {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits as String: 256,
        ]
        guard let key = SecKeyCreateWithData(pub as CFData, attributes as CFDictionary, nil) else { return false }
        return SecKeyVerifySignature(key, .ecdsaSignatureMessageX962SHA256, message as CFData, der as CFData, nil)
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
