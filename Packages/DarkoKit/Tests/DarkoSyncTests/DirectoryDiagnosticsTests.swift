import DarkoCore
import DarkoSync
import Foundation
import Testing

/// DEC-05 / DEC-06: the directory in the diagnostics for AI is counts and the sync's state; a local directory takes
/// the fleet command line's edit from the file, so its next save never writes the older records back.
@Suite("Directory diagnostics", .serialized)
@MainActor
struct DirectoryDiagnosticsTests {
    let folder = FileManager.default.temporaryDirectory
        .appending(path: "darko-directory-diagnostics-\(UUID().uuidString)", directoryHint: .isDirectory)
    var store: HostDirectoryStore {
        HostDirectoryStore(url: folder.appending(path: HostDirectoryStore.fileName, directoryHint: .notDirectory))
    }

    @Test func countsAndStateOnly() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(RedactedDiagnostics.Directory(backend: nil) == .init(syncStatus: .off, savedHostCount: 0))
        let local = try LocalHostDirectory(store: store, now: { t0 })
        try local.save(studio())
        let directory = RedactedDiagnostics.Directory(backend: local)
        #expect(directory == .init(syncStatus: .local, savedHostCount: 1))
        #expect(directory.hints.isEmpty)

        var file = HostDirectoryFile()
        file.records = [studio()]
        file.unsent = ["h-1"]
        let fromFile = RedactedDiagnostics.Directory(metadata: DirectorySyncMetadata(file: file), syncStatus: .signedOut)
        #expect(fromFile == .init(syncStatus: .signedOut, savedHostCount: 1, unsentCount: 1))
        #expect(fromFile.hints == [.signInToICloud, .unsentDirectoryChanges])
        #expect(RedactedDiagnostics.SyncStatus(CloudHostDirectory.Status.notNow("iCloud did not answer.")) == .notNow)
    }

    @Test func aLocalDirectoryTakesAnotherProcesssEdit() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let gui = try LocalHostDirectory(store: store, now: { t0 })
        try gui.save(studio())
        // The command line adds a Mac to the file (under its lock) while the GUI's copy is older.
        try store.mutate { $0.records.append(HostRecordV1(fp: fpB, name: "B", editedAt: t0)) }
        var changes = 0
        gui.onChange = { changes += 1 }
        try gui.reloadFromDisk()
        #expect(changes == 1)
        #expect(Set(gui.hosts.map(\.fp)) == [fpA, fpB])
        // The GUI's next save keeps the command line's Mac.
        try gui.save(studio(editedAt: t0.addingTimeInterval(1), name: "Studio 2"))
        #expect(Set(try store.load().records.map(\.fp)) == [fpA, fpB])
    }
}
