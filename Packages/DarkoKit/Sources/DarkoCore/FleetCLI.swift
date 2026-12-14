// darko-display (MIT). The fleet command line's shared parts (DEC-05 / DEC-06): `Darko Host --fleet …` and
// `Darko Viewer --fleet …`, which scripts/darko-fleet runs over SSH. Pure: the exit codes, the arguments, the JSON
// result (always with its `exitCode`), the exit trailer a sandboxed Viewer prints for `open -W` (which drops the
// app's exit status), the audit log, and the 0600 status files the running apps leave for it. The verbs are the
// apps' own (Apps/MacHost/HostFleetCLI.swift, Apps/MacViewer/ViewerFleetCLI.swift).
import Foundation

/// The command line's exit codes, the same for both apps.
public enum FleetExit: Int32, Sendable, CaseIterable {
    case ok = 0
    case error = 1
    /// Unknown verb or option, a malformed key or address.
    case usage = 2
    /// A change was only described: run it again with `--yes` (and without `--dry-run`).
    case needsConfirmation = 10
    /// The Mac isn't ready: nobody logged in, locked since boot, no key yet, iCloud unavailable.
    case preflightFailed = 20
    /// The running app didn't hand over or confirm in time (`viewer_busy`, `unconfirmed`).
    case busy = 30
    /// A key doesn't match what is saved (`key_mismatch`).
    case conflict = 40
}

public struct FleetUsageError: Error, Equatable, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
}

/// The arguments after `--fleet`: verbs (positionals), boolean flags and repeatable `--option value`s.
public struct FleetArguments: Equatable, Sendable {
    /// Every verb takes these.
    public static let commonFlags: Set<String> = ["json", "dry-run", "yes", "emit-exit-trailer", "help"]

    public private(set) var positionals: [String] = []
    public private(set) var flags: Set<String> = []
    public private(set) var options: [String: [String]] = [:]

    /// `--name value` and `--name=value` for `valueOptions` (a value starting with `--` only as `--name=--value`);
    /// `--flag` for `flags` and `commonFlags`; `--` ends the options. Anything else starting with `--` is a usage
    /// error.
    public init(_ args: some Sequence<String>, valueOptions: Set<String> = [], flags extra: Set<String> = [])
        throws(FleetUsageError) {
        var rest = Array(args)[...]
        var optionsEnded = false
        while let arg = rest.popFirst() {
            guard !optionsEnded, arg.hasPrefix("--") else {
                positionals.append(arg)
                continue
            }
            if arg == "--" {
                optionsEnded = true
                continue
            }
            let body = arg.dropFirst(2)
            let name = String(body.prefix { $0 != "=" })
            let inline = body.contains("=") ? String(body.drop { $0 != "=" }.dropFirst()) : nil
            if valueOptions.contains(name) {
                guard let value = inline ?? rest.popFirst(), !value.isEmpty else {
                    throw FleetUsageError("--\(name) needs a value")
                }
                // `--name --view-only` is a missing value, not a name: one starting with `--` must be inline.
                if inline == nil, value.hasPrefix("--") {
                    throw FleetUsageError("--\(name) needs a value (write --\(name)=\(value) if it starts with --)")
                }
                options[name, default: []].append(value)
            } else if Self.commonFlags.contains(name) || extra.contains(name) {
                guard inline == nil else { throw FleetUsageError("--\(name) takes no value") }
                flags.insert(name)
            } else {
                throw FleetUsageError("Unknown option --\(name)")
            }
        }
    }

    public var json: Bool { flags.contains("json") }
    public var dryRun: Bool { flags.contains("dry-run") }
    public var yes: Bool { flags.contains("yes") }
    public var emitExitTrailer: Bool { flags.contains("emit-exit-trailer") }
    /// A change goes ahead: `--yes`, and no `--dry-run`.
    public var confirmed: Bool { yes && !dryRun }

    public func values(_ name: String) -> [String] { options[name] ?? [] }
    public func value(_ name: String) -> String? { options[name]?.last }

    /// Throws for any option or extra flag given that `allowed` doesn't list (the common flags always pass).
    public func requireOnly(_ allowed: Set<String>) throws(FleetUsageError) {
        let given = Set(options.keys).union(flags.subtracting(Self.commonFlags))
        if let stray = given.subtracting(allowed).sorted().first {
            throw FleetUsageError("--\(stray) doesn't apply here")
        }
    }
}

