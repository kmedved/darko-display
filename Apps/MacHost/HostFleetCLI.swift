// Darko Host's fleet command line (DEC-05 / DEC-06): `Darko Host --fleet <verb>`, run straight from SSH (the Host
// isn't sandboxed) or through scripts/darko-fleet. It runs before AppKit or any listener starts (`handleHostCLI`) and
// never makes a key: the identity is looked up as it is (`FleetIdentity`). Approvals are edited in `approved_viewers`
// under its `FileStoreLock`, then `approvals.rev` is raised and a running Host confirms in `approvals.applied`
// (`HostApprovalsWatcher`). A change is only described (exit 10) until `--yes`. Exit codes: `FleetExit`.

import CoreGraphics
import DarkoCore
import Foundation
import GlassActTransport

@MainActor
enum HostFleetCLI {
    static let usage = FleetCLIRunner.usageText(tool: "Darko Host", verbs: [
        "doctor                     Is this Mac ready: console user, key (test signature), permissions, Host",
        "status                     Build, displays, permissions, key, approvals, the running Host and its relay",
        "diag                       Diagnostics for AI: allowlisted, no addresses, names or keys",
        "identity                   This Host's key (ga1…), its 64-hex ID and where it's kept (never makes one)",
        "approvals list             The approved viewers",
        "approvals add <key> [--name <name>] [--view-only] [--yes]",
        "approvals revoke <key> [--yes]",
        "",
        "<key> is a ga1… key string or 64 hex digits. Changes need --yes; --dry-run only describes them.",
        "Exit: 0 ok · 1 error · 2 usage · 10 needs --yes · 20 not ready · 30 unconfirmed · 40 key mismatch",
    ])

    /// How long a change waits for the running Host's `approvals.applied`.
    static let applyTimeout: Duration = .seconds(5)

    static func run(_ args: [String]) -> Int32 {
        FleetCLIRunner.run(args, valueOptions: ["name"], flags: ["view-only"], usage: usage) { await dispatch($0) }
    }

    static func dispatch(_ args: FleetArguments) async -> FleetResult {
        let p = args.positionals
        do {
            switch p.prefix(2).joined(separator: " ") {
            case "doctor" where p.count == 1:
                try args.requireOnly([])
                return doctor()
            case "status" where p.count == 1:
                try args.requireOnly([])
                return status()
            case "diag" where p.count == 1:
                try args.requireOnly([])
                return diag()
            case "identity" where p.count == 1:
                try args.requireOnly([])
                return identity()
            case "approvals list" where p.count == 2:
                try args.requireOnly([])
                return listApprovals()
            case "approvals add" where p.count == 3:
                try args.requireOnly(["name", "view-only"])
                return await change(.add(name: args.value("name"), viewOnly: args.flags.contains("view-only")),
                                    key: p[2], args: args)
            case "approvals revoke" where p.count == 3:
                try args.requireOnly([])
                return await change(.revoke, key: p[2], args: args)
            default:
                return .failure(.usage, code: "usage", "Unknown verb “\(p.joined(separator: " "))”.\n\n\(usage)")
            }
        } catch {
            return .failure(.usage, code: "usage", "\(error.message)\n\n\(usage)")
        }
    }

    // MARK: doctor

    private struct Check {
        enum State: String { case ok, warn, fail }
        var name: String
        var state: State
        var detail: String
        var code: String?

        var json: FleetJSON {
            ["name": .string(name), "state": .string(state.rawValue), "detail": .string(detail),
             "code": FleetJSON(code)]
        }
        var line: String { "  \(state.rawValue.padding(toLength: 5, withPad: " ", startingAt: 0)) \(name): \(detail)" }
    }

