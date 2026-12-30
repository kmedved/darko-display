// darko-display (MIT). What both Mac apps' fleet command lines share (Apps/MacHost/HostFleetCLI.swift,
// Apps/MacViewer/ViewerFleetCLI.swift): the verb table and its runner, the doctor's checks, the console-user check, key
// parsing, and the identity check that never makes a key.

import DarkoCore
import Foundation
import GlassActTransport
import Security

/// One verb of a fleet command line.
struct FleetVerb {
    /// Its words: "doctor", "approvals add".
    var path: String
    /// How many operands follow them.
    var operands = 0
    /// The `--name value` options and the extra flags it takes.
    var options: Set<String> = []
    var flags: Set<String> = []
    /// Its operands and options in the usage text, then what it does.
    var syntax = ""
    var help = ""
    var run: @MainActor (FleetArguments) async throws -> FleetResult

    func matches(_ positionals: [String]) -> Bool {
        let words = path.split(separator: " ").map(String.init)
        return positionals.count == words.count + operands && positionals.starts(with: words)
    }

    var usageLine: String {
        let call = syntax.isEmpty ? path : "\(path) \(syntax)"
        return "  " + (help.isEmpty ? call : call.padding(toLength: 27, withPad: " ", startingAt: 0) + help)
    }
}

/// One app's `--fleet` command line, run before `NSApplication` exists (`handleHostCLI` / `handleViewerCLI`).
@MainActor
struct FleetCLI {
    var tool: String
    var verbs: [FleetVerb]
    /// The end of the usage text.
    var notes: [String]
    /// What a verb that throws couldn't read ("The saved Macs").
    var reads: String

    /// What follows `--fleet` in `argv`, or nil when there's no `--fleet` (the app launches).
    static func arguments(_ argv: [String]) -> [String]? {
        argv.firstIndex(of: "--fleet").map { Array(argv[($0 + 1)...]) }
    }

    var usage: String {
        (["Usage: \(tool) --fleet <verb> [--json] [--dry-run] [--yes]", ""] + verbs.map(\.usageLine) + [""]
            + notes.map { "  \($0)" }).joined(separator: "\n")
    }

    /// Parses `args`, runs the verb, prints its result as text or `--json`, and returns its exit code. Under
    /// `--emit-exit-trailer`, stderr ends with `DARKO_FLEET_EXIT=<code>`.
    func run(_ args: [String]) -> Int32 {
        let wantsJSON = args.contains("--json")
        let result = result(args)
        let out = result.rendered(json: wantsJSON)
        fputs(out, result.goesToStderr(json: wantsJSON) ? stderr : stdout)
        fflush(stdout)
        if args.contains("--emit-exit-trailer") { fputs(FleetTrailer.line(result.exit.rawValue), stderr) }
        fflush(stderr)
        return result.exit.rawValue
    }

    private func result(_ args: [String]) -> FleetResult {
        do {
            let parsed = try FleetArguments(args, valueOptions: verbs.reduce(into: []) { $0.formUnion($1.options) },
                                            flags: verbs.reduce(into: []) { $0.formUnion($1.flags) })
            if parsed.flags.contains("help") { return FleetResult(text: usage, json: ["usage": .string(usage)]) }
            guard !parsed.positionals.isEmpty else { return misused("No verb given.") }
            guard let verb = verbs.first(where: { $0.matches(parsed.positionals) }) else {
                return misused("Unknown verb “\(parsed.positionals.joined(separator: " "))”.")
            }
            try parsed.requireOnly(verb.options.union(verb.flags))
            return Self.pump {
                do {
                    return try await verb.run(parsed)
                } catch {
                    return .failure(.error, code: "unreadable", "\(reads) can't be read: \(error.localizedDescription)")
                }
            }
        } catch {
            return misused(error.message)
        }
    }

    /// A usage error (exit 2), with the usage text.
    func misused(_ message: String) -> FleetResult {
        .failure(.usage, code: "usage", "\(message)\n\n\(usage)")
    }

    /// A verb's wall-clock limit (`pump`), above the longest verb's own timeouts added up (the Viewer's `hosts
    /// enroll`: the iCloud check 5 s, the handoff 10 s, the fetch 10 s, the send 15 s).
    private static let hardDeadline: TimeInterval = 45

    /// Runs `body` on the main actor while turning the main run loop, which `NSApplication.run()` would otherwise do:
    /// CloudKit's and `CKSyncEngine`'s callbacks, and every main-actor hop, need it. Past the deadline, whatever
    /// `body` waits on (CloudKit's `accountStatus` or `cancelOperations` may never return), the answer is `timed_out`
    /// (exit 30); the process exits right after, which lets go of `directory.lock`.
    private static func pump(_ body: @escaping @MainActor () async -> FleetResult) -> FleetResult {
        let box = ResultBox()
        Task { @MainActor in
            box.value = await body()
            CFRunLoopStop(CFRunLoopGetMain())
        }
        let deadline = Date().addingTimeInterval(hardDeadline)
        while true {
            _ = CFRunLoopRunInMode(.defaultMode, 0.25, false)
            if let result = box.value { return result }
            if Date() > deadline {
                return .failure(.busy, code: "timed_out", "Didn't finish within \(Int(hardDeadline)) s (iCloud or "
                    + "the running app didn't answer); a change may or may not have been saved. Check with "
                    + "`status` or `hosts list` before trying again.")
            }
        }
    }

