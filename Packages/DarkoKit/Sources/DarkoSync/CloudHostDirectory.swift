// Adapted from Duo Desktop app/DuoDesktop/CloudComputerSync.swift at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes (UI blueprint §13): zone `Hosts`, record type `DarkoHost` named by the key fingerprint's
// hash, a plaintext `schema` field beside the encrypted `payload`; newest-wins merging and tombstones from
// `HostDirectoryRules`; an account change wipes the local mirror only (never iCloud); the sync engine's state is
// persisted in the same file as the directory; no UIKit (the app registers for remote notifications), no Settings
// UI, Swift 6 isolation (main actor; every CloudKit type crossing it is Sendable).
#if canImport(CloudKit)
import CloudKit
import Foundation

/// Resumes a continuation once: the first of an answer and a deadline wins, the other is dropped.
private final class FirstResume<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?

    init(_ continuation: CheckedContinuation<T, any Error>) { self.continuation = continuation }

    func resume(_ result: Result<T, any Error>) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(with: result)
    }
}

/// Why the fleet command line's sync (`CloudHostDirectory.flushForCLI`) didn't run or didn't finish.
public enum CLISyncError: Error, Equatable, Sendable {
    case noAccount
    case restricted
    case temporarilyUnavailable
    case couldNotDetermine
    /// The fetch and sends took longer than the timeout; the engine was stopped.
    case timedOut
    /// CloudKit refused (in plain words, `CloudHostDirectory.plain`).
    case failed(String)
}

/// What the fleet command line's sync left (`CloudHostDirectory.flushForCLI`).
public struct CLIFlushResult: Equatable, Sendable {
    /// Hosts shown after the fetch.
    public var hostCount: Int
    /// Record names iCloud still hasn't confirmed (empty: everything went up).
    public var unsent: [String]
    public var zoneMade: Bool
    /// A refusal the engine won't retry by itself (`Status.notNow`), if one came.
    public var failure: String?

    /// Everything here reached iCloud, with nothing refused.
    public var isComplete: Bool { unsent.isEmpty && failure == nil }

    public init(hostCount: Int, unsent: [String], zoneMade: Bool, failure: String? = nil) {
        self.hostCount = hostCount
        self.unsent = unsent
        self.zoneMade = zoneMade
        self.failure = failure
    }
}

/// The host directory synced through the user's private CloudKit database with `CKSyncEngine`. Used only in builds
/// that carry the iCloud entitlements (`DARKO_CLOUDKIT`); a missing entitlement would stop the app.
@MainActor
public final class CloudHostDirectory: HostDirectoryBackend, CKSyncEngineDelegate {
    public nonisolated static let zoneName = "Hosts"
    public nonisolated static let recordType = "DarkoHost"
    public nonisolated static let schemaField = "schema"
    public nonisolated static let payloadField = "payload"
    public nonisolated static let schemaVersion: Int64 = 1

    public enum Status: Equatable, Sendable {
        case off
        case checking
        case on
        case signedOut
        case notNow(String)
    }

    public let containerIdentifier: String
    public let store: HostDirectoryStore
    public private(set) var status: Status = .off {
        didSet { if status != oldValue { onStatusChange?(status) } }
    }
    public var onChange: (() -> Void)?
    public var onStatusChange: ((Status) -> Void)?
    public private(set) var snapshot: HostDirectorySnapshot

    private var file: HostDirectoryFile
    private var engine: CKSyncEngine?
    /// Each record as handed to the engine, to tell whether it changed again before iCloud took it (a merge can
    /// change a record without moving its `editedAt`).
    private var sending: [String: HostRecordV1] = [:]
    private let zoneID = CKRecordZone.ID(zoneName: CloudHostDirectory.zoneName)
    private let now: () -> Date
    /// Moves on every `stop`, `pauseForHandoff` and `reloadFromDisk`: a `start` that was waiting on iCloud's account
    /// answer meanwhile makes no engine (it would sync after the directory was handed to the command line).
    private var lifecycleGeneration = 0

    /// `containerIdentifier`: `iCloud.<bundle prefix>` (`DARKO_CLOUDKIT_CONTAINER`).
    public init(containerIdentifier: String, store: HostDirectoryStore, now: @escaping () -> Date = { Date() }) throws {
        self.containerIdentifier = containerIdentifier
        self.store = store
        self.now = now
        file = try store.load()
        snapshot = HostDirectorySnapshot(records: file.records)
    }