    private static func doctor() -> FleetResult {
        var checks: [Check] = []
        var hints: [RedactedDiagnostics.Hint] = []
        let console = FleetConsole.check
        checks.append(Check(name: "console user", state: Check.State(rawValue: console.state) ?? .warn,
                            detail: console.detail, code: console.code))
        if FleetConsole.isOtherUser { hints.append(.noConsoleUser) }
        switch FleetIdentity.check(name: "identity") {
        case .success(let identity):
            checks.append(Check(name: "identity", state: .ok,
                                detail: "\(FleetKey.short(identity.fingerprint)) in the \(identity.storage.rawValue) · "
                                    + "test signature verified"))
        case .failure(let failure):
            checks.append(Check(name: "identity", state: .fail, detail: failure.message, code: failure.code))
            if let hint = failure.hint { hints.append(hint) }
        }
        let live = HostFleetFiles.liveStatus()
        let permissions = Permissions(live: live)
        checks.append(permissions.check("screen recording", granted: permissions.screenRecording,
                                        code: "screen_recording_missing"))
        checks.append(permissions.check("accessibility", granted: permissions.accessibility,
                                        code: "accessibility_missing"))
        if live != nil {
            if !permissions.screenRecording { hints.append(.grantScreenRecording) }
            if !permissions.accessibility { hints.append(.grantAccessibility) }
        }
        if let live {
            checks.append(Check(name: "host", state: .ok,
                                detail: "running (pid \(live.pid)) · "
                                    + (live.host.listening ? "listening" : "not listening")))
        } else {
            checks.append(Check(name: "host", state: .warn, detail: "not running", code: "host_not_running"))
            hints.append(.hostNotRunning)
        }
        let failed = checks.contains { $0.state == .fail }
        let text = (["Darko Host doctor"] + checks.map(\.line) + hintLines(hints)).joined(separator: "\n")
        return FleetResult(failed ? .preflightFailed : .ok, text: text,
                           json: ["checks": .array(checks.map(\.json)), "hints": hintCodes(hints)])
    }

    /// Screen Recording and Accessibility: the running Host's own reading when there is one (authoritative), else
    /// this process's, which from SSH may judge the session rather than Darko Host.
    private struct Permissions {
        var screenRecording: Bool
        var accessibility: Bool
        var fromHost: Bool

        init(live: HostFleetFiles.Status?) {
            screenRecording = live?.host.screenRecording ?? HostFleetFiles.screenRecordingGranted
            accessibility = live?.host.accessibility ?? HostFleetFiles.accessibilityGranted
            fromHost = live != nil
        }

        var source: String { fromHost ? "host" : "cli" }

        func check(_ name: String, granted: Bool, code: String) -> Check {
            if granted { return Check(name: name, state: .ok, detail: "granted" + (fromHost ? "" : " (this process)")) }
            guard fromHost else {
                return Check(name: name, state: .warn,
                             detail: "not granted to this process; open Darko Host to read its own grant", code: code)
            }
            return Check(name: name, state: .fail, detail: "not granted to Darko Host", code: code)
        }
    }

    // MARK: status

