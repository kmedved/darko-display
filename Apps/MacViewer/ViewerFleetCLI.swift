// Darko Viewer's fleet command line (DEC-05 / DEC-06): `Darko Viewer --fleet <verb>`. The Viewer is sandboxed, so
// scripts/darko-fleet starts it with `open -W -n -g -j … --args --fleet --emit-exit-trailer …` in the logged-in
// session (its keychain and iCloud); `--emit-exit-trailer` carries the exit code `open -W` drops. It runs before AppKit
// or any window (`handleViewerCLI`), never makes a key, and never kills or force-quits the running Viewer:
//
// - Reads (`status`, `diag`, `hosts list`, `pins list`) read the files as they are; nothing syncs or hands over.
// - Directory changes (`hosts enroll|remove|sync`) take `directory.lock` from the running Viewer through its
//   `fleet-handoff` marker (`DirectoryHandoffCoordinator` pauses its sync and takes the lock back after), edit a fresh
//   `CloudHostDirectory` (or `LocalHostDirectory`; `hosts enroll` fetches iCloud's changes into it before it checks
//   for a conflict), flush it to iCloud, and let go. `viewer_busy` (30) when the
//   Viewer doesn't hand over within 10 s.
// - Pins (`known_host_keys`) change under their `FileStoreLock`; the running Viewer reloads them when the file changes.
//
// A change is only described (exit 10) until `--yes`. Exit codes: `FleetExit`.

import CloudKit
import DarkoCore
import DarkoSync
import DuoDerived
import Foundation
import GlassActTransport

/// The fleet files in the Viewer's container (`Darko Display` in its Application Support).
enum ViewerFleetFiles {
    static let statusName = "viewer-status.json"
    static let auditName = "fleet-audit.log"

    static var folder: URL { AppPaths.dataDirectory }
    static var statusURL: URL { folder.appending(path: statusName) }
    static var auditURL: URL { folder.appending(path: auditName) }
    static var knownHostsURL: URL { folder.appending(path: IdentityFiles.knownHosts) }

    /// `viewer-status.json`: what the running Viewer is doing, as allowlisted diagnostics.
    struct Status: Codable, Sendable {
        var pid: Int32
        var updatedAt: Date
        var build: String
        var session: RedactedDiagnostics.Session
        var directory: RedactedDiagnostics.Directory
    }

    /// The running Viewer's status: nil when there's none, or its process is gone.
    static func liveStatus() -> Status? {
        guard let status = FleetFiles.readJSON(Status.self, from: statusURL), status.pid != getpid(),
              FleetFiles.isAlive(pid: status.pid) else { return nil }
        return status
    }

    static var buildStamp: String {
        RedactedDiagnostics.sanitizedBuild(version: BuildInfo.version, build: BuildInfo.build, commit: BuildInfo.commit)
    }
}

@MainActor
enum ViewerFleetCLI {
    static let usage = FleetCLIRunner.usageText(tool: "Darko Viewer", verbs: [
        "doctor                     Is this Mac ready: console user, iCloud, key (test signature), directory lock",
        "status                     Saved Macs, pins, sync state and the running Viewer (reads only)",
        "diag                       Diagnostics for AI: allowlisted, no addresses, names or keys",
        "identity                   This Viewer's key (ga1…), its 64-hex ID and where it's kept (never makes one)",
        "hosts list [--include-removed]",
        "hosts enroll --name <name> --fingerprint <key> --address <host[:port]> [--address …]",
        "             [--expect-old-key <key>] [--yes]",
        "hosts remove <key-or-name> [--yes]",
        "hosts sync                 Send and fetch the saved Macs now (iCloud builds)",
        "pins list                  This Mac's pinned Host keys",
        "pins forget <host:port-or-key> [--yes]",
        "",
        "<key> is a ga1… key string or 64 hex digits; the port defaults to 4433. Changes need --yes.",
        "Exit: 0 ok · 1 error · 2 usage · 10 needs --yes · 20 not ready · 30 busy · 40 key mismatch",
    ])

    static let handoffTimeout: Duration = .seconds(10)
    static let flushTimeout: Duration = .seconds(15)
    /// `hosts enroll`'s fetch before it checks for a conflict (`CloudHostDirectory.fetchForCLI`).
    static let fetchTimeout: Duration = .seconds(10)
    /// The iCloud account check before anything is taken or written.
    static let accountTimeout: Duration = .seconds(5)

