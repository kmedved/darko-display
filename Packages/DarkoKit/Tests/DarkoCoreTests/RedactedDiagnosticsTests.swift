import DarkoCore
import Foundation
import Testing

/// The diagnostics for AI are an allowlist: they read the same every time, and never carry an address, a host name, a
/// full key or a token, even when the sanitizers are handed one.
@Suite("Redacted diagnostics")
struct RedactedDiagnosticsTests {
    /// A key string's shape: "ga1" and 58 Bech32 characters.
    static let fullKey = "ga1" + String(String(repeating: "qz8fw3k5l0d2yhqw4", count: 4).prefix(58))
    static let shortKey = "ga1qz8fw3…" + fullKey.suffix(4)
    static let hexKey = "c0ffee00c0ffee00c0ffee00c0ffee00c0ffee00c0ffee00c0ffee00c0ffee00"
    static let at = Date(timeIntervalSince1970: 1_797_000_000.75)

    static func viewer() -> RedactedDiagnostics {
        var session = RedactedDiagnostics.Session(
            connected: true, routeClass: .lan, fidelityMode: .hybridAuto, rttMs: 3.24, processingMs: 12.06,
            inputLease: .init(droppedAwaitingFirstLease: 1, droppedLeaseExpired: 2, droppedGenerationChanged: 3,
                              droppedDetached: 0, droppedByAppGate: 4, leasesDroppedWaiting: 0, lastRecoveryMs: 180))
        session.apply(FidelityState(mode: .hybridAuto, exact: true, captureWidth: 2560, captureHeight: 1440))
        return RedactedDiagnostics(generatedAt: at, app: .macViewer, build: "26.12.0 (202612140000, a1b2c3d)",
                                   os: "macOS 27.3.0", arch: "arm64", localKey: fullKey, session: session,
                                   directory: .init(syncStatus: .on, savedHostCount: 4, unsentCount: 1, zoneMade: true),
                                   hints: [.unsentDirectoryChanges, .unsentDirectoryChanges])
    }

    static func host() -> RedactedDiagnostics {
        RedactedDiagnostics(generatedAt: at, app: .host, build: "26.12.0", os: "macOS 27.3.0", arch: "arm64",
                            localKey: nil, session: .idle,
                            host: .init(listening: true, inSession: false, sessionsSinceLaunch: 3,
                                        approvedViewerCount: 2, captureKind: .none, relayOnline: false,
                                        relayAllowedCount: 2, relayLiveSessions: 0, screenRecording: false,
                                        accessibility: true),
                            hints: [.grantScreenRecording, .relayOffline])
    }