    private static func status() -> FleetResult {
        let live = HostFleetFiles.liveStatus()
        let permissions = Permissions(live: live)
        let identity = FleetIdentity.check(name: "identity")
        let approved = approvedViewers().all
        let displays = onlineDisplays()
        let appliedRevision = FleetFiles.readJSON(HostFleetFiles.Applied.self,
                                                  from: HostFleetFiles.appliedURL)?.revision
        let hints = statusHints(live: live, permissions: permissions, identity: identity, approvedCount: approved.count)

        var lines = ["Darko Host \(buildStamp) · \(RedactedDiagnostics.currentOS) · \(RedactedDiagnostics.currentArch)",
                     "Console: \(FleetConsole.check.detail)",
                     "Permissions: Screen Recording \(permissions.screenRecording ? "granted" : "missing") · "
                         + "Accessibility \(permissions.accessibility ? "granted" : "missing") "
                         + "(\(permissions.fromHost ? "as the running Host reads them" : "this process"))",
                     "Displays: \(displays.count) online"
                         + displays.map { " · \($0.width)×\($0.height)\($0.main ? " (main)" : "")" }.joined()]
        var identityJSON: FleetJSON
        switch identity {
        case .success(let id):
            lines.append("Key: \(FleetKey.short(id.fingerprint)) · \(id.storage.rawValue)")
            identityJSON = ["key": .string(id.keyString), "storage": .string(id.storage.rawValue)]
        case .failure(let failure):
            lines.append("Key: \(failure.code)")
            identityJSON = ["error": .string(failure.code)]
        }
        lines.append("Approved viewers: \(approved.count)")
        var hostJSON: FleetJSON = ["running": false, "reason": "host_not_running"]
        if let live {
            let h = live.host
            lines.append("Host: running (pid \(live.pid)) · \(h.listening ? "listening" : "not listening") · "
                + "\(h.inSession ? "in session" : "no session") · \(h.sessionsSinceLaunch) sessions since launch · "
                + "capture \(h.captureKind.rawValue)")
            lines.append("Relay: \(live.relay.state) · \(h.relayAllowedCount) allowed · \(h.relayLiveSessions) relayed "
                + "sessions · allowlist v\(live.relay.publishedAllowVersion) acked v\(live.relay.ackedAllowVersion)")
            lines.append("Last status: \(live.lastStatusLine)")
            hostJSON = ["running": true, "pid": .int(Int(live.pid)), "updatedAt": FleetJSON(live.updatedAt),
                        "state": (try? FleetJSON(encoding: h)) ?? .null,
                        "session": (try? FleetJSON(encoding: live.session)) ?? .null,
                        "relay": (try? FleetJSON(encoding: live.relay)) ?? .null,
                        "identityStorage": .string(live.identityStorage),
                        "lastStatusLine": .string(live.lastStatusLine)]
        } else {
            lines.append("Host: not running")
        }
        let revision = HostFleetFiles.currentRevision()
        lines.append("Approvals revision: \(revision) · applied \(appliedRevision.map(String.init) ?? "never")")
        lines += hintLines(hints)

        return FleetResult(text: lines.joined(separator: "\n"), json: [
            "build": .string(buildStamp), "os": .string(RedactedDiagnostics.currentOS),
            "arch": .string(RedactedDiagnostics.currentArch), "consoleUser": .bool(FleetConsole.state == .thisUser),
            "permissions": ["screenRecording": .bool(permissions.screenRecording),
                            "accessibility": .bool(permissions.accessibility), "source": .string(permissions.source)],
            "displays": .array(displays.map {
                ["width": .int($0.width), "height": .int($0.height), "main": .bool($0.main)]
            }),
            "identity": identityJSON, "approvedViewerCount": .int(approved.count), "host": hostJSON,
            "approvals": ["revision": .int(Int(revision)),
                          "appliedRevision": FleetJSON(appliedRevision.map { Int($0) })],
            "hints": hintCodes(hints),
        ])
    }

    private static func statusHints(live: HostFleetFiles.Status?, permissions: Permissions,
                                    identity: Result<FleetIdentity, FleetIdentity.Failure>,
                                    approvedCount: Int) -> [RedactedDiagnostics.Hint] {
        var hints: [RedactedDiagnostics.Hint] = []
        if FleetConsole.isOtherUser { hints.append(.noConsoleUser) }
        if case .failure(let failure) = identity, let hint = failure.hint { hints.append(hint) }
        if live == nil { hints.append(.hostNotRunning) }
        if permissions.fromHost, !permissions.screenRecording { hints.append(.grantScreenRecording) }
        if permissions.fromHost, !permissions.accessibility { hints.append(.grantAccessibility) }
        if approvedCount == 0 { hints.append(.noApprovedViewers) }
        if let live, ["connecting", "unavailable"].contains(live.relay.state) { hints.append(.relayOffline) }
        if live?.session.routeClass == .relay { hints.append(.relayedPath) }
        return hints
    }

    private struct Display {
        var width: Int
        var height: Int
        var main: Bool
    }