    static func run(_ args: [String]) -> Int32 {
        FleetCLIRunner.run(args, valueOptions: ["name", "fingerprint", "address", "expect-old-key"],
                           flags: ["include-removed"], usage: usage) { await dispatch($0) }
    }

    static func dispatch(_ args: FleetArguments) async -> FleetResult {
        let p = args.positionals
        do {
            switch p.prefix(2).joined(separator: " ") {
            case "doctor" where p.count == 1:
                try args.requireOnly([])
                return await doctor()
            case "status" where p.count == 1:
                try args.requireOnly([])
                return try status()
            case "diag" where p.count == 1:
                try args.requireOnly([])
                return try diag()
            case "identity" where p.count == 1:
                try args.requireOnly([])
                return identity()
            case "hosts list" where p.count == 2:
                try args.requireOnly(["include-removed"])
                return try listHosts(includeRemoved: args.flags.contains("include-removed"))
            case "hosts enroll" where p.count == 2:
                try args.requireOnly(["name", "fingerprint", "address", "expect-old-key"])
                return await enroll(args)
            case "hosts remove" where p.count == 3:
                try args.requireOnly([])
                return await remove(p[2], args: args)
            case "hosts sync" where p.count == 2:
                try args.requireOnly([])
                return await sync(dryRun: args.dryRun)
            case "pins list" where p.count == 2:
                try args.requireOnly([])
                return listPins()
            case "pins forget" where p.count == 3:
                try args.requireOnly([])
                return forgetPins(p[2], args: args)
            default:
                return .failure(.usage, code: "usage", "Unknown verb “\(p.joined(separator: " "))”.\n\n\(usage)")
            }
        } catch let error as FleetUsageError {
            return .failure(.usage, code: "usage", "\(error.message)\n\n\(usage)")
        } catch {
            return .failure(.error, code: "unreadable", "The saved Macs can't be read: \(error.localizedDescription)")
        }
    }

    // MARK: doctor

    private static func doctor() async -> FleetResult {
        var checks: [(name: String, state: String, detail: String, code: String?)] = []
        var hints: [RedactedDiagnostics.Hint] = []
        let console = FleetConsole.check
        checks.append(("console user", console.state, console.detail, console.code))
        if FleetConsole.isOtherUser { hints.append(.noConsoleUser) }
        switch await iCloudAccount() {
        case .notInThisBuild:
            checks.append(("icloud", "ok", "this build keeps saved Macs on this Mac (no iCloud)", nil))
        case .available:
            checks.append(("icloud", "ok", "signed in; saved Macs sync", nil))
        case .signedOut:
            checks.append(("icloud", "fail", "not signed in to iCloud", "icloud_signed_out"))
            hints.append(.signInToICloud)
        case .unavailable(let why):
            checks.append(("icloud", "fail", why, "icloud_unavailable"))
            hints.append(.iCloudPaused)
        }
        switch FleetIdentity.check(name: "viewer-identity") {
        case .success(let id):
            checks.append(("identity", "ok", "\(FleetKey.short(id.fingerprint)) in the \(id.storage.rawValue) · "
                + "test signature verified", nil))
        case .failure(let failure):
            checks.append(("identity", "fail", failure.message, failure.code))
            if let hint = failure.hint { hints.append(hint) }
        }
        if let store = try? store() {
            let probe = DirectoryOwnerLock(store: store)
            if (try? probe.tryAcquire()) == true {
                probe.release()
                checks.append(("directory lock", "ok", "free: no Viewer is syncing the saved Macs", nil))
            } else {
                checks.append(("directory lock", "ok", "held by the running Viewer (it hands over on request)", nil))
            }
        }
        if let live = ViewerFleetFiles.liveStatus() {
            checks.append(("viewer", "ok", "running (pid \(live.pid)) · "
                + (live.session.connected ? "connected" : "not connected"), nil))
        } else {
            checks.append(("viewer", "warn", "not running", "viewer_not_running"))
        }
        let failed = checks.contains { $0.state == "fail" }
        let lines = ["Darko Viewer doctor"] + checks.map {
            "  \($0.state.padding(toLength: 5, withPad: " ", startingAt: 0)) \($0.name): \($0.detail)"
        } + hintLines(hints)
        return FleetResult(failed ? .preflightFailed : .ok, text: lines.joined(separator: "\n"), json: [
            "checks": .array(checks.map { ["name": .string($0.name), "state": .string($0.state),
                                           "detail": .string($0.detail), "code": FleetJSON($0.code)] }),
            "hints": hintCodes(hints),
        ])
    }

