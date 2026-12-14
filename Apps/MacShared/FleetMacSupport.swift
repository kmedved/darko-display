// darko-display (MIT). What both Mac apps' fleet command lines share (DEC-05 / DEC-06; Apps/MacHost/HostFleetCLI.swift,
// Apps/MacViewer/ViewerFleetCLI.swift): the runner (parse, run the verb with the main run loop turning, print, exit
// trailer), the console-user check, key parsing, and the identity check that never makes a key.

import DarkoCore
import Foundation
import GlassActTransport
import Security

/// Runs one `--fleet` invocation before `NSApplication` exists (`handleHostCLI` / `handleViewerCLI`, main thread).
@MainActor
enum FleetCLIRunner {
    /// What follows `--fleet` in `argv`, or nil when there's no `--fleet` (the app launches).
    static func fleetArguments(_ argv: [String]) -> [String]? {
        argv.firstIndex(of: "--fleet").map { Array(argv[($0 + 1)...]) }
    }

    /// Parses `args`, runs `dispatch` (async: CloudKit and the running app's answers), prints its result as text or
    /// `--json`, and returns its exit code. Under `--emit-exit-trailer`, stderr ends with `DARKO_FLEET_EXIT=<code>`.
    static func run(_ args: [String], valueOptions: Set<String>, flags: Set<String>, usage: String,
                    _ dispatch: @escaping @MainActor (FleetArguments) async -> FleetResult) -> Int32 {
        let wantsJSON = args.contains("--json")
        let result: FleetResult
        do {
            let parsed = try FleetArguments(args, valueOptions: valueOptions, flags: flags)
            if parsed.flags.contains("help") {
                result = FleetResult(text: usage, json: ["usage": .string(usage)])
            } else if parsed.positionals.isEmpty {
                result = .failure(.usage, code: "usage", "No verb given.\n\n\(usage)")
            } else {
                result = pump { await dispatch(parsed) }
            }
        } catch {
            result = .failure(.usage, code: "usage", "\(error.message)\n\n\(usage)")
        }
        let out = result.rendered(json: wantsJSON)
        fputs(out, result.goesToStderr(json: wantsJSON) ? stderr : stdout)
        fflush(stdout)
        if args.contains("--emit-exit-trailer") { fputs(FleetTrailer.line(result.exit.rawValue), stderr) }
        fflush(stderr)
        return result.exit.rawValue
    }

    /// A verb's wall-clock limit (`pump`), above the longest verb's own timeouts added up (the Viewer's `hosts
    /// enroll`: the iCloud check 5 s, the handoff 10 s, the fetch 10 s, the send 15 s).
    static let hardDeadline: TimeInterval = 45

    /// Runs `body` on the main actor while turning the main run loop, which `NSApplication.run()` would otherwise do:
    /// CloudKit's and `CKSyncEngine`'s callbacks, and every main-actor hop, need it. Past `timeout` (a timer, whatever
    /// `body` waits on: CloudKit's `accountStatus` or `cancelOperations` may never return) the loop stops and the
    /// answer is `timed_out` (exit 30); the process exits right after, which lets go of `directory.lock`.
    static func pump(timeout: TimeInterval = hardDeadline,
                     _ body: @escaping @MainActor () async -> FleetResult) -> FleetResult {
        let box = ResultBox()
        Task { @MainActor in
            let result = await body()
            if box.value == nil { box.value = result }
            CFRunLoopStop(CFRunLoopGetMain())
        }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler {
            MainActor.assumeIsolated {
                if box.value == nil {
                    box.value = .failure(.busy, code: "timed_out", "Didn't finish within \(Int(timeout)) s (iCloud or "
                        + "the running app didn't answer); a change may or may not have been saved. Check with "
                        + "`status` or `hosts list` before trying again.")
                }
            }
            CFRunLoopStop(CFRunLoopGetMain())
        }
        timer.resume()
        defer { timer.cancel() }
        let deadline = Date().addingTimeInterval(timeout + 1) // in case the main queue's timer is never served
        while box.value == nil {
            _ = CFRunLoopRunInMode(.defaultMode, 0.25, false)
            if box.value == nil, Date() > deadline {
                box.value = .failure(.busy, code: "timed_out", "Didn't finish within \(Int(timeout)) s.")
            }
        }
        return box.value!
    }

    @MainActor private final class ResultBox { var value: FleetResult? }

    /// "Usage: …" lines for a usage error, from the verb table.
    static func usageText(tool: String, verbs: [String]) -> String {
        (["Usage: \(tool) --fleet <verb> [--json] [--dry-run] [--yes]", ""] + verbs.map { $0.isEmpty ? "" : "  \($0)" })
            .joined(separator: "\n")
    }

    /// Who acted, for the audit log: this process and its user.
    static var auditActor: String { "fleet-cli pid=\(getpid()) user=\(NSUserName())" }
}

/// The logged-in console user (`/dev/console`'s owner), compared with this process's.
enum FleetConsole {
    enum State: Equatable {
        case thisUser
        /// Another user, or nobody ("root": the login window).
        case otherUser(String)
        /// The owner can't be read (a sandbox may refuse; scripts/darko-fleet checked before starting the Viewer).
        case unknown
    }

    static var state: State {
        guard let owner = (try? FileManager.default.attributesOfItem(atPath: "/dev/console"))?[.ownerAccountName]
            as? String else { return .unknown }
        return owner == NSUserName() && owner != "root" ? .thisUser : .otherUser(owner)
    }

