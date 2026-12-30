// darko-display (MIT). The diagnostics a person pastes into an AI chat ("Copy Diagnostics (for AI)…" on the Mac
// Viewer and the iPhone / iPad app) or an agent reads over SSH (`--fleet diag` on either Mac app), in one schema.
//
// Allowlist only. Every field is a flag, a count, a duration, a size or a closed enum, plus the build, the OS, the CPU
// and an abbreviated key ID. The few free-form inputs go through sanitizers that keep a fixed format or drop the
// value, so no address, host name, full key, token, credential, clipboard text or log line can reach the text or the
// JSON. A hint is a closed enum too: its sentence is fixed here.
import Foundation

public struct RedactedDiagnostics: Encodable, Equatable, Sendable {
    public static let schemaVersion = 1

    public enum App: String, Encodable, Sendable {
        case host = "Darko Host"
        case macViewer = "Darko Viewer"
        case iOSViewer = "Darko Display"
    }

    /// How the session reaches its Mac, as a class (never the address).
    public enum RouteClass: String, Codable, Sendable, CaseIterable {
        case lan = "LAN"
        case awdl = "AWDL"
        case tailscale = "Tailscale"
        case relay = "Relay"
        case usb = "USB"
        case direct = "Direct"
        case none = "None"
    }

    /// The saved-Mac directory's sync.
    public enum SyncStatus: String, Codable, Sendable, CaseIterable {
        case on, signedOut, local, checking, notNow, off
    }

    /// What the Host captures.
    public enum CaptureKind: String, Codable, Sendable, CaseIterable {
        case display, window, virtualDisplay, none
    }

    /// `FidelityMode`, by name.
    public enum Mode: String, Codable, Sendable, CaseIterable {
        case hybridAuto, strictLossless, compressed

        public init(_ mode: FidelityMode) {
            switch mode {
            case .hybridAuto: self = .hybridAuto
            case .strictLossless: self = .strictLossless
            case .compressed: self = .compressed
            }
        }

        public var title: String {
            switch self {
            case .hybridAuto: FidelityMode.hybridAuto.title
            case .strictLossless: FidelityMode.strictLossless.title
            case .compressed: FidelityMode.compressed.title
            }
        }
    }

    /// `FidelityStatus`, by name; `bestEffort`: Strict Lossless against a stock Glass Act Host.
    public enum FidelityStatusName: String, Codable, Sendable, CaseIterable {
        case applied, notNow, partial, bestEffort

        public init(_ status: FidelityStatus) {
            switch status {
            case .applied: self = .applied
            case .notNow: self = .notNow
            case .partial: self = .partial
            }
        }
    }

    /// A short, fixed piece of advice. The JSON carries the code; the text, the sentence.
    public enum Hint: String, Encodable, Sendable, CaseIterable {
        case noConsoleUser = "no_console_user"
        case deviceLockedSinceBoot = "device_locked_since_boot"
        case identityMissing = "identity_missing"
        case hostNotRunning = "host_not_running"
        case viewerNotRunning = "viewer_not_running"
        case grantScreenRecording = "grant_screen_recording"
        case grantAccessibility = "grant_accessibility"
        case noApprovedViewers = "no_approved_viewers"
        case relayOffline = "relay_offline"
        case relayedPath = "relayed_path"
        case slowLink = "slow_link"
        case inputLeaseDrops = "input_lease_drops"
        case signInToICloud = "sign_in_to_icloud"
        case iCloudPaused = "icloud_paused"
        case unsentDirectoryChanges = "unsent_directory_changes"
        case noSavedHosts = "no_saved_hosts"

        public var text: String { text(forOS: RedactedDiagnostics.currentOS) }

