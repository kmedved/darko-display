import DarkoCore
import DarkoSync
import Foundation
import Testing

/// DEC-05 / DEC-06: the directory file's writers take `<file>.lock` for each read-modify-write; its owner (the
/// Viewer, or the fleet command line after a handoff) holds `directory.lock`; and a Viewer back from a handoff takes
/// the file as the command line left it, never its own pre-pause copy.
@Suite("Fleet directory locks", .serialized)
struct FleetDirectoryLockTests {
    let folder = FileManager.default.temporaryDirectory
        .appending(path: "darko-fleet-lock-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    var store: HostDirectoryStore {
        HostDirectoryStore(url: folder.appending(path: HostDirectoryStore.fileName, directoryHint: .notDirectory))
    }

    static let fpC = "c0ffee00c0ffee00c0ffee00c0ffee00c0ffee00c0ffee00c0ffee00c0ffee00"

    // MARK: <file>.lock

    @Test func twoStoreHandlesNeverLoseEachOthersWrites() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let handles = [store, store]
        #expect(handles[0].lockURL.lastPathComponent == "darko-host-directory.json.lock")
        let n = 40
        DispatchQueue.concurrentPerform(iterations: n) { i in
            try? handles[i % 2].mutate { $0.unsent.append("h-\(i)") }
        }
        #expect(Set(try store.load().unsent) == Set((0..<n).map { "h-\($0)" }), "every read-modify-write landed")