    // MARK: HostDirectoryBackend

    public var hosts: [HostRecordV1] { snapshot.visible }

    /// What this instance holds about its sync (hosts, unsent records, the zone), without reading the file.
    public var syncMetadata: DirectorySyncMetadata { DirectorySyncMetadata(file: file) }

    public func record(fingerprint: String) -> HostRecordV1? {
        snapshot.record(fingerprint: fingerprint).flatMap { $0.removed ? nil : $0 }
    }

    public func save(_ record: HostRecordV1) throws {
        try save(record, restoringRemoved: true)
    }

    public func save(_ record: HostRecordV1, restoringRemoved: Bool) throws {
        guard snapshot.upsert(record, restoringRemoved: restoringRemoved) else { return }
        markUnsent([record.recordName])
        try persist()
    }

    public func remove(fingerprint: String, at time: Date) throws {
        guard let t = snapshot.remove(fingerprint: fingerprint, at: time) else { return }
        markUnsent([t.recordName])
        try persist()
    }

    /// Checks the iCloud account and starts the engine (unless stopped, paused or reloaded while it asked).
    public func start() async {
        let generation = lifecycleGeneration
        let container = CKContainer(identifier: containerIdentifier)
        if engine == nil { status = .checking }
        do {
            let account = try await container.accountStatus()
            guard generation == lifecycleGeneration else { return }
            switch account {
            case .available:
                makeEngine(container)
            case .noAccount:
                stop()
                status = .signedOut
            case .temporarilyUnavailable:
                // An outage, not a new account: the engine, if any, keeps its state.
                status = .notNow("iCloud is not available right now.")
            case .restricted:
                status = .notNow("iCloud is restricted on this device.")
            case .couldNotDetermine:
                status = .notNow("iCloud did not answer.")
            @unknown default:
                status = .notNow("iCloud did not answer.")
            }
        } catch {
            guard generation == lifecycleGeneration else { return }
            status = .notNow(Self.plain(error))
        }
    }

    /// Back in the foreground (or a silent push): look for changes now and send what iCloud hasn't taken.
    public func fetchNow() async {
        guard let engine else { return await start() }
        enqueue(Set(file.unsent))
        try? await engine.fetchChanges()
        try? await engine.sendChanges()
    }

    /// Stops sending and receiving; nothing is deleted anywhere.
    public func stop() {
        lifecycleGeneration += 1
        if let engine { Task { await engine.cancelOperations() } }
        engine = nil
        sending = [:]
        status = .off
    }

    // MARK: Fleet handoff (DEC-05 / DEC-06, FleetDirectoryLock.swift)

    /// The Viewer hands the directory to the fleet command line: saves what it holds, then stops its engine and
    /// waits for the engine's operations to end, so no late event can write this instance's copy over the command
    /// line's edits (a late one is dropped anyway: `handleEvent` answers only the current engine). Release the
    /// `DirectoryOwnerLock` after this returns.
    public func pauseForHandoff() async {
        lifecycleGeneration += 1 // a `start` still asking for the account makes no engine now
        try? persist(notify: false) // best effort: what is unsaved now would be lost either way
        let current = engine
        engine = nil
        sending = [:]
        status = .off
        await current?.cancelOperations()
    }

    /// Back from a handoff (the `DirectoryOwnerLock` taken back): takes the file as the command line left it,
    /// never writing this instance's pre-pause copy back, then syncs again. Throws (without starting) when the
    /// file can't be read.
    public func resumeFromHandoff() async throws {
        try reloadFromDisk()
        await start()
    }

    /// The directory as the file has it now, replacing this instance's copy (records and sync state). Stops a
    /// running engine first; doesn't start one. Throws, changing nothing, when the file can't be read.
    public func reloadFromDisk() throws {
        let loaded = try store.load()
        lifecycleGeneration += 1
        if let current = engine {
            engine = nil
            Task { await current.cancelOperations() }
        }
        sending = [:]
        file = loaded
        snapshot = HostDirectorySnapshot(records: loaded.records)
        onChange?()
    }