/// A JSON value for the command line's results.
public enum FleetJSON: Codable, Equatable, Sendable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([FleetJSON])
    case object([String: FleetJSON])

    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .int(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(arrayLiteral elements: FleetJSON...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, FleetJSON)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
    public init(nilLiteral: ()) { self = .null }

    /// Any optional: nil is `null`.
    public init(_ value: String?) { self = value.map(FleetJSON.string) ?? .null }
    public init(_ value: Int?) { self = value.map(FleetJSON.int) ?? .null }
    public init(_ value: Bool?) { self = value.map(FleetJSON.bool) ?? .null }
    public init(_ value: Double?) { self = value.map(FleetJSON.double) ?? .null }
    public init(_ value: Date?) { self = value.map { .string($0.formatted(.iso8601)) } ?? .null }

    /// An `Encodable` value as JSON (its dates ISO 8601), e.g. `RedactedDiagnostics`.
    public init(encoding value: some Encodable) throws {
        self = try FleetFiles.makeDecoder().decode(FleetJSON.self, from: FleetFiles.makeEncoder().encode(value))
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int.self) { self = .int(i) }
        else if let d = try? c.decode(Double.self) { self = .double(d) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([FleetJSON].self) { self = .array(a) }
        else { self = .object(try c.decode([String: FleetJSON].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .int(let i): try c.encode(i)
        case .double(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }
}

/// One verb's outcome: its exit code, its text for people, and its JSON for agents.
public struct FleetResult: Equatable, Sendable {
    public var exit: FleetExit
    public var text: String
    public var json: [String: FleetJSON]

    public init(_ exit: FleetExit = .ok, text: String, json: [String: FleetJSON] = [:]) {
        self.exit = exit
        self.text = text
        self.json = json
    }

    /// A failure with a stable code (`"error"` in the JSON) and a sentence.
    public static func failure(_ exit: FleetExit, code: String, _ message: String,
                               json extra: [String: FleetJSON] = [:]) -> FleetResult {
        var json = extra
        json["error"] = .string(code)
        json["message"] = .string(message)
        return FleetResult(exit, text: "\(code): \(message)", json: json)
    }

    /// What goes to stdout: the JSON object (sorted keys, with `exitCode` and `ok`) or the text, newline-ended.
    public func rendered(json wantsJSON: Bool) -> String {
        guard wantsJSON else { return text.hasSuffix("\n") ? text : text + "\n" }
        var object = json
        object["exitCode"] = .int(Int(exit.rawValue))
        object["ok"] = .bool(exit == .ok)
        let encoder = FleetFiles.makeEncoder()
        encoder.outputFormatting.insert(.prettyPrinted)
        let data = (try? encoder.encode(FleetJSON.object(object))) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    /// Text for a success or a dry run goes to stdout, any other failure's to stderr; JSON always to stdout.
    public func goesToStderr(json wantsJSON: Bool) -> Bool {
        !wantsJSON && exit != .ok && exit != .needsConfirmation
    }
}

/// `DARKO_FLEET_EXIT=<code>`, the last line on stderr under `--emit-exit-trailer`: `open -W` (how
/// scripts/darko-fleet runs the sandboxed Viewer) reports only that the app ended, never its exit status.
public enum FleetTrailer {
    public static let prefix = "DARKO_FLEET_EXIT="
    public static func line(_ code: Int32) -> String { "\(prefix)\(code)\n" }
}

/// The small files the fleet command line and the running apps share (0600, in the app's data folder).
public enum FleetFiles {
    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// Replaces `url` with `value` as JSON: a sibling created 0600 (never wider), written whole, renamed over it.
    public static func writeJSON(_ value: some Encodable, to url: URL) throws {
        try writeAtomically(makeEncoder().encode(value), to: url)
    }

    /// The JSON at `url`, or nil when it's missing or doesn't decode.
    public static func readJSON<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? makeDecoder().decode(type, from: data)
    }

    public static func writeAtomically(_ data: Data, to url: URL) throws {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let temp = folder.appending(path: ".\(url.lastPathComponent).\(UUID().uuidString).tmp")
            .path(percentEncoded: false)
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        var failure: Int32 = 0
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let n = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    failure = errno
                    return
                }
                offset += n
            }
        }
        if close(fd) != 0, failure == 0 { failure = errno }
        if failure == 0, rename(temp, url.path(percentEncoded: false)) != 0 { failure = errno }
        guard failure != 0 else { return }
        unlink(temp)
        throw posixError(failure)
    }

    /// Appends one line (newline added) to the audit log at `url`, made 0600; `O_APPEND` keeps concurrent writers'
    /// lines whole.
    public static func appendLine(_ line: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(url.path(percentEncoded: false), O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        let bytes = Array((line.replacingOccurrences(of: "\n", with: " ") + "\n").utf8)
        guard bytes.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) == bytes.count else { throw posixError() }
    }

    /// An audit line: `<UTC time> <actor> <action> k=v …`.
    public static func auditLine(_ action: String, fields: KeyValuePairs<String, String> = [:], actor: String,
                                 at date: Date = Date()) -> String {
        ([date.formatted(.iso8601), actor, action] + fields.map { "\($0.key)=\($0.value)" }).joined(separator: " ")
    }

    /// `pid` names a live process. A sandboxed app may not signal another (EPERM): that's alive too.
    public static func isAlive(pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    static func posixError(_ code: Int32 = errno) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