    // MARK: status, diag, identity

    private static func status() throws -> FleetResult {
        let store = try store()
        let metadata = try DirectorySyncMetadata(store: store)
        let pins = knownHosts().all
        let live = ViewerFleetFiles.liveStatus()
        let directory = live?.directory ?? RedactedDiagnostics.Directory(metadata: metadata, syncStatus: idleSyncStatus)
        let hints = statusHints(live: live, directory: directory)
        var lines = ["Darko Viewer \(ViewerFleetFiles.buildStamp) · \(RedactedDiagnostics.currentOS) · "
                         + RedactedDiagnostics.currentArch,
                     "Saved Macs: \(metadata.hostCount) · \(metadata.tombstoneCount) removed · "
                         + "\(metadata.unsentCount) unsent · zone \(metadata.zoneMade ? "made" : "not made") · "
                         + (metadata.hasSyncState ? "synced before" : "never synced"),
                     "Sync: \(syncsWithICloud ? "iCloud" : "this Mac only") · \(directory.syncStatus.rawValue)",
                     "Pinned Host keys: \(pins.count)"]
        var viewerJSON: FleetJSON = ["running": false, "reason": "viewer_not_running"]
        if let live {
            let s = live.session
            lines.append("Viewer: running (pid \(live.pid)) · "
                + (s.connected ? "connected · route \(s.routeClass.rawValue)" : "not connected"))
            viewerJSON = ["running": true, "pid": .int(Int(live.pid)), "updatedAt": FleetJSON(live.updatedAt),
                          "session": (try? FleetJSON(encoding: s)) ?? .null]
        } else {
            lines.append("Viewer: not running")
        }
        lines += hintLines(hints)
        return FleetResult(text: lines.joined(separator: "\n"), json: [
            "build": .string(ViewerFleetFiles.buildStamp), "os": .string(RedactedDiagnostics.currentOS),
            "directory": ["hostCount": .int(metadata.hostCount), "tombstoneCount": .int(metadata.tombstoneCount),
                          "unsentCount": .int(metadata.unsentCount), "zoneMade": .bool(metadata.zoneMade),
                          "hasSyncState": .bool(metadata.hasSyncState), "icloud": .bool(syncsWithICloud),
                          "syncStatus": .string(directory.syncStatus.rawValue)],
            "pinCount": .int(pins.count), "viewer": viewerJSON, "hints": hintCodes(hints),
        ])
    }

    private static func diag() throws -> FleetResult {
        let live = ViewerFleetFiles.liveStatus()
        let directory = try live?.directory
            ?? RedactedDiagnostics.Directory(metadata: DirectorySyncMetadata(store: store()),
                                             syncStatus: idleSyncStatus)
        let diagnostics = RedactedDiagnostics(
            app: .macViewer, build: ViewerFleetFiles.buildStamp,
            localKey: (try? FleetIdentity.check(name: "viewer-identity").get())?.keyString,
            session: live?.session ?? .idle, directory: directory, hints: statusHints(live: live, directory: directory))
        return FleetResult(text: diagnostics.formattedText(),
                           json: ["diagnostics": (try? FleetJSON(encoding: diagnostics)) ?? .null])
    }

    private static func statusHints(live: ViewerFleetFiles.Status?,
                                    directory: RedactedDiagnostics.Directory) -> [RedactedDiagnostics.Hint] {
        var hints: [RedactedDiagnostics.Hint] = []
        if FleetConsole.isOtherUser { hints.append(.noConsoleUser) }
        if live == nil { hints.append(.viewerNotRunning) }
        hints += directory.hints
        if let s = live?.session, s.connected {
            if s.routeClass == .relay { hints.append(.relayedPath) }
            if (s.rttMs ?? 0) > 100 { hints.append(.slowLink) }
            if (s.inputLease?.totalDropped ?? 0) > 0 { hints.append(.inputLeaseDrops) }
        }
        return hints
    }