    /// The fleet command line's sync, holding the `DirectoryOwnerLock`: checks the iCloud account, fetches, sends
    /// what is unsent (two passes, for the retries a missing zone or a newer server copy queue), saves the engine's
    /// state with the directory, and tears the engine down. Throws `CLISyncError` for an account that can't sync or
    /// a `timeout` passed; what iCloud still hasn't confirmed is in the result's `unsent`, never dropped.
    public func flushForCLI(timeout: Duration = .seconds(15)) async throws -> CLIFlushResult {
        try await runForCLI(timeout: timeout) { engine in try await self.flushPasses(engine) }
    }

    /// The fleet command line's fetch before it plans a change (holding the `DirectoryOwnerLock`): what other devices
    /// sent is merged into the file first, so a change is checked against iCloud's copy, not a stale mirror. Nothing
    /// is sent on purpose; the engine is torn down after. Throws as `flushForCLI` does.
    public func fetchForCLI(timeout: Duration = .seconds(10)) async throws -> CLIFlushResult {
        try await runForCLI(timeout: timeout) { engine in try await engine.fetchChanges() }
    }

    /// The account check (bounded by `timeout` too: CloudKit may never answer), an engine for `passes`, the timeout
    /// over both, the state saved and the engine torn down.
    private func runForCLI(timeout: Duration, _ passes: (CKSyncEngine) async throws -> Void) async throws
        -> CLIFlushResult {
        let deadlineAt = ContinuousClock.now + timeout
        let container = CKContainer(identifier: containerIdentifier)
        switch try await Self.accountStatus(of: container, timeout: timeout) {
        case .available: break
        case .noAccount: throw CLISyncError.noAccount
        case .restricted: throw CLISyncError.restricted
        case .temporarilyUnavailable: throw CLISyncError.temporarilyUnavailable
        case .couldNotDetermine: throw CLISyncError.couldNotDetermine
        @unknown default: throw CLISyncError.couldNotDetermine
        }
        makeEngine(container)
        guard let engine else { throw CLISyncError.couldNotDetermine }
        defer {
            if self.engine === engine {
                self.engine = nil
                sending = [:]
                status = .off
            }
        }
        // Past the timeout the engine's operations are cancelled, which ends the fetch or send in progress.
        let deadline = Task { () -> Bool in
            do { try await Task.sleep(until: deadlineAt, clock: .continuous) } catch { return false }
            await engine.cancelOperations()
            return true
        }
        var failed: (any Error)?
        do { try await passes(engine) } catch { failed = error }
        deadline.cancel()
        let timedOut = await deadline.value
        if timedOut || failed != nil {
            await engine.cancelOperations()
            try persist(notify: false)
            if timedOut { throw CLISyncError.timedOut }
            if let failed { throw CLISyncError.failed(Self.plain(failed)) }
        }
        try persist(notify: false)
        let failure: String? = if case let .notNow(reason) = status { reason } else { nil }
        await engine.cancelOperations()
        return CLIFlushResult(hostCount: snapshot.visible.count, unsent: file.unsent, zoneMade: file.zoneMade,
                              failure: failure)
    }