        /// Hint sentence tailored to `os` (e.g. macOS 27.3's System & App Protection Override vs older Accessibility).
        public func text(forOS os: String) -> String {
            switch self {
            case .noConsoleUser:
                "Nobody is logged in at this Mac as this user: log in at the Mac, or sign in remotely via Apple Screen Sharing (or pre-boot SSH if still at FileVault) first."
            case .deviceLockedSinceBoot:
                "This Mac hasn't been unlocked since it started: unlock it once at the Mac or via Apple Screen Sharing (for FileVault boots use pre-boot SSH; for planned reboots use fdesetup authrestart)."
            case .identityMissing: "No key yet: open the app once in the logged-in session to make it."
            case .hostNotRunning: "Darko Host isn't running: open it at the Mac."
            case .viewerNotRunning: "Darko Viewer isn't running: only saved state is shown."
            case .grantScreenRecording:
                "Darko Host needs Screen & System Audio Recording (Privacy & Security): ask the person at the Mac."
            case .grantAccessibility:
                if RedactedDiagnostics.isMacOS27_3OrLater(os) {
                    "Darko Host needs System & App Protection Override (Privacy & Security; choose Always rather than Ask First for unattended control): ask the person at the Mac."
                } else if os.hasPrefix("macOS ") {
                    "Darko Host needs \(RedactedDiagnostics.controlPermissionPaneName(forOS: os)) (Privacy & Security) for control: ask the person at the Mac."
                } else {
                    "Darko Host needs System & App Protection Override (Accessibility on older macOS, Privacy & Security) for control: ask the person at the Mac."
                }
            case .noApprovedViewers: "No viewer is approved on this Host yet."
            case .relayOffline: "The Zero-VPN relay isn't connected: check its signaling server URL."
            case .relayedPath: "The session is relayed: a direct path (LAN, Tailscale) would be faster."
            case .slowLink: "Round trip over 100 ms: Compressed (Data Saver) may feel smoother."
            case .inputLeaseDrops: "Input was dropped while the connection paused: the link stalls at times."
            case .signInToICloud: "Sign in to iCloud on this device to sync saved Macs."
            case .iCloudPaused: "iCloud sync is paused for now: try again later."
            case .unsentDirectoryChanges: "Some saved-Mac changes haven't reached iCloud yet."
            case .noSavedHosts: "No saved Macs on this device yet."
            }
        }
    }

    public struct Size: Codable, Equatable, Sendable {
        public var width: Int
        public var height: Int
    }

    /// The input lease's drops this session, by why the gate was closed, and its last recovery.
    public struct InputLease: Codable, Equatable, Sendable {
        public var droppedAwaitingFirstLease = 0
        public var droppedLeaseExpired = 0
        public var droppedGenerationChanged = 0
        public var droppedDetached = 0
        public var droppedByAppGate = 0
        public var leasesDroppedWaiting = 0
        /// Pause to reopen of the last completed recovery.
        public var lastRecoveryMs: Int?

        public init(droppedAwaitingFirstLease: Int = 0, droppedLeaseExpired: Int = 0,
                    droppedGenerationChanged: Int = 0, droppedDetached: Int = 0, droppedByAppGate: Int = 0,
                    leasesDroppedWaiting: Int = 0, lastRecoveryMs: Int? = nil) {
            self.droppedAwaitingFirstLease = droppedAwaitingFirstLease
            self.droppedLeaseExpired = droppedLeaseExpired
            self.droppedGenerationChanged = droppedGenerationChanged
            self.droppedDetached = droppedDetached
            self.droppedByAppGate = droppedByAppGate
            self.leasesDroppedWaiting = leasesDroppedWaiting
            self.lastRecoveryMs = lastRecoveryMs
        }

        public var totalDropped: Int {
            droppedAwaitingFirstLease + droppedLeaseExpired + droppedGenerationChanged + droppedDetached
                + droppedByAppGate
        }
    }

    public struct Session: Codable, Equatable, Sendable {
        public var connected: Bool
        public var routeClass: RouteClass
        public var fidelityMode: Mode?
        public var fidelityStatus: FidelityStatusName?
        public var exact: Bool?
        public var captureSize: Size?
        public var videoActive: Bool?
        public var rungHalved: Bool?
        /// One decimal place (`milliseconds`).
        public var rttMs: Double?
        public var processingMs: Double?
        public var inputLease: InputLease?

        public static let idle = Session(connected: false, routeClass: .none)

        public init(connected: Bool, routeClass: RouteClass, fidelityMode: Mode? = nil,
                    fidelityStatus: FidelityStatusName? = nil, exact: Bool? = nil, captureSize: Size? = nil,
                    videoActive: Bool? = nil, rungHalved: Bool? = nil, rttMs: Double? = nil,
                    processingMs: Double? = nil, inputLease: InputLease? = nil) {
            self.connected = connected
            self.routeClass = routeClass
            self.fidelityMode = fidelityMode
            self.fidelityStatus = fidelityStatus
            self.exact = exact
            self.captureSize = captureSize
            self.videoActive = videoActive
            self.rungHalved = rungHalved
            self.rttMs = rttMs.map(RedactedDiagnostics.milliseconds)
            self.processingMs = processingMs.map(RedactedDiagnostics.milliseconds)
            self.inputLease = inputLease
        }