    private static func identity() -> FleetResult {
        switch FleetIdentity.check(name: "viewer-identity") {
        case .success(let id):
            return FleetResult(text: "\(id.keyString)\nfingerprint: \(id.fingerprint)\nstorage: \(id.storage.rawValue)",
                               json: ["key": .string(id.keyString), "fingerprint": .string(id.fingerprint),
                                      "storage": .string(id.storage.rawValue), "signatureVerified": true])
        case .failure(let failure):
            return .failure(.preflightFailed, code: failure.code, failure.message,
                            json: ["hints": hintCodes(failure.hint.map { [$0] } ?? [])])
        }
    }

    // MARK: hosts

    private static func listHosts(includeRemoved: Bool) throws -> FleetResult {
        let records = HostDirectorySnapshot(records: try store().load().records)
        let shown = includeRemoved ? records.all : records.visible
        let text = shown.isEmpty ? "No saved Macs." : shown.map { r in
            "\(r.name)  \(FleetKey.short(r.fp))\(r.removed ? "  (removed)" : "")\n"
                + r.addrs.map { "    \(display($0)) (\($0.kind.rawValue))" }.joined(separator: "\n")
        }.joined(separator: "\n")
        return FleetResult(text: text, json: ["hosts": .array(shown.map(json))])
    }

    private static func json(_ r: HostRecordV1) -> FleetJSON {
        ["name": .string(r.name), "key": .string(FleetKey.full(r.fp)), "fingerprint": .string(r.fp),
         "removed": .bool(r.removed), "editedAt": FleetJSON(r.editedAt),
         "addresses": .array(r.addrs.map { ["host": .string($0.host), "port": .int(Int($0.port)),
                                            "kind": .string($0.kind.rawValue)] }),
         "curtainOnConnect": FleetJSON(r.curtainOnConnect), "relayEnabled": FleetJSON(r.relay?.enabled)]
    }

    private static func enroll(_ args: FleetArguments) async -> FleetResult {
        guard let name = args.value("name")?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            return .failure(.usage, code: "usage", "--name is required.\n\n\(usage)")
        }
        guard let given = args.value("fingerprint") else {
            return .failure(.usage, code: "usage", "--fingerprint is required.\n\n\(usage)")
        }
        guard let fp = FleetKey.fingerprint(given) else {
            return .failure(.usage, code: "invalid_key", "“\(given)” isn't a ga1… key string or 64 hex digits.")
        }
        var addresses: [HostAddress] = []
        for typed in args.values("address") {
            guard let address = HostAddress(fleetInput: typed) else {
                return .failure(.usage, code: "invalid_address", "“\(typed)” isn't host, host:port or [IPv6]:port.")
            }
            if !addresses.contains(where: { $0.endpointKey == address.endpointKey }) { addresses.append(address) }
        }
        guard !addresses.isEmpty else { return .failure(.usage, code: "usage", "--address is required.\n\n\(usage)") }
        var expected: String?
        if let typed = args.value("expect-old-key") {
            guard let old = FleetKey.fingerprint(typed), old != fp else {
                return .failure(.usage, code: "invalid_key",
                                "--expect-old-key must be a valid key other than --fingerprint.")
            }
            expected = old
        }