    /// The online displays' pixel sizes (`CGGetOnlineDisplayList`).
    private static func onlineDisplays() -> [Display] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { id in
            let mode = CGDisplayCopyDisplayMode(id)
            return Display(width: mode?.pixelWidth ?? CGDisplayPixelsWide(id),
                           height: mode?.pixelHeight ?? CGDisplayPixelsHigh(id), main: CGDisplayIsMain(id) != 0)
        }
    }

    // MARK: diag

    private static func diag() -> FleetResult {
        let live = HostFleetFiles.liveStatus()
        let permissions = Permissions(live: live)
        let identity = FleetIdentity.check(name: "identity")
        let approvedCount = approvedViewers().count
        // Without a running Host its grants are unknown: this process's reading (from SSH) isn't Darko Host's.
        let host = live?.host ?? RedactedDiagnostics.Host(
            listening: false, inSession: false, sessionsSinceLaunch: 0, approvedViewerCount: approvedCount,
            captureKind: .none, relayOnline: false, relayAllowedCount: 0, relayLiveSessions: 0,
            screenRecording: nil, accessibility: nil)
        let diagnostics = RedactedDiagnostics(
            app: .host, build: buildStamp, localKey: (try? identity.get())?.keyString, session: live?.session ?? .idle,
            host: host,
            hints: statusHints(live: live, permissions: permissions, identity: identity, approvedCount: approvedCount))
        return FleetResult(text: diagnostics.formattedText(),
                           json: ["diagnostics": (try? FleetJSON(encoding: diagnostics)) ?? .null])
    }

    // MARK: identity

    private static func identity() -> FleetResult {
        switch FleetIdentity.check(name: "identity") {
        case .success(let id):
            return FleetResult(text: "\(id.keyString)\nfingerprint: \(id.fingerprint)\nstorage: \(id.storage.rawValue)",
                               json: ["key": .string(id.keyString), "fingerprint": .string(id.fingerprint),
                                      "storage": .string(id.storage.rawValue), "signatureVerified": true])
        case .failure(let failure):
            return .failure(.preflightFailed, code: failure.code, failure.message,
                            json: ["hints": hintCodes(failure.hint.map { [$0] } ?? [])])
        }
    }

    // MARK: approvals

    /// `approved_viewers` as it is on disk now (read under its lock).
    private static func approvedViewers() -> AuthorizedViewers {
        let viewers = AuthorizedViewers(url: HostFleetFiles.approvedViewersURL)
        _ = try? viewers.reloadFromDisk() // a read; an edit re-reads under the lock and throws on its own
        return viewers
    }

    private static func displayName(_ entry: AuthorizedViewers.Entry) -> String {
        [entry.name, entry.label, entry.device].first { !$0.isEmpty } ?? ""
    }

    private static func listApprovals() -> FleetResult {
        let entries = approvedViewers().all
        let lines = entries.map { e in
            "\(FleetKey.full(e.fingerprint))  \(e.viewOnly ? "view only" : "control")  \(e.kind.rawValue)"
                + (displayName(e).isEmpty ? "" : "  “\(displayName(e))”")
        }
        let text = entries.isEmpty ? "No approved viewers." : lines.joined(separator: "\n")
        return FleetResult(text: text, json: ["viewers": .array(entries.map { e in
            ["key": .string(FleetKey.full(e.fingerprint)), "fingerprint": .string(e.fingerprint),
             "name": .string(displayName(e)), "kind": .string(e.kind.rawValue), "viewOnly": .bool(e.viewOnly),
             "approvedAt": FleetJSON(e.approvedAt), "lastSeenAt": FleetJSON(e.lastSeenAt)]
        })])
    }

    private enum Change {
        case add(name: String?, viewOnly: Bool)
        case revoke

        var verb: String {
            switch self {
            case .add: "approvals.add"
            case .revoke: "approvals.revoke"
            }
        }
    }

    private static func change(_ change: Change, key: String, args: FleetArguments) async -> FleetResult {
        guard let fp = FleetKey.fingerprint(key) else {
            return .failure(.usage, code: "invalid_key", "“\(key)” isn't a ga1… key string or 64 hex digits.")
        }
        let viewers = approvedViewers()
        let existing = viewers.all.first { $0.fingerprint == fp }
        let short = FleetKey.short(fp)
        var json: [String: FleetJSON] = ["action": .string(change.verb), "key": .string(FleetKey.full(fp))]

        // What would change (nothing: done, whatever --yes says).
        let plan: String
        switch change {
        case let .add(name, viewOnly):
            if let existing, existing.viewOnly == viewOnly, name == nil || name == existing.name {
                json["changed"] = false
                return FleetResult(text: "\(short) is already approved (\(viewOnly ? "view only" : "control")).",
                                   json: json)
            }
            plan = "\(existing == nil ? "Approve" : "Update") \(short) for \(viewOnly ? "view only" : "control")"
                + (name.map { " as “\($0)”" } ?? "")
        case .revoke:
            guard let existing else {
                json["changed"] = false
                return FleetResult(text: "\(short) isn't approved: nothing to revoke.", json: json)
            }
            plan = "Revoke \(short)" + (displayName(existing).isEmpty ? "" : " (“\(displayName(existing))”)")
                + ": a connected session with it ends and the relay drops it"
        }
        json["plan"] = .string(plan)
        guard args.confirmed else {
            json["dryRun"] = true
            return FleetResult(.needsConfirmation, text: "Would: \(plan).\nRun again with --yes to apply.", json: json)
        }

        let revision: Int64
        do {
            switch change {
            case let .add(name, viewOnly):
                try viewers.add(fp, viewOnly: viewOnly)
                if let name { try viewers.rename(fp, to: name) }
            case .revoke:
                try viewers.remove(fp)
            }
            revision = try HostFleetFiles.bumpRevision()
        } catch {
            return .failure(.error, code: "write_failed",
                            "approved_viewers wasn't changed: \(error.localizedDescription)", json: json)
        }
        json["changed"] = true
        json["revision"] = .int(Int(revision))

        // The running Host takes it (and confirms), or takes it at its next launch.
        let result: FleetResult
        let status: String
        if let live = HostFleetFiles.liveStatus() {
            if let applied = await waitForApplied(revision, pid: live.pid) {
                status = "applied"
                json["sessionsClosed"] = .int(applied.sessionsClosed)
                json["relayStatus"] = .string(applied.relayStatus.rawValue)
                result = FleetResult(text: "Done: \(plan).\nThe running Host applied it: \(applied.sessionsClosed) "
                                         + "session(s) closed · relay \(applied.relayStatus.rawValue).", json: json)
            } else if !FleetFiles.isAlive(pid: live.pid) {
                status = "host_not_running"
                result = FleetResult(text: "Done: \(plan).\nThe Host quit meanwhile: it applies the list at launch.",
                                     json: json)
            } else {
                status = "unconfirmed"
                result = .failure(.busy, code: "unconfirmed",
                                  "Saved, but the running Host didn't confirm within 5 s (pid \(live.pid)).",
                                  json: json)
            }
        } else {
            status = "host_not_running"
            result = FleetResult(text: "Done: \(plan).\nDarko Host isn't running: it applies the list at launch.",
                                 json: json)
        }
        audit(change.verb, ["key": FleetKey.full(fp), "rev": "\(revision)", "result": status])
        var final = result
        final.json["status"] = .string(status)
        return final
    }

    /// Polls `approvals.applied` until it covers `revision`, the Host quits, or `applyTimeout` passes.
    private static func waitForApplied(_ revision: Int64, pid: Int32) async -> HostFleetFiles.Applied? {
        let clock = ContinuousClock()
        let deadline = clock.now + applyTimeout
        while clock.now < deadline {
            if let applied = FleetFiles.readJSON(HostFleetFiles.Applied.self, from: HostFleetFiles.appliedURL),
               applied.revision >= revision, applied.pid == pid {
                return applied
            }
            guard FleetFiles.isAlive(pid: pid) else { return nil }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    // MARK: Shared

    private static var buildStamp: String {
        RedactedDiagnostics.sanitizedBuild(version: BuildInfo.version, build: BuildInfo.build, commit: BuildInfo.commit)
    }

    private static func hintLines(_ hints: [RedactedDiagnostics.Hint]) -> [String] {
        hints.isEmpty ? [] : ["Hints:"] + hints.map { "- \($0.text)" }
    }

    private static func hintCodes(_ hints: [RedactedDiagnostics.Hint]) -> FleetJSON {
        .array(hints.map { .string($0.rawValue) })
    }

    private static func audit(_ action: String, _ fields: KeyValuePairs<String, String>) {
        let line = FleetFiles.auditLine(action, fields: fields, actor: FleetCLIRunner.auditActor)
        try? FleetFiles.appendLine(line, to: HostFleetFiles.auditURL)
    }
}