        // A save in between is serialized with them too, and mutate edits what is on disk now.
        var file = try store.load()
        file.zoneMade = true
        try handles[0].save(file)
        let count = try handles[1].mutate { file in
            file.records = [studio()]
            return file.unsent.count
        }
        #expect(count == n)
        let reread = try store.load()
        #expect(reread.zoneMade && reread.records == [studio()])
    }

    @Test func mutateLeavesADamagedFileAlone() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: store.url)
        var ran = false
        #expect(throws: (any Error).self) { try store.mutate { _ in ran = true } }
        #expect(!ran)
        #expect(try Data(contentsOf: store.url) == Data("not json".utf8))
    }

    @Test func metadataReadsTheFileWithoutSyncing() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(try DirectorySyncMetadata(store: store)
            == DirectorySyncMetadata(file: HostDirectoryFile()))
        var file = HostDirectoryFile()
        file.records = [studio(), HostRecordV1(fp: fpB, name: "B", editedAt: t0, removed: true)]
        file.syncState = Data([1])
        file.unsent = ["h-x", "h-y"]
        file.zoneMade = true
        try store.save(file)
        let meta = try DirectorySyncMetadata(store: store)
        #expect(meta.hostCount == 1 && meta.tombstoneCount == 1)
        #expect(meta.zoneMade && meta.hasSyncState && meta.unsentCount == 2)
    }

    // MARK: directory.lock and the handoff

    @Test func theOwnerLockIsExclusiveAndNonblocking() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let viewer = DirectoryOwnerLock(store: store), cli = DirectoryOwnerLock(store: store)
        #expect(viewer.lockURL.deletingLastPathComponent() == store.url.deletingLastPathComponent())
        #expect(try viewer.tryAcquire())
        #expect(try viewer.tryAcquire(), "held already")
        #expect(try cli.tryAcquire() == false)
        viewer.release()
        #expect(!viewer.isHeld)
        #expect(try cli.tryAcquire())
        #expect(try viewer.tryAcquire() == false)
        cli.release()
    }

    @Test func theCommandLineAsksAndTheViewerHandsOver() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let viewer = DirectoryOwnerLock(store: store), cli = DirectoryOwnerLock(store: store)
        #expect(try viewer.tryAcquire())
        #expect(!viewer.handoffRequested())

        let handedOver = Task { try await cli.acquireWithHandoff(timeout: .seconds(10)) }
        #expect(await eventually { viewer.handoffRequested() }, "the command line asked")
        // The Viewer pauses its sync (`CloudHostDirectory.pauseForHandoff`), then lets go.
        viewer.release()
        try await handedOver.value
        #expect(cli.isHeld)
        #expect(!viewer.handoffRequested(), "the marker goes once the command line holds the lock")

        // The Viewer waits for it back: not while the command line holds it.
        #expect(await viewer.reacquireAfterHandoff(timeout: .milliseconds(200)) == false)
        cli.release()
        #expect(await viewer.reacquireAfterHandoff(timeout: .seconds(5)))
        #expect(viewer.isHeld)
        viewer.release()
    }

    @Test func aViewerThatKeepsTheDirectoryLeavesTheCommandLineBusy() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let viewer = DirectoryOwnerLock(store: store), cli = DirectoryOwnerLock(store: store)
        #expect(try viewer.tryAcquire())
        await #expect(throws: FleetDirectoryLockError.viewerBusy) {
            try await cli.acquireWithHandoff(timeout: .milliseconds(200))
        }
        #expect(viewer.isHeld && !cli.isHeld, "never forced")
        #expect(!viewer.handoffRequested(), "the request is withdrawn")
        viewer.release()
    }

    @Test func aMarkerLeftBehindGoesStale() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let lock = DirectoryOwnerLock(store: store)
        try lock.touchHandoff()
        #expect(lock.handoffRequested())
        #expect(!lock.handoffRequested(staleAfter: .zero))
        lock.clearHandoff()
        #expect(!lock.handoffRequested())
    }

    // MARK: Resume from disk

    #if canImport(CloudKit)
    @Test @MainActor func resumingTakesTheFileAndNeverBringsBackARemovedHost() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let container = "iCloud.test.darko-display"
        let viewer = try CloudHostDirectory(containerIdentifier: container, store: store)
        try viewer.save(studio())
        try viewer.save(HostRecordV1(fp: fpB, name: "Basement", editedAt: t0))
        await viewer.pauseForHandoff()
        #expect(viewer.status == .off)
        #expect(try store.load().records.count == 2, "the pause saved what the Viewer held")

        // The command line, holding the directory: removes Basement and renames Studio.
        let cli = try CloudHostDirectory(containerIdentifier: container, store: store)
        try cli.remove(fingerprint: fpB, at: t0 + 60)
        try cli.save(studio(editedAt: t0 + 30, name: "Studio 2"))
        #expect(viewer.hosts.map(\.name) == ["Basement", "Studio"], "the paused Viewer still holds its old copy")

        var changes = 0
        viewer.onChange = { changes += 1 }
        try viewer.reloadFromDisk() // `resumeFromHandoff` without starting iCloud
        #expect(changes == 1)
        #expect(viewer.hosts.map(\.name) == ["Studio 2"])
        #expect(viewer.snapshot.record(fingerprint: fpB)?.removed == true)

        // The Viewer's next own edit keeps the removal, on disk and in what goes up to iCloud.
        try viewer.save(HostRecordV1(fp: Self.fpC, name: "Office", editedAt: t0 + 90))
        let disk = try store.load()
        #expect(HostDirectorySnapshot(records: disk.records).visible.map(\.name) == ["Office", "Studio 2"])
        #expect(disk.records.first { $0.recordName == HostRecordV1.recordName(fingerprint: fpB) }?.removed == true)
        #expect(Set(disk.unsent) == Set([fpA, fpB, Self.fpC].map(HostRecordV1.recordName(fingerprint:))))
        #expect(try LocalHostDirectory(store: store).hosts.map(\.name) == ["Office", "Studio 2"])
    }

    @Test @MainActor func aFileThatCantBeReadLeavesThePausedViewerAsItWas() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let viewer = try CloudHostDirectory(containerIdentifier: "iCloud.test.darko-display", store: store)
        try viewer.save(studio())
        await viewer.pauseForHandoff()
        try Data("not json".utf8).write(to: store.url)
        #expect(throws: (any Error).self) { try viewer.reloadFromDisk() }
        await #expect(throws: (any Error).self) { try await viewer.resumeFromHandoff() }
        #expect(viewer.hosts.map(\.name) == ["Studio"])
        #expect(viewer.status == .off, "nothing started")
    }
    #endif
}

/// Polls `condition` until it holds or `seconds` pass.
private func eventually(_ seconds: Double = 5, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}