        let store: HostDirectoryStore
        let plan: FleetEnrollPlan
        do {
            store = try self.store()
            plan = try enrollPlan(fp, name: name, addresses: addresses, expected: expected, store: store)
        } catch {
            return .failure(.error, code: "unreadable", "The saved Macs can't be read: \(error.localizedDescription)")
        }
        var json: [String: FleetJSON] = ["action": "hosts.enroll", "key": .string(FleetKey.full(fp)),
                                         "name": .string(name), "new": .bool(plan.isNew)]
        if plan.refused { return keyMismatch(plan, json: json) }
        let description = describe(plan, name: name)
        json["plan"] = .array(description.map(FleetJSON.string))
        guard args.confirmed else {
            json["dryRun"] = true
            return FleetResult(.needsConfirmation, text: (["Would:"] + description.map { "- \($0)" }
                + ["Run again with --yes to apply."]).joined(separator: "\n"), json: json)
        }
        return await withDirectory(store: store, action: "hosts.enroll", json: json, fetchFirst: true) { backend in
            // Again under the lock, against the file as it is now (with what iCloud had, fetched into it first).
            let fresh = try enrollPlan(fp, name: name, addresses: addresses, expected: expected, store: store)
            if fresh.refused { return .refused(keyMismatch(fresh, json: json)) }
            let now = Date()
            for old in fresh.tombstones {
                try backend.remove(fingerprint: old, at: now)
                // Its saved Mac password belongs to a key nothing is dialed with any more (as the Viewer's own).
                AutoUnlockSetting.turnOff(fingerprint: old, vault: MacPasswordVault.shared)
            }
            try backend.save(fresh.record)
            let pins = knownHosts()
            for address in fresh.repins {
                try pins.remember(host: address.host, port: address.port, fingerprint: fp)
            }
            for address in fresh.seeds { _ = try pins.seed(host: address.host, port: address.port, fingerprint: fp) }
            return .applied(describe(fresh, name: name),
                            [("key", FleetKey.full(fp)), ("name", "\"\(name)\""),
                             ("rotatedFrom", fresh.tombstones.map(FleetKey.full).joined(separator: ","))])
        }
    }

    private static func enrollPlan(_ fp: String, name: String, addresses: [HostAddress], expected: String?,
                                   store: HostDirectoryStore) throws -> FleetEnrollPlan {
        let pins = knownHosts()
        return FleetEnrollPlan(fingerprint: fp, name: name, addresses: addresses, expectOldKey: expected,
                               records: try store.load().records, pins: { address in
            switch pins.pin(host: address.host, port: address.port) {
            case .none: []
            case .key(let key): [key]
            case .conflicting(let keys): keys
            }
        }, now: Date())
    }

    private static func describe(_ plan: FleetEnrollPlan, name: String) -> [String] {
        var lines = ["\(plan.isNew ? "Save" : "Update") “\(name)” under \(FleetKey.short(plan.record.fp)) at "
            + plan.record.addrs.map(display).joined(separator: ", ")]
        lines += plan.tombstones.map { "Remove the saved Mac under the old key \(FleetKey.short($0))" }
        lines += plan.repins.map { "Pin \(display($0)) to the new key (it was the old key)" }
        lines += plan.seeds.map { "Pin \(display($0)) to \(FleetKey.short(plan.record.fp))" }
        if plan.expectedOldKeyFound == false { lines.append("Note: the expected old key isn't saved or pinned here") }
        return lines
    }

    private static func keyMismatch(_ plan: FleetEnrollPlan, json: [String: FleetJSON]) -> FleetResult {
        let lines = plan.conflicts.map { c -> String in
            let what = switch c.basis {
            case .directoryAddress: "the saved Macs list \(c.subject) under"
            case .pinnedAddress: "this Mac pins \(c.subject) to"
            case .name: "another saved Mac named “\(c.subject)” has"
            }
            return "\(what) \(FleetKey.short(c.oldFingerprint))"
        }
        var json = json
        json["conflicts"] = .array(plan.conflicts.map {
            ["basis": .string($0.basis.rawValue), "subject": .string($0.subject),
             "oldKey": .string(FleetKey.full($0.oldFingerprint))]
        })
        return .failure(.conflict, code: "key_mismatch", "Another key is saved for this Mac: "
            + lines.joined(separator: "; ") + ". If the Mac's key really changed, pass --expect-old-key <old key>.",
            json: json)
    }

    private static func remove(_ query: String, args: FleetArguments) async -> FleetResult {
        let store: HostDirectoryStore
        let match: FleetHostMatch
        do {
            store = try self.store()
            match = FleetHostMatch.resolve(query, fingerprint: FleetKey.fingerprint(query),
                                           in: try store.load().records)
        } catch {
            return .failure(.error, code: "unreadable", "The saved Macs can't be read: \(error.localizedDescription)")
        }
        let record: HostRecordV1
        switch match {
        case .found(let found): record = found
        case .none: return .failure(.error, code: "not_found", "No saved Mac matches “\(query)”.")
        case .ambiguous(let all):
            return .failure(.error, code: "ambiguous", "\(all.count) saved Macs are named “\(query)”: give a key "
                + "instead (" + all.map { FleetKey.short($0.fp) }.joined(separator: ", ") + ").")
        }
        let plan = ["Remove “\(record.name)” (\(FleetKey.short(record.fp))) from the saved Macs on every device",
                    "Forget this Mac's pins for its addresses that hold that key"]
        var json: [String: FleetJSON] = ["action": "hosts.remove", "key": .string(FleetKey.full(record.fp)),
                                         "name": .string(record.name), "plan": .array(plan.map(FleetJSON.string))]
        guard args.confirmed else {
            json["dryRun"] = true
            return FleetResult(.needsConfirmation, text: (["Would:"] + plan.map { "- \($0)" }
                + ["Run again with --yes to apply."]).joined(separator: "\n"), json: json)
        }
        return await withDirectory(store: store, action: "hosts.remove", json: json) { backend in
            guard let current = backend.record(fingerprint: record.fp) else {
                AutoUnlockSetting.turnOff(fingerprint: record.fp, vault: MacPasswordVault.shared)
                return .applied(["It was already removed"], [("key", FleetKey.full(record.fp)), ("result", "gone")])
            }
            try backend.remove(fingerprint: current.fp, at: Date())
            // This Mac's saved password goes with it, as with the Viewer's Remove (never synced).
            AutoUnlockSetting.turnOff(fingerprint: current.fp, vault: MacPasswordVault.shared)
            let pins = knownHosts()
            var forgotten = 0
            for address in current.addrs where pins.fingerprint(host: address.host, port: address.port) == current.fp {
                try pins.forget(host: address.host, port: address.port)
                forgotten += 1
            }
            return .applied(plan + ["\(forgotten) pin(s) forgotten"],
                            [("key", FleetKey.full(current.fp)), ("name", "\"\(current.name)\""),
                             ("pins", "\(forgotten)")])
        }
    }

    /// Needs no `--yes` (it sends only what this Mac already saved); `--dry-run` still only describes it.
    private static func sync(dryRun: Bool) async -> FleetResult {
        let store: HostDirectoryStore
        let unsent: Int
        do {
            store = try self.store()
            unsent = try DirectorySyncMetadata(store: store).unsentCount
        } catch {
            return .failure(.error, code: "unreadable", "The saved Macs can't be read: \(error.localizedDescription)")
        }
        guard !dryRun else {
            return FleetResult(text: "Would: take the saved Macs from the running Viewer, send \(unsent) unsent and "
                                   + "fetch from iCloud, then hand them back.",
                               json: ["action": "hosts.sync", "dryRun": true, "unsent": .int(unsent)])
        }
        return await withDirectory(store: store, action: "hosts.sync", json: ["action": "hosts.sync"]) { _ in
            .applied([], [])
        }
    }

    // MARK: The directory, held

    private enum DirectoryOutcome {
        /// Done: lines for the text, fields for the audit log.
        case applied([String], [(String, String)])
        /// Nothing was written.
        case refused(FleetResult)
    }

    /// Takes `directory.lock` from the running Viewer (`fleet-handoff`), runs `change` on a backend read fresh from
    /// the file, flushes to iCloud, logs, and lets go. iCloud is checked before anything is written. `fetchFirst`:
    /// iCloud's changes are fetched into the file before `change` runs, and nothing is written when they can't be.
    private static func withDirectory(store: HostDirectoryStore, action: String, json: [String: FleetJSON],
                                      fetchFirst: Bool = false,
                                      _ change: @MainActor (any HostDirectoryBackend) throws -> DirectoryOutcome)
        async -> FleetResult {
        var json = json
        switch await iCloudAccount() {
        case .notInThisBuild, .available: break
        case .signedOut:
            return .failure(.preflightFailed, code: "icloud_signed_out", "This Mac isn't signed in to iCloud: nothing "
                + "was changed.", json: json)
        case .unavailable(let why):
            return .failure(.preflightFailed, code: "icloud_unavailable", "\(why) Nothing was changed.", json: json)
        }
        let owner = DirectoryOwnerLock(store: store)
        do {
            try await owner.acquireWithHandoff(timeout: handoffTimeout)
        } catch FleetDirectoryLockError.viewerBusy {
            return .failure(.busy, code: "viewer_busy", "Darko Viewer didn't hand over the saved Macs within 10 s; "
                + "nothing was changed. Try again (the Viewer is never force-quit).", json: json)
        } catch {
            return .failure(.error, code: "lock_failed", "directory.lock: \(error)", json: json)
        }
        defer { owner.release() }

        let backend: any HostDirectoryBackend
        do {
            backend = try HostDirectoryModel.makeBackend(store: store)
        } catch {
            return .failure(.error, code: "write_failed",
                            "The saved Macs weren't changed: \(error.localizedDescription)", json: json)
        }
        if fetchFirst, let cloud = backend as? CloudHostDirectory {
            do {
                _ = try await cloud.fetchForCLI(timeout: fetchTimeout)
            } catch {
                // A stale copy here must not be checked against, then sent over another Mac's newer record.
                let timedOut = (error as? CLISyncError) == .timedOut
                var json = json
                json["sync"] = .string(timedOut ? "fetch_timed_out" : "fetch_failed")
                return .failure(timedOut ? .busy : .error, code: timedOut ? "sync_timed_out" : "sync_failed",
                                "iCloud's saved Macs couldn't be fetched first (\(error)); nothing was changed. "
                                + "Try again.", json: json)
            }
        }
        let outcome: DirectoryOutcome
        do {
            outcome = try change(backend)
        } catch {
            return .failure(.error, code: "write_failed",
                            "The saved Macs weren't changed: \(error.localizedDescription)", json: json)
        }
        guard case let .applied(lines, fields) = outcome else {
            if case let .refused(result) = outcome { return result }
            return .failure(.error, code: "write_failed", "Nothing was changed.", json: json)
        }

        var text = lines.isEmpty ? [] : ["Done:"] + lines.map { "- \($0)" }
        var exit = FleetExit.ok
        var syncResult = "local"
        if let cloud = backend as? CloudHostDirectory {
            do {
                let flushed = try await cloud.flushForCLI(timeout: flushTimeout)
                json["hostCount"] = .int(flushed.hostCount)
                json["unsent"] = .int(flushed.unsent.count)
                json["zoneMade"] = .bool(flushed.zoneMade)
                text.append("iCloud: \(flushed.hostCount) saved Macs · \(flushed.unsent.count) unsent")
                if flushed.isComplete {
                    syncResult = "synced"
                } else {
                    exit = .error
                    syncResult = "incomplete"
                    json["error"] = "sync_incomplete"
                    text.append("sync_incomplete: saved on this Mac, not all in iCloud yet"
                        + (flushed.failure.map { " (\($0))" } ?? "") + "; the Viewer sends the rest.")
                }
            } catch let error as CLISyncError {
                (exit, syncResult) = (error == .timedOut ? .busy : .error, "\(error)")
                json["error"] = .string(error == .timedOut ? "sync_timed_out" : "sync_failed")
                text.append("Saved on this Mac, but iCloud didn't finish (\(error)); the Viewer sends it later.")
            } catch {
                (exit, syncResult) = (.error, "failed")
                json["error"] = "sync_failed"
                text.append("Saved on this Mac, but iCloud failed: \(error.localizedDescription)")
            }
        } else {
            json["hostCount"] = .int(backend.hosts.count)
            text.append("Saved on this Mac (\(backend.hosts.count) saved Macs; this build doesn't use iCloud).")
        }
        json["sync"] = .string(syncResult)
        audit(action, fields + [("sync", syncResult)])
        return FleetResult(exit, text: text.joined(separator: "\n"), json: json)
    }

    // MARK: pins

    private static func listPins() -> FleetResult {
        let pins = knownHosts().all
        let text = pins.isEmpty ? "No pinned Host keys." : pins.map { "\($0.key)  \(FleetKey.full($0.fingerprint))" }
            .joined(separator: "\n")
        return FleetResult(text: text, json: ["pins": .array(pins.map {
            ["address": .string($0.key), "key": .string(FleetKey.full($0.fingerprint)),
             "fingerprint": .string($0.fingerprint)]
        })])
    }

    private static func forgetPins(_ target: String, args: FleetArguments) -> FleetResult {
        let pins = knownHosts()
        let matching: [(key: String, fingerprint: String)]
        if let fp = FleetKey.fingerprint(target) {
            matching = pins.all.filter { $0.fingerprint == fp }
        } else if let address = HostAddress(fleetInput: target) {
            let canonical = KnownHosts.key(host: address.host, port: address.port)
            matching = pins.all.filter { stored in
                guard let colon = stored.key.lastIndex(of: ":"),
                      let port = UInt16(stored.key[stored.key.index(after: colon)...]) else { return false }
                return KnownHosts.key(host: String(stored.key[..<colon]), port: port) == canonical
            }
        } else {
            return .failure(.usage, code: "usage", "“\(target)” isn't host:port or a key.")
        }
        var json: [String: FleetJSON] = ["action": "pins.forget", "pins": .array(matching.map {
            ["address": .string($0.key), "key": .string(FleetKey.full($0.fingerprint))]
        })]
        guard !matching.isEmpty else {
            json["changed"] = false
            return FleetResult(text: "No pin matches “\(target)”.", json: json)
        }
        let plan = matching.map { "Forget \($0.key) → \(FleetKey.short($0.fingerprint))" }
        guard args.confirmed else {
            json["dryRun"] = true
            return FleetResult(.needsConfirmation, text: (["Would:"] + plan.map { "- \($0)" }
                + ["Run again with --yes to apply."]).joined(separator: "\n"), json: json)
        }
        do {
            for pin in matching { try pins.forget(key: pin.key) }
        } catch {
            return .failure(.error, code: "write_failed", "known_host_keys: \(error.localizedDescription)", json: json)
        }
        json["changed"] = true
        audit("pins.forget", matching.map { ("pin", "\($0.key)=\(FleetKey.full($0.fingerprint))") })
        return FleetResult(text: (["Done:"] + plan.map { "- \($0)" }).joined(separator: "\n"), json: json)
    }

    // MARK: Shared

    private static func store() throws -> HostDirectoryStore {
        HostDirectoryStore(url: try HostDirectoryStore.defaultURL())
    }

    /// `known_host_keys` as it is on disk now (read under its lock).
    private static func knownHosts() -> KnownHosts {
        let pins = KnownHosts(url: ViewerFleetFiles.knownHostsURL)
        pins.reloadFromDisk()
        return pins
    }

    /// "studio.local:4433", "[fd7a::1]:4433".
    private static func display(_ address: HostAddress) -> String {
        address.host.contains(":") ? "[\(address.host)]:\(address.port)" : "\(address.host):\(address.port)"
    }

    private enum ICloudAccount {
        case notInThisBuild, available, signedOut
        case unavailable(String)
    }

    /// This build syncs saved Macs through iCloud (`DARKO_CLOUDKIT` and the container entitlement).
    private static var syncsWithICloud: Bool {
        #if DARKO_CLOUDKIT
        HostDirectoryModel.iCloudContainer() != nil
        #else
        false
        #endif
    }

    /// The sync state when no Viewer is running to say.
    private static var idleSyncStatus: RedactedDiagnostics.SyncStatus { syncsWithICloud ? .off : .local }

    private static func iCloudAccount() async -> ICloudAccount {
        #if DARKO_CLOUDKIT
        guard let container = HostDirectoryModel.iCloudContainer() else { return .notInThisBuild }
        do {
            switch try await CloudHostDirectory.accountStatus(of: CKContainer(identifier: container),
                                                              timeout: accountTimeout) {
            case .available: return .available
            case .noAccount: return .signedOut
            case .restricted: return .unavailable("iCloud is restricted on this Mac.")
            case .temporarilyUnavailable: return .unavailable("iCloud is temporarily unavailable.")
            case .couldNotDetermine: return .unavailable("iCloud didn't answer.")
            @unknown default: return .unavailable("iCloud didn't answer.")
            }
        } catch CLISyncError.timedOut {
            return .unavailable("iCloud didn't answer within 5 s.")
        } catch {
            return .unavailable("iCloud: \(error.localizedDescription)")
        }
        #else
        return .notInThisBuild
        #endif
    }

    private static func hintLines(_ hints: [RedactedDiagnostics.Hint]) -> [String] {
        hints.isEmpty ? [] : ["Hints:"] + hints.map { "- \($0.text)" }
    }

    private static func hintCodes(_ hints: [RedactedDiagnostics.Hint]) -> FleetJSON {
        .array(hints.map { .string($0.rawValue) })
    }

    private static func audit(_ action: String, _ fields: [(String, String)]) {
        let line = ([FleetFiles.auditLine(action, actor: FleetCLIRunner.auditActor)] + fields.map { "\($0.0)=\($0.1)" })
            .joined(separator: " ")
        try? FleetFiles.appendLine(line, to: ViewerFleetFiles.auditURL)
    }
}