        /// The fields `FIDELITY_STATE` carries (the mode stays this side's own choice).
        public mutating func apply(_ state: FidelityState?) {
            guard let state else { return }
            fidelityStatus = FidelityStatusName(state.status)
            exact = state.exact
            captureSize = Size(width: Int(state.captureWidth), height: Int(state.captureHeight))
            videoActive = state.videoActive
            rungHalved = state.rungHalved
        }

        /// The hints a connected session's path and input drops call for.
        public var hints: [Hint] {
            guard connected else { return [] }
            var hints: [Hint] = []
            if routeClass == .relay { hints.append(.relayedPath) }
            if (rttMs ?? 0) > 100 { hints.append(.slowLink) }
            if (inputLease?.totalDropped ?? 0) > 0 { hints.append(.inputLeaseDrops) }
            return hints
        }
    }

    public struct Directory: Codable, Equatable, Sendable {
        public var syncStatus: SyncStatus
        public var savedHostCount: Int
        public var unsentCount: Int
        public var zoneMade: Bool

        public init(syncStatus: SyncStatus, savedHostCount: Int, unsentCount: Int = 0, zoneMade: Bool = false) {
            self.syncStatus = syncStatus
            self.savedHostCount = savedHostCount
            self.unsentCount = unsentCount
            self.zoneMade = zoneMade
        }
    }

    public struct Host: Codable, Equatable, Sendable {
        public var listening: Bool
        public var inSession: Bool
        public var sessionsSinceLaunch: Int
        public var approvedViewerCount: Int
        public var captureKind: CaptureKind
        public var relayOnline: Bool
        public var relayAllowedCount: Int
        public var relayLiveSessions: Int
        /// As the running Host reads its own grants; nil: unknown (the Host isn't running to say).
        public var screenRecording: Bool?
        public var accessibility: Bool?

        public init(listening: Bool, inSession: Bool, sessionsSinceLaunch: Int, approvedViewerCount: Int,
                    captureKind: CaptureKind, relayOnline: Bool, relayAllowedCount: Int, relayLiveSessions: Int,
                    screenRecording: Bool?, accessibility: Bool?) {
            self.listening = listening
            self.inSession = inSession
            self.sessionsSinceLaunch = sessionsSinceLaunch
            self.approvedViewerCount = approvedViewerCount
            self.captureKind = captureKind
            self.relayOnline = relayOnline
            self.relayAllowedCount = relayAllowedCount
            self.relayLiveSessions = relayLiveSessions
            self.screenRecording = screenRecording
            self.accessibility = accessibility
        }
    }

    public let schemaVersion: Int
    /// Whole seconds, UTC.
    public var generatedAt: Date
    public var app: App
    /// "26.12.0 (202612140000, a1b2c3d)" (`sanitizedBuild`).
    public var build: String
    /// "macOS 27.3.0" (`sanitizedOS`).
    public var os: String
    /// "arm64" or "x86_64".
    public var arch: String
    /// "ga1qz8fw3…yhqw" (`abbreviatedKey`), never the whole key.
    public var localKeyAbbrev: String?
    public var session: Session
    /// The saved-Mac directory (the viewers).
    public var directory: Directory?
    /// The Host's own state (Darko Host).
    public var host: Host?
    public var hints: [Hint]

    public init(generatedAt: Date = Date(), app: App, build: String, os: String = RedactedDiagnostics.currentOS,
                arch: String = RedactedDiagnostics.currentArch, localKey: String?, session: Session,
                directory: Directory? = nil, host: Host? = nil, hints: [Hint] = []) {
        schemaVersion = Self.schemaVersion
        self.generatedAt = Date(timeIntervalSince1970: generatedAt.timeIntervalSince1970.rounded(.down))
        self.app = app
        self.build = Self.sanitizedBuildStamp(build)
        self.os = Self.sanitizedOS(os)
        self.arch = Self.sanitizedArch(arch)
        localKeyAbbrev = Self.abbreviatedKey(localKey)
        self.session = session
        self.directory = directory
        self.host = host
        var seen = Set<Hint>()
        self.hints = hints.filter { seen.insert($0).inserted }
    }

    // MARK: Text

