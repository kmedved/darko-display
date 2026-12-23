// darko-display (MIT). The relay `hello` signature (Server/SignalingWorker src/auth.ts): ECDSA P-256 with SHA-256 over
// a UTF-8 string, as an X9.62 DER signature, by the device's existing Glass Act key.
public import Foundation
import GlassActTransport
public import Security

public struct RelaySignerError: Error, Equatable, Sendable {
    public let reason: String

    public init(_ reason: String) { self.reason = reason }
}

/// Signs relay `hello`s with a device's P-256 key, wherever it is held: a file, the keychain, the Secure Enclave, or
/// the Host's `HostControls.signWithHostKey`.
public struct RelaySigner: Sendable {
    /// The public key as an uncompressed X9.63 point (65 bytes, `0x04 ‖ X ‖ Y`): the hello's `pub`.
    public let publicKeyX963: Data
    /// Its Glass Act key ID (`QUICIdentity.fingerprint(p256PublicKey:)`).
    public let fingerprint: String
    /// ECDSA P-256 / SHA-256 over the message, X9.62 DER.
    public let sign: @Sendable (Data) throws -> Data

    public init(publicKeyX963: Data, sign: @escaping @Sendable (Data) throws -> Data) throws {
        guard publicKeyX963.count == 65, publicKeyX963.first == 0x04 else {
            throw RelaySignerError("the public key isn't an uncompressed P-256 point")
        }
        self.publicKeyX963 = publicKeyX963
        fingerprint = QUICIdentity.fingerprint(p256PublicKey: publicKeyX963)
        self.sign = sign
    }

    /// A Viewer's own identity (`QUICIdentity`). A Secure Enclave key signs inside the enclave.
    public init(identity: SecIdentity) throws {
        var privateKey: SecKey?
        guard SecIdentityCopyPrivateKey(identity, &privateKey) == errSecSuccess, let privateKey,
              let publicKey = SecKeyCopyPublicKey(privateKey),
              let point = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?,
              SecKeyIsAlgorithmSupported(privateKey, .sign, .ecdsaSignatureMessageX962SHA256) else {
            throw RelaySignerError("the identity has no P-256 key that signs")
        }
        // SecKey is immutable and safe to sign with from any thread; CF types just aren't marked Sendable.
        nonisolated(unsafe) let key = privateKey
        try self.init(publicKeyX963: point) { message in
            var error: Unmanaged<CFError>?
            guard let der = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, message as CFData,
                                                  &error) as Data? else {
                throw RelaySignerError(error.map { String(describing: $0.takeRetainedValue()) } ?? "unknown")
            }
            return der
        }
    }
}

/// Which side a hello is for (`hello.role`).
public enum RelayRole: String, Codable, Sendable {
    case host
    case viewer
}

enum RelayAuthMessage {
    /// The exact bytes a client signs in `hello` (`authMessage` in auth.ts):
    /// `darko-display.relay.v1|auth|<role>|<room>|<nonce exactly as sent>|<ts in decimal ms>`.
    static func payload(role: RelayRole, room: String, nonce: String, timestampMS: Int64) -> Data {
        Data("\(RelayRoom.domain)auth|\(role.rawValue)|\(room)|\(nonce)|\(timestampMS)".utf8)
    }
}
