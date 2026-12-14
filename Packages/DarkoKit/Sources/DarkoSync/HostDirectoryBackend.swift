// The host directory's backends (UI blueprint §13). The app picks one with `#if DARKO_CLOUDKIT`, because a SwiftPM
// package can't see app compilation conditions: `CloudHostDirectory` in team-signed builds, `LocalHostDirectory`
// (this file) in unsigned and Simulator builds.
import Foundation

/// A host directory: the Hosts this user has added, on this device or synced across devices.
@MainActor
public protocol HostDirectoryBackend: AnyObject {
    /// Hosts to show (no tombstones), in display order.
    var hosts: [HostRecordV1] { get }
    func record(fingerprint: String) -> HostRecordV1?
    /// Saves a local edit: the fields it changes (per-field merge; nothing written when it changes nothing). Over a
    /// removed Host, adds it back.
    func save(_ record: HostRecordV1) throws
    /// `save(_:)`, with `restoringRemoved` false for a save that must never undo a removal (a connect's bookkeeping):
    /// over a tombstone it does nothing.
    func save(_ record: HostRecordV1, restoringRemoved: Bool) throws
    /// Removes a Host from every device (a tombstone).
    func remove(fingerprint: String, at time: Date) throws
    /// Called on the main actor after the directory changed (a local save or a synced change).
    var onChange: (() -> Void)? { get set }
    /// Start syncing (no-op for a local directory).
    func start() async
}

extension HostDirectoryBackend {
    /// For a backend that doesn't tell the two apart: a plain save.
    public func save(_ record: HostRecordV1, restoringRemoved: Bool) throws { try save(record) }
}

/// The on-disk form: the directory's records plus, for the CloudKit backend, the sync engine's state and record
/// change tags, so the mirror and the engine's state are always saved together.
public struct HostDirectoryFile: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var v: Int = HostDirectoryFile.currentVersion
    public var records: [HostRecordV1] = []
    /// `CKSyncEngine.State.Serialization`, JSON-encoded.
    public var syncState: Data?
    /// Each record's last-known CloudKit system fields (change tag), by record name.
    public var tags: [String: Data] = [:]
    /// Record names changed here that iCloud hasn't confirmed yet.
    public var unsent: [String] = []
    /// The custom zone was created.
    public var zoneMade = false

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case v, records, syncState, tags, unsent, zoneMade
    }

    /// Missing fields take their defaults, so a file from an older build still reads.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decodeIfPresent(Int.self, forKey: .v) ?? Self.currentVersion
        records = try c.decodeIfPresent([HostRecordV1].self, forKey: .records) ?? []
        syncState = try c.decodeIfPresent(Data.self, forKey: .syncState)
        tags = try c.decodeIfPresent([String: Data].self, forKey: .tags) ?? [:]
        unsent = try c.decodeIfPresent([String].self, forKey: .unsent) ?? []
        zoneMade = try c.decodeIfPresent(Bool.self, forKey: .zoneMade) ?? false
    }
}

/// What the directory file says about its sync, read without starting `CKSyncEngine` (the fleet command line's
/// status). Pure.
public struct DirectorySyncMetadata: Equatable, Sendable {
    /// Hosts shown (not removed).
    public var hostCount: Int
    /// Removed Hosts still kept as tombstones.
    public var tombstoneCount: Int
    /// The custom zone was created in iCloud.
    public var zoneMade: Bool
    /// The sync engine's state was saved (this device has synced before).
    public var hasSyncState: Bool
    /// Records changed here that iCloud hasn't confirmed yet.
    public var unsentCount: Int

    public init(file: HostDirectoryFile) {
        let snapshot = HostDirectorySnapshot(records: file.records)
        hostCount = snapshot.visible.count
        tombstoneCount = snapshot.all.count - hostCount
        zoneMade = file.zoneMade
        hasSyncState = file.syncState != nil
        unsentCount = file.unsent.count
    }

    /// The store's file as it is now (an empty directory when there is none; a damaged file throws).
    public init(store: HostDirectoryStore) throws {
        self.init(file: try store.load())
    }
}