    @MainActor private final class ResultBox { var value: FleetResult? }

    /// One line in `fleet-audit.log`, next to the app's other files: who acted, and what was done.
    static func audit(_ action: String, _ fields: [(String, String)]) {
        let actor = "fleet-cli pid=\(getpid()) user=\(NSUserName())"
        let line = ([FleetFiles.auditLine(action, actor: actor)] + fields.map { "\($0.0)=\($0.1)" })
            .joined(separator: " ")
        try? FleetFiles.appendLine(line, to: AppPaths.dataDirectory.appending(path: "fleet-audit.log"))
    }
}

/// A running app's status file, as the command line reads it.
protocol FleetStatus: Codable, Sendable {
    var pid: Int32 { get }
}

extension FleetStatus {
    /// The running app's status: nil when there's none, or its process is gone.
    static func live(at url: URL) -> Self? {
        guard let status = FleetFiles.readJSON(Self.self, from: url), status.pid != getpid(),
              FleetFiles.isAlive(pid: status.pid) else { return nil }
        return status
    }
}

extension BuildInfo {
    static var fleetStamp: String {
        RedactedDiagnostics.sanitizedBuild(version: version, build: build, commit: commit)
    }
}

extension [RedactedDiagnostics.Hint] {
    var lines: [String] { isEmpty ? [] : ["Hints:"] + map { "- \($0.text)" } }
    var codes: FleetJSON { .array(map { .string($0.rawValue) }) }
}

extension FleetResult {
    /// A change not made yet (exit 10). `plan` follows "Would:".
    static func dryRun(_ plan: String, json: [String: FleetJSON]) -> FleetResult {
        var json = json
        json["dryRun"] = true
        return FleetResult(.needsConfirmation, text: "Would:\(plan)\nRun again with --yes to apply.", json: json)
    }

    /// `identity`: this app's key, never made here.
    static func identity(name: String) -> FleetResult {
        switch FleetIdentity.check(name: name) {
        case .success(let id):
            FleetResult(text: "\(id.keyString)\nfingerprint: \(id.fingerprint)\nstorage: \(id.storage.rawValue)",
                        json: ["key": .string(id.keyString), "fingerprint": .string(id.fingerprint),
                               "storage": .string(id.storage.rawValue), "signatureVerified": true])
        case .failure(let failure):
            .failure(.preflightFailed, code: failure.code, failure.message,
                     json: ["hints": (failure.hint.map { [$0] } ?? []).codes])
        }
    }

    /// `doctor`: not ready (exit 20) when any check fails.
    static func doctor(_ title: String, _ checks: [FleetCheck]) -> FleetResult {
        let hints = checks.compactMap(\.hint)
        return FleetResult(checks.contains { $0.state == .fail } ? .preflightFailed : .ok,
                           text: ([title] + checks.map(\.line) + hints.lines).joined(separator: "\n"),
                           json: ["checks": .array(checks.map(\.json)), "hints": hints.codes])
    }
}

/// One check of a doctor.
struct FleetCheck {
    enum State: String { case ok, warn, fail }
    var name: String
    var state: State
    var detail: String
    var code: String?
    var hint: RedactedDiagnostics.Hint?

    var json: FleetJSON {
        ["name": .string(name), "state": .string(state.rawValue), "detail": .string(detail), "code": FleetJSON(code)]
    }

    var line: String { "  \(state.rawValue.padding(toLength: 5, withPad: " ", startingAt: 0)) \(name): \(detail)" }

    static var console: FleetCheck {
        let name = "console user"
        return switch FleetConsole.state {
        case .thisUser: FleetCheck(name: name, state: .ok, detail: FleetConsole.detail)
        case .otherUser: FleetCheck(name: name, state: .fail, detail: FleetConsole.detail, code: "no_console_user",
                                    hint: .noConsoleUser)
        case .unknown: FleetCheck(name: name, state: .warn, detail: FleetConsole.detail)
        }
    }

    /// `name`: the identity's, as for `FleetIdentity.check`.
    static func identity(name: String) -> FleetCheck {
        switch FleetIdentity.check(name: name) {
        case .success(let id):
            FleetCheck(name: "identity", state: .ok, detail: "\(FleetKey.short(id.fingerprint)) in the "
                + "\(id.storage.rawValue) · test signature verified")
        case .failure(let failure):
            FleetCheck(name: "identity", state: .fail, detail: failure.message, code: failure.code, hint: failure.hint)
        }
    }
}

/// The logged-in console user (`/dev/console`'s owner), compared with this process's.
enum FleetConsole {
    enum State: Equatable {
        case thisUser
        /// Another user, or nobody ("root": the login window).
        case otherUser
        /// The owner can't be read (a sandbox may refuse; scripts/darko-fleet checked before starting the Viewer).
        case unknown
    }

    static var state: State {
        guard let owner = (try? FileManager.default.attributesOfItem(atPath: "/dev/console"))?[.ownerAccountName]
            as? String else { return .unknown }
        return owner == NSUserName() && owner != "root" ? .thisUser : .otherUser
    }

    static var detail: String {
        switch state {
        case .thisUser: "\(NSUserName()) is logged in at this Mac"
        case .otherUser: "\(NSUserName()) isn't the user logged in at this Mac’s screen"
        case .unknown: "the console's user can't be read here"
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
                + "unlock it once at the Mac or via Apple Screen Sharing (pre-boot SSH for FileVault boots; "
                + "fdesetup authrestart for planned reboots)."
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
