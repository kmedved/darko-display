// darko-display (MIT). The relay `hello` signature (transport blueprint §3.3, §3.4; Server/SignalingWorker
// src/auth.ts): ECDSA P-256 with SHA-256 over a UTF-8 string, as an X9.62 DER signature, by the device's existing
// Glass Act key — including a Secure Enclave key, which never leaves the device (F7).
public import CryptoKit
public import Foundation
import GlassActTransport
public import Security

/// Signs relay `hello`s with a device's P-256 key.
public protocol RelaySigning: Sendable {
    /// The public key as an uncompressed X9.63 point (65 bytes, `0x04 ‖ X ‖ Y`): the hello's `pub`.
    var publicKeyX963: Data { get }
    /// `QUICIdentity.fingerprint(p256PublicKey:)` of the key: its Glass Act key ID.
    var fingerprint: String { get }
    /// ECDSA P-256 / SHA-256 over `message`, X9.62 DER.
    func sign(_ message: Data) throws -> Data
}

public enum RelaySignerError: Error, Equatable, Sendable {
    case noPrivateKey
    case noPublicKey
    /// The key isn't P-256 (or its point isn't an uncompressed 65-byte X9.63 point).
    case notP256
    case signingFailed(String)
}

/// Which side a hello is for (`hello.role`).
public enum RelayRole: String, Codable, Sendable {
    case host
    case viewer
}

/// The exact bytes a client signs in `hello` (`authMessage` in auth.ts):
/// `darko-display.relay.v1|auth|<role>|<room>|<nonce exactly as sent>|<ts in decimal ms>`.
public enum RelayAuthMessage {
    public static func string(role: RelayRole, room: String, nonce: String, timestampMS: Int64) -> String {
        "\(RelayRoom.domain)auth|\(role.rawValue)|\(room)|\(nonce)|\(timestampMS)"
    }

    public static func payload(role: RelayRole, room: String, nonce: String, timestampMS: Int64) -> Data {
        Data(string(role: role, room: room, nonce: nonce, timestampMS: timestampMS).utf8)
    }
}

/// A Glass Act identity's key (`KeychainIdentity`, `QUICIdentity.loadOrCreate`), file, keychain or Secure Enclave:
/// `SecKeyCreateSignature` signs inside whatever holds the key.
public final class SecIdentityRelaySigner: RelaySigning, @unchecked Sendable {
    // SecKey is immutable and thread-safe for signing; `@unchecked` only because CF types aren't marked Sendable.
    private let privateKey: SecKey
    public let publicKeyX963: Data
    public let fingerprint: String

    public convenience init(identity: SecIdentity) throws {
        var key: SecKey?
        guard SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess, let key else {
            throw RelaySignerError.noPrivateKey
        }
        try self.init(privateKey: key)
    }

    public init(privateKey: SecKey) throws {
        guard let publicKey = SecKeyCopyPublicKey(privateKey) else { throw RelaySignerError.noPublicKey }
        guard let point = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?,
              point.count == 65, point.first == 0x04,
              SecKeyIsAlgorithmSupported(privateKey, .sign, .ecdsaSignatureMessageX962SHA256)
        else { throw RelaySignerError.notP256 }
        self.privateKey = privateKey
        publicKeyX963 = point
        fingerprint = QUICIdentity.fingerprint(p256PublicKey: point)
    }

    public func sign(_ message: Data) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let der = SecKeyCreateSignature(privateKey, .ecdsaSignatureMessageX962SHA256, message as CFData,
                                              &error) as Data? else {
            let reason = error.map { String(describing: $0.takeRetainedValue()) } ?? "unknown"
            throw RelaySignerError.signingFailed(reason)
        }
        return der
    }
}

/// A key held elsewhere: the Host signs through `HostControls.signWithHostKey` (the key never leaves
/// HostController) and publishes `HostControls.hostPublicKeyX963`.
public struct ClosureRelaySigner: RelaySigning {
    public let publicKeyX963: Data
    public let fingerprint: String
    private let signer: @Sendable (Data) -> Data?

    public init(publicKeyX963: Data, sign: @escaping @Sendable (Data) -> Data?) throws {
        guard publicKeyX963.count == 65, publicKeyX963.first == 0x04 else { throw RelaySignerError.notP256 }
        self.publicKeyX963 = publicKeyX963
        fingerprint = QUICIdentity.fingerprint(p256PublicKey: publicKeyX963)
        signer = sign
    }

    public func sign(_ message: Data) throws -> Data {
        guard let der = signer(message) else { throw RelaySignerError.signingFailed("the host key refused to sign") }
        return der
    }
}

/// A CryptoKit P-256 key in memory: tests, and tools with no Glass Act identity.
public struct EphemeralRelaySigner: RelaySigning {
    public let privateKey: P256.Signing.PrivateKey
    public var publicKeyX963: Data { privateKey.publicKey.x963Representation }
    public var fingerprint: String { QUICIdentity.fingerprint(p256PublicKey: publicKeyX963) }

    public init(privateKey: P256.Signing.PrivateKey = P256.Signing.PrivateKey()) {
        self.privateKey = privateKey
    }

    public func sign(_ message: Data) throws -> Data {
        try privateKey.signature(for: message).derRepresentation
    }
}