    /// Known not to be this user: what the doctor fails and the hints flag.
    static var isOtherUser: Bool {
        if case .otherUser = state { return true }
        return false
    }

    /// The doctor's line: ok, fail (another user) or warn (unknown).
    static var check: (state: String, detail: String, code: String?) {
        switch state {
        case .thisUser: ("ok", "\(NSUserName()) is logged in at this Mac", nil)
        case .otherUser: ("fail", "\(NSUserName()) isn't the user logged in at this Mac’s screen", "no_console_user")
        case .unknown: ("warn", "the console's user can't be read here", nil)
        }
    }
}

/// A key as the command line takes it: `ga1…` or 64 hex digits (colons and case ignored).
enum FleetKey {
    /// The canonical 64-hex key ID, or nil when `input` isn't a key (a typo fails the `ga1` checksum).
    static func fingerprint(_ input: String) -> String? {
        let hex = QUICIdentity.normalize(input)
        return hex.count == 64 && hex.allSatisfy(\.isHexDigit) ? hex : nil
    }

    /// The `ga1…` string, abbreviated for a line of text.
    static func short(_ fingerprint: String) -> String { QUICIdentity.abbreviatedKeyString(fingerprint) }
    static func full(_ fingerprint: String) -> String { QUICIdentity.keyString(fingerprint) }
}

/// This app's identity, checked without ever making one: found where `QUICIdentity.loadForApp` keeps it, its key
/// proven by a P-256 signature that verifies against the certificate's key.
struct FleetIdentity: Sendable {
    enum Storage: String, Sendable {
        case secureEnclave = "Secure Enclave"
        case keychain = "Keychain"
        case file = "File"
    }

    enum Failure: Error, Equatable, Sendable {
        /// No key yet: the app hasn't run here.
        case missing
        /// The keychain refuses until the Mac is unlocked once after starting (`errSecInteractionNotAllowed`).
        case lockedSinceBoot
        case keychain(OSStatus)
        /// Found but couldn't be read (a damaged key file).
        case unreadable(String)
        /// The key didn't sign, or the signature didn't verify against the certificate's key.
        case signature(String)

        var code: String {
            switch self {
            case .missing: "identity_missing"
            case .lockedSinceBoot: "device_locked_since_boot"
            case .keychain: "keychain_error"
            case .unreadable: "identity_unreadable"
            case .signature: "signature_failed"
            }
        }

        var message: String {
            switch self {
            case .missing: "No key yet: open the app once in the logged-in session to make it (nothing was created)."
            case .lockedSinceBoot: "This Mac hasn't been unlocked since it started, so the keychain is closed: "
                + "log in at the Mac once."
            case .keychain(let status): "The keychain refused (OSStatus \(status))."
            case .unreadable(let why): "The key was found but can't be read: \(why)."
            case .signature(let why): "The key didn't pass a test signature: \(why)."
            }
        }

        var hint: RedactedDiagnostics.Hint? {
            switch self {
            case .missing: .identityMissing
            case .lockedSinceBoot: .deviceLockedSinceBoot
            case .keychain, .unreadable, .signature: nil
            }
        }
    }

    var fingerprint: String
    var storage: Storage

    var keyString: String { FleetKey.full(fingerprint) }

    /// `name`: the identity's name in `loadForApp` ("identity" for the Host, "viewer-identity" for the Viewer).
    static func check(name: String) -> Result<FleetIdentity, Failure> {
        let found: (identity: SecIdentity, source: QUICIdentity.Source)?
        do {
            found = try QUICIdentity.existingForApp(directory: AppPaths.dataDirectory, name: name)
        } catch KeychainIdentity.Failure.keychain(let status) {
            return .failure(status == errSecInteractionNotAllowed ? .lockedSinceBoot : .keychain(status))
        } catch {
            return .failure(.unreadable("\(error)"))
        }
        guard let found else { return .failure(.missing) }
        let storage: Storage = switch found.source {
        case .keychain(.secureEnclave): .secureEnclave
        case .keychain(.keychain): .keychain
        case .file: .file
        }
        guard let fingerprint = try? QUICIdentity.fingerprint(of: found.identity) else {
            return .failure(.signature("its certificate can't be read"))
        }
        if let failure = testSignature(found.identity, fingerprint: fingerprint) { return .failure(failure) }
        return .success(FleetIdentity(fingerprint: fingerprint, storage: storage))
    }

    /// Signs 32 random bytes with the private key (ECDSA P-256, SHA-256) and verifies with the key's public half,
    /// which must be the certificate's (its SPKI hash is the key ID).
    private static func testSignature(_ identity: SecIdentity, fingerprint: String) -> Failure? {
        var key: SecKey?
        guard SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess, let key else {
            return .signature("no private key")
        }
        let challenge = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, challenge as CFData,
                                                    &error) as Data? else {
            let code = error.map { CFErrorGetCode($0.takeRetainedValue()) } ?? Int(errSecInternalError)
            return code == Int(errSecInteractionNotAllowed) ? .lockedSinceBoot : .signature("OSStatus \(code)")
        }
        guard let publicKey = SecKeyCopyPublicKey(key),
              let point = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?,
              QUICIdentity.fingerprint(p256PublicKey: point) == fingerprint else {
            return .signature("the key isn't the certificate's")
        }
        guard SecKeyVerifySignature(publicKey, .ecdsaSignatureMessageX962SHA256, challenge as CFData,
                                    signature as CFData, &error) else {
            error?.release()
            return .signature("the signature didn't verify")
        }
        return nil
    }
}