    /// The same fields as lines a person or a model reads at a glance. Deterministic: fixed order and formats.
    public func formattedText() -> String {
        var lines = ["Darko diagnostics (schema \(schemaVersion)) · \(generatedAt.formatted(.iso8601))",
                     "App: \(app.rawValue) \(build) · \(os) · \(arch)"]
        if let localKeyAbbrev { lines.append("This device's key: \(localKeyAbbrev)") }

        lines.append("Session: "
            + (session.connected ? "connected · route \(session.routeClass.rawValue)" : "not connected"))
        if let mode = session.fidelityMode {
            var picture = [mode.title]
            if let status = session.fidelityStatus { picture.append(status.rawValue) }
            if let exact = session.exact { picture.append(exact ? "exact" : "not exact") }
            if let size = session.captureSize { picture.append("\(size.width)×\(size.height)") }
            if let video = session.videoActive { picture.append(video ? "video on" : "video off") }
            if let halved = session.rungHalved { picture.append(halved ? "half size" : "full size") }
            lines.append("Picture: " + picture.joined(separator: " · "))
        }
        let timing = [session.rttMs.map { "round trip \(Self.format($0)) ms" },
                      session.processingMs.map { "processing \(Self.format($0)) ms" }].compactMap { $0 }
        if !timing.isEmpty { lines.append("Timing: " + timing.joined(separator: " · ")) }
        if let lease = session.inputLease {
            lines.append("Input drops: \(lease.totalDropped) (first lease \(lease.droppedAwaitingFirstLease) · "
                + "expired \(lease.droppedLeaseExpired) · generation \(lease.droppedGenerationChanged) · "
                + "detached \(lease.droppedDetached) · app gate \(lease.droppedByAppGate))")
            lines.append("Input leases dropped waiting: \(lease.leasesDroppedWaiting) · last recovery "
                + (lease.lastRecoveryMs.map { "\($0) ms" } ?? "none"))
        }

        if let directory {
            lines.append("Saved Macs: \(directory.savedHostCount) · sync \(directory.syncStatus.rawValue) · "
                + "\(directory.unsentCount) unsent · zone \(directory.zoneMade ? "made" : "not made")")
        }
        if let host {
            lines.append("Host: \(host.listening ? "listening" : "not listening") · "
                + "\(host.inSession ? "in session" : "no session") · \(host.sessionsSinceLaunch) sessions since "
                + "launch · \(host.approvedViewerCount) approved viewers · capture \(host.captureKind.rawValue)")
            lines.append("Relay: \(host.relayOnline ? "online" : "offline") · \(host.relayAllowedCount) allowed · "
                + "\(host.relayLiveSessions) relayed sessions")
            lines.append("Permissions: Screen Recording \(Self.grant(host.screenRecording)) · "
                + "\(Self.controlPermissionPaneName(forOS: os)) \(Self.grant(host.accessibility))")
        }
        if !hints.isEmpty {
            lines.append("Hints:")
            lines += hints.map { "- \($0.text(forOS: os))" }
        }
        return lines.joined(separator: "\n")
    }

    private static func format(_ ms: Double) -> String { String(format: "%.1f", ms) }

    private static func grant(_ granted: Bool?) -> String { granted.map { $0 ? "granted" : "missing" } ?? "unknown" }

    // MARK: Sanitizers

