import DarkoCore
import Foundation
import os
import Testing

/// The fleet command line's shared parts. Exit codes are a contract with scripts/darko-fleet and
/// agents; arguments parse strictly; JSON always carries `exitCode`; status files are 0600 and replaced whole.
@Suite("Fleet command line")
struct FleetCLITests {
    @Test func exitCodesAreStable() {
        #expect(FleetExit.allCases.map(\.rawValue) == [0, 1, 2, 10, 20, 30, 40])
        #expect(FleetTrailer.line(30) == "DARKO_FLEET_EXIT=30\n")
    }

    @Test func parsesVerbsFlagsAndRepeatedOptions() throws {
        let args = try FleetArguments(
            ["hosts", "enroll", "--name", "Studio", "--address=10.0.0.2", "--address", "studio.local:4500", "--yes",
             "--json", "--", "--literal"],
            valueOptions: ["name", "address"])
        #expect(args.positionals == ["hosts", "enroll", "--literal"])
        #expect(args.value("name") == "Studio")
        #expect(args.values("address") == ["10.0.0.2", "studio.local:4500"])
        #expect(args.yes && args.flags.contains("json") && args.confirmed && !args.dryRun)
        #expect(try FleetArguments(["--yes", "--dry-run"]).confirmed == false)
        try args.requireOnly(["name", "address"])
        #expect(throws: FleetUsageError("--address doesn't apply here")) { try args.requireOnly(["name"]) }
    }

    @Test func refusesWhatItDoesNotKnow() {
        #expect(throws: FleetUsageError("Unknown option --force")) { try FleetArguments(["--force"]) }
        #expect(throws: FleetUsageError("--name needs a value")) {
            try FleetArguments(["--name"], valueOptions: ["name"])
        }
        #expect(throws: FleetUsageError("--yes takes no value")) { try FleetArguments(["--yes=no"]) }
    }

    @Test func neverTakesTheNextOptionAsAValue() throws {
        #expect(throws: FleetUsageError("--name needs a value (write --name=--view-only if it starts with --)")) {
            try FleetArguments(["--name", "--view-only", "--yes"], valueOptions: ["name"], flags: ["view-only"])
        }
        #expect(throws: FleetUsageError("--name needs a value (write --name=-- if it starts with --)")) {
            try FleetArguments(["--name", "--"], valueOptions: ["name"])
        }
        let inline = try FleetArguments(["--name=--odd", "--yes"], valueOptions: ["name"])
        #expect(inline.value("name") == "--odd" && inline.yes)
        #expect(try FleetArguments(["--name", "-dash"], valueOptions: ["name"]).value("name") == "-dash")
    }

    @Test func jsonAlwaysCarriesTheExitCode() throws {
        let result = FleetResult.failure(.busy, code: "viewer_busy", "The Viewer kept the directory.",
                                         json: ["waitedSeconds": 10])
        let rendered = result.rendered(json: true)
        let object = try JSONDecoder().decode(FleetJSON.self, from: Data(rendered.utf8))
        #expect(object == ["error": "viewer_busy", "message": "The Viewer kept the directory.", "waitedSeconds": 10,
                           "exitCode": 30, "ok": false])
        #expect(result.goesToStderr(json: false) && !result.goesToStderr(json: true))
        #expect(FleetResult(.needsConfirmation, text: "Would revoke").goesToStderr(json: false) == false)
        #expect(result.rendered(json: false) == "viewer_busy: The Viewer kept the directory.\n")
    }

    @Test func encodesCodableValuesAsJSON() throws {
        struct Sample: Encodable { var when = Date(timeIntervalSince1970: 0); var count = 2; var name: String? }
        #expect(try FleetJSON(encoding: Sample()) == ["when": "1970-01-01T00:00:00Z", "count": 2])
    }

    /// Another process looking while a file is written never finds the one it is written to first open to others.
    @Test func aFileIsNeverWiderThan0600WhileItIsWritten() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "darko-mode-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.path
        let (writing, seen) = (OSAllocatedUnfairLock(initialState: true), OSAllocatedUnfairLock(initialState: Set<mode_t>()))
        let watched = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            while writing.withLock({ $0 }) {
                for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] where name.hasSuffix(".tmp") {
                    var info = stat()
                    guard stat(path + "/" + name, &info) == 0 else { continue }
                    let mode = info.st_mode & 0o777
                    _ = seen.withLock { $0.insert(mode) }
                }
            }
            watched.signal()
        }
        // Until a write was caught at it; none in 400 (a few seconds) fails below.
        var writes = 0
        while writes < 8 || (writes < 400 && seen.withLock { $0.isEmpty }) {
            try FleetFiles.writeAtomically(Data(count: 64 << 20), to: folder.appending(path: "status"))
            writes += 1
        }
        writing.withLock { $0 = false }
        watched.wait()
        #expect(seen.withLock { $0 } == [0o600])
        #expect(try FileManager.default.contentsOfDirectory(atPath: path) == ["status"], "no temporary file is left")
    }

    @Test func statusFilesAre0600AndReplacedWhole() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "darko-fleet-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "host-status.json")
        try FleetFiles.writeJSON(["pid": 42], to: url)
        try FleetFiles.writeJSON(["pid": 43], to: url)
        #expect(FleetFiles.readJSON([String: Int].self, from: url) == ["pid": 43])
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["host-status.json"])
        #expect(FleetFiles.readJSON([String: Int].self, from: folder.appending(path: "missing.json")) == nil)

        let log = folder.appending(path: "fleet-audit.log")
        let line = FleetFiles.auditLine("approvals.revoke", fields: ["key": "ga1abc", "result": "applied"],
                                        actor: "cli pid=1", at: Date(timeIntervalSince1970: 0))
        try FleetFiles.appendLine(line, to: log)
        try FleetFiles.appendLine("second\nline", to: log)
        #expect(try String(contentsOf: log, encoding: .utf8)
            == "1970-01-01T00:00:00Z cli pid=1 approvals.revoke key=ga1abc result=applied\nsecond line\n")
        #expect(try FileManager.default.attributesOfItem(atPath: log.path)[.posixPermissions] as? Int == 0o600)
    }

    @Test func tellsALiveProcessFromAGoneOne() {
        #expect(FleetFiles.isAlive(pid: getpid()))
        #expect(!FleetFiles.isAlive(pid: 0))
        #expect(!FleetFiles.isAlive(pid: Int32.max))
    }
}
