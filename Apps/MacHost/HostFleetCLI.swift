// Darko Host's fleet command line: `Darko Host --fleet <verb>`, run straight from SSH (the Host isn't sandboxed) or
// through scripts/darko-fleet, before AppKit or any listener starts (`handleHostCLI`). Approvals are edited in
// `approved_viewers` under its `FileStoreLock`, then `approvals.rev` is raised and a running Host confirms in
// `approvals.applied` (`HostApprovalsWatcher`). A change is only described (exit 10) until `--yes`.

import CoreGraphics
import DarkoCore
import Foundation
import GlassActTransport

@MainActor
enum HostFleetCLI {
    static let cli = FleetCLI(tool: "Darko Host", verbs: [
        FleetVerb(path: "doctor",
                  help: "Is this Mac ready: console user, key (test signature), permissions, Host") { _ in doctor() },
        FleetVerb(path: "status",
                  help: "Build, displays, permissions, key, approvals, the running Host and its relay") { _ in status() },
        FleetVerb(path: "diag", help: "Diagnostics for AI: allowlisted, no addresses, names or keys") { _ in diag() },
        FleetVerb(path: "identity",
                  help: "This Host's key (ga1…), its 64-hex ID and where it's kept (never makes one)") { _ in
            .identity(name: "identity")
        },
        FleetVerb(path: "approvals list", help: "The approved viewers") { _ in listApprovals() },
        FleetVerb(path: "approvals add", operands: 1, options: ["name"], flags: ["view-only"],
                  syntax: "<key> [--name <name>] [--view-only] [--yes]") { args in
            await change(.add(name: args.value("name"), viewOnly: args.flags.contains("view-only")), args)
        },
        FleetVerb(path: "approvals revoke", operands: 1, syntax: "<key> [--yes]") { await change(.revoke, $0) },
    ], notes: [
        "<key> is a ga1… key string or 64 hex digits. Changes need --yes; --dry-run only describes them.",
        "Exit: 0 ok · 1 error · 2 usage · 10 needs --yes · 20 not ready · 30 unconfirmed · 40 key mismatch",
    ], reads: "approved_viewers")

    /// How long a change waits for the running Host's `approvals.applied`.
    private static let applyTimeout: Duration = .seconds(5)

    // MARK: doctor

    private static func doctor() -> FleetResult {
        let live = HostFleetFiles.Status.live(at: HostFleetFiles.statusURL)
        let permissions = Permissions(live: live)
        let host = if let live {
            FleetCheck(name: "host", state: .ok, detail: "running (pid \(live.pid)) · "
                + (live.host.listening ? "listening" : "not listening"))
        } else {
            FleetCheck(name: "host", state: .warn, detail: "not running", code: "host_not_running",
                       hint: .hostNotRunning)
        }
        return .doctor("Darko Host doctor", [
            .console, .identity(name: "identity"),
            permissions.check("screen recording", granted: permissions.screenRecording,
                              code: "screen_recording_missing", hint: .grantScreenRecording),
            permissions.check(RedactedDiagnostics.currentControlPermissionPaneName.lowercased(),
                              granted: permissions.accessibility,
                              code: "accessibility_missing", hint: .grantAccessibility),
            host,
        ])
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

        func check(_ name: String, granted: Bool, code: String, hint: RedactedDiagnostics.Hint) -> FleetCheck {
            if granted {
                return FleetCheck(name: name, state: .ok, detail: "granted" + (fromHost ? "" : " (this process)"))
            }
            guard fromHost else {
                return FleetCheck(name: name, state: .warn, detail: "not granted to this process; open Darko Host to "
                    + "read its own grant", code: code)
            }
            return FleetCheck(name: name, state: .fail, detail: "not granted to Darko Host", code: code, hint: hint)
        }
    }

    // MARK: status