    /// The account's status, or `CLISyncError.timedOut` once `timeout` passes without an answer (the call is left to
    /// finish on its own).
    public nonisolated static func accountStatus(of container: CKContainer, timeout: Duration) async throws
        -> CKAccountStatus {
        try await withCheckedThrowingContinuation { continuation in
            let first = FirstResume(continuation)
            container.accountStatus { status, error in
                first.resume(error.map { .failure($0) } ?? .success(status))
            }
            let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
                first.resume(.failure(CLISyncError.timedOut))
            }
        }
    }

    private func flushPasses(_ engine: CKSyncEngine) async throws {
        try await engine.fetchChanges()
        for _ in 0..<2 {
            enqueue(Set(file.unsent))
            guard !engine.state.pendingRecordZoneChanges.isEmpty || !engine.state.pendingDatabaseChanges.isEmpty
            else { return }
            try await engine.sendChanges()
            guard self.engine === engine else { return }
        }
    }

    private func makeEngine(_ container: CKContainer) {
        guard engine == nil else { status = .on; return }
        let saved = file.syncState.flatMap {
            try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0)
        }
        let config = CKSyncEngine.Configuration(database: container.privateCloudDatabase, stateSerialization: saved,
                                                delegate: self)
        let e = CKSyncEngine(config)
        engine = e
        if !file.zoneMade { e.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))]) }
        enqueue(Set(file.unsent))
        status = .on
    }

    // MARK: Queue

    private func markUnsent(_ names: Set<String>) {
        file.unsent = Array(Set(file.unsent).union(names)).sorted()
        enqueue(names)
    }

    private func enqueue(_ names: Set<String>) {
        guard let engine, !names.isEmpty else { return }
        engine.state.add(pendingRecordZoneChanges: names.sorted().map {
            .saveRecord(CKRecord.ID(recordName: $0, zoneID: zoneID))
        })
    }

    private func sent(_ name: String) {
        file.unsent.removeAll { $0 == name }
    }

    // MARK: CKSyncEngineDelegate

    public func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard syncEngine === engine else { return }
        switch event {
        case let .stateUpdate(u):
            file.syncState = try? JSONEncoder().encode(u.stateSerialization)
            try? persist(notify: false)

        case let .accountChange(a):
            switch a.changeType {
            case .signIn:
                // Signed in (also the first launch with no saved state): this device's Hosts go up.
                markUnsent(Set(snapshot.all.map(\.recordName)))
                try? persist(notify: false)
            case .signOut, .switchAccounts:
                wipeLocalMirror()
            @unknown default:
                break
            }

        case let .fetchedDatabaseChanges(f):
            if f.deletions.contains(where: { $0.zoneID == zoneID }) {
                // The zone is gone from iCloud (iCloud data reset): make it again and send everything.
                file.zoneMade = false
                file.tags = [:]
                syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
                markUnsent(Set(snapshot.all.map(\.recordName)))
                try? persist(notify: false)
            }

        case let .fetchedRecordZoneChanges(f):
            var changed = false
            for m in f.modifications where m.record.recordType == Self.recordType {
                let r = m.record
                let name = r.recordID.recordName
                file.tags[name] = Self.tag(r)
                guard let remote = Self.decode(r), remote.recordName == name else { continue }
                let before = snapshot.records[name]
                switch snapshot.receive(remote) {
                case .keepLocal:
                    markUnsent([name])
                    // A merge of both copies: the list may show something new.
                    if let before, let after = snapshot.records[name], !after.isIdentical(to: before) {
                        changed = true
                    }
                case .takeRemote, .insertRemote:
                    sent(name)
                    changed = true
                }
            }
            for d in f.deletions where d.recordID.zoneID == zoneID {
                let name = d.recordID.recordName
                file.tags[name] = nil
                sent(name)
                if snapshot.records[name] != nil {
                    snapshot.drop(recordName: name)
                    changed = true
                }
            }
            try? persist(notify: changed)

        case let .sentDatabaseChanges(s):
            if s.savedZones.contains(where: { $0.zoneID == zoneID }) { file.zoneMade = true }
            for f in s.failedZoneSaves where f.zone.zoneID == zoneID {
                status = .notNow(Self.plain(f.error))
            }
            try? persist(notify: false)

        case let .sentRecordZoneChanges(s):
            for r in s.savedRecords {
                let name = r.recordID.recordName
                file.tags[name] = Self.tag(r)
                let handed = sending.removeValue(forKey: name)
                if let handed, let held = snapshot.records[name], held.isIdentical(to: handed) {
                    sent(name)
                } else if file.unsent.contains(name) {
                    enqueue([name]) // changed again while iCloud was taking it
                }
            }
            for id in s.deletedRecordIDs {
                file.tags[id.recordName] = nil
            }
            for f in s.failedRecordSaves {
                let name = f.record.recordID.recordName
                sending[name] = nil
                switch f.error.code {
                case .serverRecordChanged:
                    // Another device saved it first: the two merge field by field, and the merge goes again on top
                    // of iCloud's copy unless it is iCloud's copy.
                    if let server = f.error.serverRecord {
                        file.tags[name] = Self.tag(server)
                        if let remote = Self.decode(server), remote.recordName == name {
                            if snapshot.receive(remote) == .keepLocal { enqueue([name]) } else { sent(name) }
                        }
                    }
                case .zoneNotFound:
                    file.zoneMade = false
                    syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
                    enqueue([name])
                case .unknownItem:
                    // Lost in iCloud: it goes again from this device's copy, without the stale change tag.
                    file.tags[name] = nil
                    enqueue([name])
                case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable, .requestRateLimited,
                     .notAuthenticated, .accountTemporarilyUnavailable:
                    break // the engine tries again by itself
                default:
                    // Not retried by the engine: kept unsent and sent again on the next `fetchNow`.
                    status = .notNow(Self.plain(f.error))
                }
            }
            if !s.savedRecords.isEmpty, case .notNow = status { status = .on }
            try? persist(notify: true)

        case .didFetchChanges:
            // Tombstones past their lifetime: deleted locally and from iCloud.
            let purged = snapshot.garbageCollect(now: now())
            if !purged.isEmpty {
                for name in purged {
                    file.tags[name] = nil
                    sent(name)
                }
                syncEngine.state.add(pendingRecordZoneChanges: purged.map {
                    .deleteRecord(CKRecord.ID(recordName: $0, zoneID: zoneID))
                })
                try? persist(notify: true)
            }
            if status == .checking { status = .on }

        case .willFetchChanges, .willFetchRecordZoneChanges, .didFetchRecordZoneChanges, .willSendChanges,
             .didSendChanges:
            break
        @unknown default:
            break
        }
    }

    public func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext,
                                          syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard syncEngine === engine else { return nil } // paused or stopped: a stale engine sends nothing
        let pending = syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) }
        guard !pending.isEmpty else { return nil }
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pending) { id in
            await self.ckRecord(for: id)
        }
    }

    // MARK: Account

    /// A different iCloud account, or none: the local mirror goes (it belonged to the other account); iCloud is
    /// never touched.
    private func wipeLocalMirror() {
        snapshot.removeAll()
        file.records = []
        file.tags = [:]
        file.unsent = []
        file.zoneMade = false
        sending = [:]
        try? persist(notify: true)
    }

    // MARK: Records

    private func ckRecord(for id: CKRecord.ID) -> CKRecord? {
        let name = id.recordName
        guard let r = snapshot.records[name], let payload = try? Self.payload(for: r) else { return nil }
        let record = file.tags[name].flatMap(Self.untag) ?? CKRecord(recordType: Self.recordType, recordID: id)
        record[Self.schemaField] = Self.schemaVersion
        record.encryptedValues[Self.payloadField] = payload
        sending[name] = r
        return record
    }

    /// The encrypted payload for a record (its JSON). Pure, for the tests.
    public nonisolated static func payload(for record: HostRecordV1) throws -> Data { try record.jsonData() }

    /// A record from its fields: nil for a newer schema this build can't read, or an unreadable payload. Pure.
    public nonisolated static func decode(payload: Data?, schema: Int64?) -> HostRecordV1? {
        guard let payload, (schema ?? schemaVersion) <= schemaVersion,
              let r = try? HostRecordV1.decode(json: payload), r.v <= HostRecordV1.version else { return nil }
        return r
    }

    nonisolated static func decode(_ r: CKRecord) -> HostRecordV1? {
        decode(payload: r.encryptedValues[payloadField] as? Data, schema: r[schemaField] as? Int64)
    }

    /// The record's change tag and identity (its system fields), to save over it next time.
    nonisolated static func tag(_ r: CKRecord) -> Data {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        r.encodeSystemFields(with: coder)
        coder.finishEncoding()
        return coder.encodedData
    }

    nonisolated static func untag(_ d: Data) -> CKRecord? {
        guard let coder = try? NSKeyedUnarchiver(forReadingFrom: d) else { return nil }
        coder.requiresSecureCoding = true
        defer { coder.finishDecoding() }
        return CKRecord(coder: coder)
    }

    /// iCloud's refusals in plain words.
    public nonisolated static func plain(_ error: any Error) -> String {
        guard let ck = error as? CKError else { return "iCloud sync stopped." }
        switch ck.code {
        case .notAuthenticated: return "Sign in to iCloud to sync."
        case .quotaExceeded: return "Your iCloud storage is full."
        case .networkFailure, .networkUnavailable: return "No connection to iCloud."
        case .badContainer, .missingEntitlement, .permissionFailure, .serverRejectedRequest, .invalidArguments:
            return "iCloud is not ready for this app yet."
        default: return "iCloud sync stopped."
        }
    }

    // MARK: Persistence

    private func persist(notify: Bool = true) throws {
        file.records = snapshot.all
        try store.save(file)
        if notify { onChange?() }
    }
}
#endif