/// Reads and writes `HostDirectoryFile` atomically. Every write holds `<file>.lock` (`FleetDirectoryLock.swift`), and
/// `mutate` is a whole read-modify-write under it, so two writers (the Viewer, the fleet command line) never
/// interleave. A read needs no lock: a save renames a whole new file into place.
public struct HostDirectoryStore: Sendable {
    public static let fileName = "darko-host-directory.json"
    public static let folderName = "Darko Display"

    public let url: URL

    public init(url: URL) { self.url = url }

    /// `<Application Support>/Darko Display/darko-host-directory.json` (inside the container when sandboxed).
    public static func defaultURL() throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        return base.appending(path: folderName, directoryHint: .isDirectory)
            .appending(path: fileName, directoryHint: .notDirectory)
    }

    /// The saved file, or an empty one when there is none yet. A damaged file throws rather than being replaced.
    public func load() throws -> HostDirectoryFile {
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return HostDirectoryFile() }
        return try HostRecordV1.makeDecoder().decode(HostDirectoryFile.self, from: Data(contentsOf: url))
    }

    /// `<file>.lock`, beside the file.
    public var lockURL: URL {
        url.deletingLastPathComponent()
            .appending(path: url.lastPathComponent + ".lock", directoryHint: .notDirectory)
    }

    /// Replaces the file with `file` (under its lock).
    public func save(_ file: HostDirectoryFile) throws {
        try FileLock(url: lockURL).withLock { try write(file) }
    }

    /// One read-modify-write under the file's lock: `change` edits the file as it is on disk now (not a copy read
    /// earlier), which is written back only when it changed. A damaged file throws before `change` runs.
    @discardableResult
    public func mutate<R>(_ change: (inout HostDirectoryFile) throws -> R) throws -> R {
        try FileLock(url: lockURL).withLock {
            let before = try load()
            var file = before
            let result = try change(&file)
            if file != before { try write(file) }
            return result
        }
    }

    private func write(_ file: HostDirectoryFile) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = HostRecordV1.makeEncoder()
        encoder.outputFormatting.insert(.prettyPrinted)
        try encoder.encode(file).write(to: url, options: [.atomic])
    }
}

/// The directory on this device only: JSON in Application Support. Removals are still tombstones (they cost nothing
/// and keep the same rules as the synced directory), garbage-collected after 30 days.
@MainActor
public final class LocalHostDirectory: HostDirectoryBackend {
    public let store: HostDirectoryStore
    public private(set) var snapshot: HostDirectorySnapshot
    public var onChange: (() -> Void)?
    private let now: () -> Date

    public init(store: HostDirectoryStore, now: @escaping () -> Date = { Date() }) throws {
        self.store = store
        self.now = now
        snapshot = HostDirectorySnapshot(records: try store.load().records)
    }

    /// The directory at the default Application Support location.
    public convenience init() throws {
        try self.init(store: HostDirectoryStore(url: HostDirectoryStore.defaultURL()))
    }

    public var hosts: [HostRecordV1] { snapshot.visible }

    public func record(fingerprint: String) -> HostRecordV1? {
        snapshot.record(fingerprint: fingerprint).flatMap { $0.removed ? nil : $0 }
    }

    public func save(_ record: HostRecordV1) throws {
        try save(record, restoringRemoved: true)
    }

    public func save(_ record: HostRecordV1, restoringRemoved: Bool) throws {
        guard snapshot.upsert(record, restoringRemoved: restoringRemoved) else { return }
        try persist()
    }

    public func remove(fingerprint: String, at time: Date) throws {
        guard snapshot.remove(fingerprint: fingerprint, at: time) != nil else { return }
        try persist()
    }

    public func start() async {
        if !snapshot.garbageCollect(now: now()).isEmpty { try? persist() }
    }

    /// The directory as the file has it now (another process edited it: the fleet command line), replacing this
    /// instance's copy, so its next save never writes the older records back. Throws, changing nothing, when the
    /// file can't be read.
    public func reloadFromDisk() throws {
        snapshot = HostDirectorySnapshot(records: try store.load().records)
        onChange?()
    }

    /// The records go into the file as it is on disk now (keeping the CloudKit fields this backend doesn't own),
    /// in one locked read-modify-write.
    private func persist() throws {
        let records = snapshot.all
        try store.mutate { $0.records = records }
        onChange?()
    }
}