    private static func status() -> FleetResult {
        let live = HostFleetFiles.Status.live(at: HostFleetFiles.statusURL)
        let permissions = Permissions(live: live)
        let identity = FleetIdentity.check(name: "identity")
        let approved = approvedViewers().all
        let displays = onlineDisplays()
        let appliedRevision = FleetFiles.readJSON(HostFleetFiles.Applied.self,
                                                  from: HostFleetFiles.appliedURL)?.revision
        let hints = statusHints(live: live, permissions: permissions, identity: identity, approvedCount: approved.count)

        var lines = ["Darko Host \(BuildInfo.fleetStamp) · \(RedactedDiagnostics.currentOS) · "
                         + RedactedDiagnostics.currentArch,
                     "Console: \(FleetConsole.detail)",
                     "Permissions: Screen Recording \(permissions.screenRecording ? "granted" : "missing") · "
                         + "\(RedactedDiagnostics.currentControlPermissionPaneName) \(permissions.accessibility ? "granted" : "missing") "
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
        lines += hints.lines

        return FleetResult(text: lines.joined(separator: "\n"), json: [
            "build": .string(BuildInfo.fleetStamp), "os": .string(RedactedDiagnostics.currentOS),
            "arch": .string(RedactedDiagnostics.currentArch), "consoleUser": .bool(FleetConsole.state == .thisUser),
            "permissions": ["screenRecording": .bool(permissions.screenRecording),
                            "accessibility": .bool(permissions.accessibility), "source": .string(permissions.source)],
            "displays": .array(displays.map {
                ["width": .int($0.width), "height": .int($0.height), "main": .bool($0.main)]
            }),
            "identity": identityJSON, "approvedViewerCount": .int(approved.count), "host": hostJSON,
            "approvals": ["revision": .int(Int(revision)),
                          "appliedRevision": FleetJSON(appliedRevision.map { Int($0) })],
            "hints": hints.codes,
        ])
    }

    private static func statusHints(live: HostFleetFiles.Status?, permissions: Permissions,
                                    identity: Result<FleetIdentity, FleetIdentity.Failure>,
                                    approvedCount: Int) -> [RedactedDiagnostics.Hint] {
        var hints: [RedactedDiagnostics.Hint] = []
        if FleetConsole.state == .otherUser { hints.append(.noConsoleUser) }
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

    /// The online displays' pixel sizes.
    private static func onlineDisplays() -> [Display] {
        onlineDisplayIDs().map { id in
            let mode = CGDisplayCopyDisplayMode(id)
            return Display(width: mode?.pixelWidth ?? CGDisplayPixelsWide(id),
                           height: mode?.pixelHeight ?? CGDisplayPixelsHigh(id), main: CGDisplayIsMain(id) != 0)
        }
    }

    // MARK: diag

    private static func diag() -> FleetResult {
        let live = HostFleetFiles.Status.live(at: HostFleetFiles.statusURL)
        let permissions = Permissions(live: live)
        let identity = FleetIdentity.check(name: "identity")
        let approvedCount = approvedViewers().count
        // Without a running Host its grants are unknown: this process's reading (from SSH) isn't Darko Host's.
        let host = live?.host ?? RedactedDiagnostics.Host(
            listening: false, inSession: false, sessionsSinceLaunch: 0, approvedViewerCount: approvedCount,
            captureKind: .none, relayOnline: false, relayAllowedCount: 0, relayLiveSessions: 0,
            screenRecording: nil, accessibility: nil)
        let diagnostics = RedactedDiagnostics(
            app: .host, build: BuildInfo.fleetStamp, localKey: (try? identity.get())?.keyString,
            session: live?.session ?? .idle, host: host,
            hints: statusHints(live: live, permissions: permissions, identity: identity, approvedCount: approvedCount))
        return FleetResult(text: diagnostics.formattedText(),
                           json: ["diagnostics": (try? FleetJSON(encoding: diagnostics)) ?? .null])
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

    private static func change(_ change: Change, _ args: FleetArguments) async -> FleetResult {
        let key = args.positionals[2]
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
        guard args.confirmed else { return .dryRun(" \(plan).", json: json) }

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
        if let live = HostFleetFiles.Status.live(at: HostFleetFiles.statusURL) {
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
        FleetCLI.audit(change.verb, [("key", FleetKey.full(fp)), ("rev", "\(revision)"), ("result", status)])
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
}