    @Test func jsonKeys() throws {
        guard case let .object(viewer) = try FleetJSON(encoding: Self.viewer()),
              case let .object(host) = try FleetJSON(encoding: Self.host()) else {
            Issue.record("an object")
            return
        }
        #expect(viewer.keys.sorted() == ["app", "arch", "build", "directory", "generatedAt", "hints", "localKeyAbbrev",
                                         "os", "schemaVersion", "session"])
        #expect(host.keys.sorted() == ["app", "arch", "build", "generatedAt", "hints", "host", "os", "schemaVersion",
                                       "session"])
        #expect(viewer["schemaVersion"] == 1 && viewer["hints"] == ["unsent_directory_changes"])
        #expect(viewer["generatedAt"] == .string(Date(timeIntervalSince1970: 1_797_000_000).formatted(.iso8601)))
    }

    @Test func formatsTheSameEveryTime() {
        let text = Self.viewer().formattedText()
        #expect(text == Self.viewer().formattedText())
        #expect(text == """
        Darko diagnostics (schema 1) · \(Date(timeIntervalSince1970: 1_797_000_000).formatted(.iso8601))
        App: Darko Viewer 26.12.0 (202612140000, a1b2c3d) · macOS 27.3.0 · arm64
        This device's key: \(Self.shortKey)
        Session: connected · route LAN
        Picture: Hybrid (Auto) · applied · exact · 2560×1440 · video off · full size
        Timing: round trip 3.2 ms · processing 12.1 ms
        Input drops: 10 (first lease 1 · expired 2 · generation 3 · detached 0 · app gate 4)
        Input leases dropped waiting: 0 · last recovery 180 ms
        Saved Macs: 4 · sync on · 1 unsent · zone made
        Hints:
        - Some saved-Mac changes haven't reached iCloud yet.
        """)
        let hostText = Self.host().formattedText()
        #expect(hostText.contains("Host: listening · no session · 3 sessions since launch · 2 approved viewers"))
        #expect(hostText.contains("Permissions: Screen Recording missing · System & App Protection Override granted"))
        var unknown = Self.host()
        unknown.host?.screenRecording = nil
        #expect(unknown.formattedText().contains("Permissions: Screen Recording unknown · System & App Protection Override granted"))
        #expect(hostText.split(separator: "\n").count <= 25)
    }

    @Test func macOSControlPermissionAndRecoveryHints() {
        #expect(RedactedDiagnostics.controlPermissionPaneName(forOS: "macOS 27.3.0") == "System & App Protection Override")
        #expect(RedactedDiagnostics.controlPermissionPaneName(forOS: "macOS 27.0.0") == "Device Control and Data Access")
        #expect(RedactedDiagnostics.controlPermissionPaneName(forOS: "macOS 15.7.4") == "Accessibility")

        let hint27_3 = RedactedDiagnostics.Hint.grantAccessibility.text(forOS: "macOS 27.3.0")
        #expect(hint27_3.contains("System & App Protection Override"))
        #expect(hint27_3.contains("Always") && hint27_3.contains("Ask First"))

        let hint27_0 = RedactedDiagnostics.Hint.grantAccessibility.text(forOS: "macOS 27.0.0")
        #expect(hint27_0.contains("Device Control and Data Access"))

        let hint15 = RedactedDiagnostics.Hint.grantAccessibility.text(forOS: "macOS 15.7.4")
        #expect(hint15.contains("Accessibility"))

        let noConsole = RedactedDiagnostics.Hint.noConsoleUser.text(forOS: "macOS 27.3.0")
        #expect(noConsole.contains("Apple Screen Sharing") && noConsole.contains("pre-boot SSH"))

        let lockedBoot = RedactedDiagnostics.Hint.deviceLockedSinceBoot.text(forOS: "macOS 27.3.0")
        #expect(lockedBoot.contains("Apple Screen Sharing") && lockedBoot.contains("pre-boot SSH")
            && lockedBoot.contains("fdesetup authrestart"))

        var olderHost = Self.host()
        olderHost.os = "macOS 15.7.4"
        #expect(olderHost.formattedText().contains("Permissions: Screen Recording missing · Accessibility granted"))
    }

    @Test func aConnectedSessionsHints() {
        var session = RedactedDiagnostics.Session(connected: true, routeClass: .relay, rttMs: 100.1,
                                                  inputLease: .init(droppedLeaseExpired: 1))
        #expect(session.hints == [.relayedPath, .slowLink, .inputLeaseDrops])
        session.connected = false
        #expect(session.hints.isEmpty)
        #expect(RedactedDiagnostics.Session(connected: true, routeClass: .lan, rttMs: 100, inputLease: .init())
            .hints.isEmpty)
    }

    @Test func keysAreOnlyEverAbbreviated() {
        #expect(RedactedDiagnostics.abbreviatedKey(Self.fullKey) == Self.shortKey)
        #expect(RedactedDiagnostics.abbreviatedKey("ga1qz8fw3k5… …0d2yhqw4") == "ga1qz8fw3…hqw4")
        #expect(RedactedDiagnostics.abbreviatedKey(Self.hexKey) == nil)
        #expect(RedactedDiagnostics.abbreviatedKey("192.168.1.20") == nil)
        #expect(RedactedDiagnostics.abbreviatedKey("ga1qz8fw3…192.168.1.20") == nil)
        #expect(RedactedDiagnostics.abbreviatedKey(nil) == nil)
    }

    @Test func freeFormInputsKeepTheirFormatOrAreDropped() {
        #expect(RedactedDiagnostics.sanitizedBuild(version: "26.12.0", build: "202612140000", commit: "a1b2c3d")
            == "26.12.0 (202612140000, a1b2c3d)")
        #expect(RedactedDiagnostics.sanitizedBuild(version: "studio.local", build: "10.0.0.7", commit: Self.hexKey)
            == "?")
        #expect(RedactedDiagnostics.sanitizedBuildStamp("26.12 (studio.local, 192.168.1.5)") == "26.12")
        // An address where the version goes: four numbers 0–255 read as IPv4, so it's dropped.
        #expect(RedactedDiagnostics.sanitizedBuild(version: "192.168.1.20", build: nil, commit: nil) == "?")
        #expect(RedactedDiagnostics.sanitizedBuildStamp("10.0.0.7 (202612140000)") == "? (202612140000)")
        #expect(RedactedDiagnostics.sanitizedBuild(version: "26.12.0.1", build: nil, commit: nil) == "?")
        #expect(RedactedDiagnostics.sanitizedBuild(version: "26.12.0.300", build: nil, commit: nil) == "26.12.0.300")
        #expect(RedactedDiagnostics.sanitizedBuild(version: "26.12.0", build: nil, commit: nil) == "26.12.0")
        #expect(RedactedDiagnostics.sanitizedOS("macOS 27.3.0") == "macOS 27.3.0")
        #expect(RedactedDiagnostics.sanitizedOS("macOS 27.3 on studio.tailnet.ts.net") == "?")
        #expect(RedactedDiagnostics.sanitizedArch("arm64e; token=abc") == "?")
        #expect(RedactedDiagnostics.milliseconds(-.infinity) == 0)
        #expect(RedactedDiagnostics.milliseconds(3.26) == 3.3)
    }

    /// Every free-form input given a raw address, host name, key or token: neither the text nor the JSON carries it.
    @Test func neverCarriesAddressesNamesKeysOrTokens() throws {
        let hostile = [
            "192.168.1.20", "100.101.102.103", "fe80::1c2b:3a4d:5e6f:7a8b%en0", "fd7a:115c:a1e0::1",
            "studio.local", "studio.tailnet-1234.ts.net", Self.hexKey, "sk-ant-api03-SECRETSECRETSECRET",
            "Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ4In0.sig",
        ]
        for raw in hostile {
            let diagnostics = RedactedDiagnostics(
                generatedAt: Self.at, app: .iOSViewer, build: "26.12.0 (\(raw), \(raw))", os: "iOS 27.2 \(raw)",
                arch: raw, localKey: raw, session: Self.viewer().session,
                directory: .init(syncStatus: .local, savedHostCount: 1), hints: RedactedDiagnostics.Hint.allCases)
            let json = String(decoding: try FleetFiles.makeEncoder().encode(diagnostics), as: UTF8.self)
            for output in [diagnostics.formattedText(), json] {
                #expect(!output.contains(raw), "\(raw)")
                #expect(Self.leaks(output).isEmpty, "\(Self.leaks(output)) in \(output)")
            }
        }
    }

    /// What looks like an IPv4 or IPv6 address, a host name, a 64-hex key, a whole `ga1` key or a token.
    static func leaks(_ text: String) -> [String] {
        let patterns = [
            #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#,
            #"\b[0-9a-fA-F]{1,4}(?::[0-9a-fA-F]{0,4}){2,7}\b"#,
            #"\b[A-Za-z0-9-]+\.(?:local|ts\.net|lan|home|com|net|org|io)\b"#,
            #"\b[0-9a-fA-F]{64}\b"#,
            #"\bga1[qpzry9x8gf2tvdw0s3jn54khce6mua7l]{20,}\b"#,
            #"(?i)\b(?:bearer|token|sk-[a-z]+|eyJ[A-Za-z0-9_-]{10,})"#,
        ]
        return patterns.compactMap { pattern in
            text.range(of: pattern, options: .regularExpression).map { String(text[$0]) }
        }
    }
}