    /// One decimal place; negative or non-finite values become 0.
    public static func milliseconds(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return 0 }
        return (min(value, 1_000_000) * 10).rounded() / 10
    }

    /// "26.12.0 (202612140000, a1b2c3d)" from the bundle's version, build number and commit, each kept only in its
    /// own format (dotted numbers, but never four that read as an IPv4 address; digits; 7–12 lowercase hex), else
    /// left out ("?" for the version).
    public static func sanitizedBuild(version: String?, build: String?, commit: String?) -> String {
        let v = version.flatMap {
            matches($0, #"[0-9]{1,4}(\.[0-9]{1,4}){0,3}"#) && !isIPv4Shaped($0) ? $0 : nil
        } ?? "?"
        let extras = [build.flatMap { matches($0, "[0-9]{1,14}") ? $0 : nil },
                      commit.flatMap { matches($0, "[0-9a-f]{7,12}") ? $0 : nil }].compactMap { $0 }
        return extras.isEmpty ? v : "\(v) (\(extras.joined(separator: ", ")))"
    }

    /// A stamp as `sanitizedBuild` writes it, rebuilt from its parts (anything else: "?").
    public static func sanitizedBuildStamp(_ stamp: String) -> String {
        let parts = stamp.split(separator: " ", maxSplits: 1).map(String.init)
        guard let version = parts.first else { return "?" }
        var extras: [String] = []
        if parts.count == 2 {
            let inner = parts[1]
            guard inner.hasPrefix("("), inner.hasSuffix(")") else {
                return sanitizedBuild(version: version, build: nil, commit: nil)
            }
            extras = inner.dropFirst().dropLast().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        }
        let build = extras.first { matches($0, "[0-9]{1,14}") }
        let commit = extras.first { matches($0, "[0-9a-f]{7,12}") && !matches($0, "[0-9]{1,14}") }
        return sanitizedBuild(version: version, build: build, commit: commit)
    }

    /// Four dot-separated decimal numbers 0–255 ("192.168.1.20"): an address, whatever field it came in.
    static func isIPv4Shaped(_ s: String) -> Bool {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { part in
            !part.isEmpty && part.allSatisfy(\.isASCII) && part.allSatisfy(\.isNumber) && (Int(part) ?? 256) <= 255
        }
    }

    /// "macOS 27.3.0", "iOS 27.2", "iPadOS 27.2"; anything else "?".
    public static func sanitizedOS(_ os: String) -> String {
        matches(os, #"(macOS|iOS|iPadOS) [0-9]{1,3}(\.[0-9]{1,3}){0,2}"#) ? os : "?"
    }

    public static func sanitizedArch(_ arch: String) -> String {
        ["arm64", "x86_64"].contains(arch) ? arch : "?"
    }

    /// The first 9 and last 4 characters of a `ga1…` key string ("ga1qz8fw3…yhqw"), from the whole key string or
    /// from upstream's "ga1qz8fw3k5… …0d2yhqw4". Anything else (hex, an address, a token) is nil.
    public static func abbreviatedKey(_ key: String?) -> String? {
        guard let key = key?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
        let bech = "[qpzry9x8gf2tvdw0s3jn54khce6mua7l]"
        if matches(key, "ga1\(bech){58}") {
            return key.prefix(9) + "…" + key.suffix(4)
        }
        if matches(key, "ga1\(bech){6,}(…|\\.\\.\\.)( (…|\\.\\.\\.))?\(bech){4,}") {
            let head = key.prefix(9), tail = key.suffix(4)
            return head + "…" + tail
        }
        return nil
    }

    /// What System Settings › Privacy & Security calls the Mac Host's control permission for `os`
    /// (matches `HostPermissions.PaneName.deviceControl`). On macOS 27.3+, "Accessibility" lists only assistive
    /// tools; remote control moved to "System & App Protection Override" (with per-app Ask First / Always grants).
    public static func controlPermissionPaneName(forOS os: String) -> String {
        guard let (major, minor) = macOSVersion(from: os) else { return "System & App Protection Override" }
        if major > 27 || (major == 27 && minor >= 3) { return "System & App Protection Override" }
        if major == 27 { return "Device Control and Data Access" }
        return "Accessibility"
    }

    /// True when `os` is macOS 27.3 or newer.
    public static func isMacOS27_3OrLater(_ os: String) -> Bool {
        guard let (major, minor) = macOSVersion(from: os) else { return false }
        return major > 27 || (major == 27 && minor >= 3)
    }

    /// What this Mac's System Settings › Privacy & Security calls the Host's control permission.
    public static var currentControlPermissionPaneName: String {
        controlPermissionPaneName(forOS: currentOS)
    }

    private static func macOSVersion(from os: String) -> (major: Int, minor: Int)? {
        guard os.hasPrefix("macOS ") else { return nil }
        let parts = os.dropFirst("macOS ".count).split(separator: ".").compactMap { Int($0) }
        guard let major = parts.first else { return nil }
        return (major, parts.count > 1 ? parts[1] : 0)
    }

    /// This device's OS, as `sanitizedOS` keeps it.
    public static var currentOS: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        #if os(macOS)
        let name = "macOS"
        #elseif os(iOS)
        let name = "iOS"
        #else
        let name = "?"
        #endif
        return "\(name) \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    public static var currentArch: String {
        #if arch(arm64)
        "arm64"
        #elseif arch(x86_64)
        "x86_64"
        #else
        "?"
        #endif
    }

    /// The whole string matches `pattern`.
    private static func matches(_ string: String, _ pattern: String) -> Bool {
        string.range(of: "^\(pattern)$", options: .regularExpression) != nil
    }
}
