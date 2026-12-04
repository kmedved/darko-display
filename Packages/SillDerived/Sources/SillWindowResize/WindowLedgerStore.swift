// Copyright 2026 darko-display contributors. Licensed under the Apache License 2.0.
// SPDX-License-Identifier: Apache-2.0
//
// The persistent half of per-window Aa's restore ledger: every window the Host is about to move is
// written here before the first Accessibility write, so a crash, SIGKILL or power loss can be undone
// at the next launch (`recoverAtLaunch`). Sill keeps its ledger in memory on purpose ("a frame applied
// at the next launch, perhaps days later, would be worse than none"); this file answers that by acting
// on an entry only when it is provably stranded and untouched: the same boot, the same process (pid
// and start time), the window still listed and matched to exactly one Accessibility window, less than
// seven days old, and Sill's own "untouched since" rule (WindowRestore.decide). Window titles are never
// stored, only a hash.
//
// One Host owns the file at a time: an exclusive advisory lock (`flock` on `window-ledger.json.lock`), taken at
// launch recovery or the first write and held for the process's life (the kernel lets go of it when the process
// ends, a crash included). A second Host (a second copy, `open -n`, a debug build) never "recovers" the windows a
// live Host holds, and moves none of its own (its writes fail, so `begin` says no). Each write is flushed to the
// disk itself (`F_FULLFSYNC`), the directory too, before it counts.

#if os(macOS)
public import CoreGraphics
import Darwin
public import Foundation

/// FNV-1a (64-bit) of a window title's UTF-8, as 16 hex digits: enough to break a tie between two
/// windows at one frame, never the title itself.
public enum WindowTitleHash {
    public static func hash(_ title: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in title.utf8 {
            h ^= UInt64(byte)
            h = h &* 0x0000_0100_0000_01b3
        }
        let hex = String(h, radix: 16)
        return String(repeating: "0", count: 16 - hex.count) + hex
    }
}

/// One window the Host has moved or is about to move, as the ledger file keeps it.
public struct WindowLedgerEntry: Equatable, Codable, Sendable {
    public var windowID: CGWindowID
    public var pid: Int32
    /// Microseconds since 1970 (`proc_pidinfo(PROC_PIDTBSDINFO)`); 0 when it could not be read, which
    /// recovery takes as a process it cannot vouch for.
    public var pidStartTime: UInt64
    public var appName: String
    public var titleHash: String
    /// WindowRestore.Record's fields: where it was, where the Host left it, the size it asked.
    public var original: CGRect
    public var set: CGRect
    public var asked: CGSize
    /// The size the Host is about to ask (written ahead of the Accessibility write, cleared once the
    /// fit is recorded): a crash in between leaves the window at a size recovery still knows is the Host's.
    public var pendingAsked: CGSize?
    public var moved: Bool
    /// On the stage display (WindowStage): it goes back whole when the stage dies with the process.
    public var staged: Bool
    /// `CGDisplayCreateUUIDFromDisplayID` of the display holding the original frame.
    public var homeDisplayUUID: String?
    /// `kern.bootsessionuuid` when it was written.
    public var bootSessionUUID: String
    public var savedAt: Date
    /// Failed restores at launch so far (dropped at `WindowLedgerStore.maxAttempts`).
    public var attempts: Int

    public init(windowID: CGWindowID, identity: WindowIdentity, record: WindowRestore.Record, pendingAsked: CGSize?,
                staged: Bool, homeDisplayUUID: String?, bootSessionUUID: String, savedAt: Date, attempts: Int = 0) {
        self.windowID = windowID
        pid = identity.pid
        pidStartTime = identity.pidStartTime
        appName = identity.appName
        titleHash = identity.titleHash
        original = record.original
        set = record.set
        asked = record.asked
        self.pendingAsked = pendingAsked
        moved = record.moved
        self.staged = staged
        self.homeDisplayUUID = homeDisplayUUID
        self.bootSessionUUID = bootSessionUUID
        self.savedAt = savedAt
        self.attempts = attempts
    }

    public var record: WindowRestore.Record {
        WindowRestore.Record(original: original, set: set, asked: asked, moved: moved)
    }
}

/// The ledger file: versioned, so a future layout is never misread.
public struct WindowLedgerFile: Equatable, Codable, Sendable {
    public static let currentVersion = 1
    public var version: Int
    public var entries: [WindowLedgerEntry]

    public init(version: Int = WindowLedgerFile.currentVersion, entries: [WindowLedgerEntry]) {
        self.version = version
        self.entries = entries
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        encoder.dateEncodingStrategy = .secondsSince1970
        return try encoder.encode(self)
    }

    /// The file's entries; nil when it is not a ledger file this build reads (unparseable, or another
    /// version).
    public static func decode(_ data: Data) -> WindowLedgerFile? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        struct Header: Decodable { let version: Int }
        guard let header = try? decoder.decode(Header.self, from: data), header.version == currentVersion else { return nil }
        return try? decoder.decode(WindowLedgerFile.self, from: data)
    }
}

/// What `recoverAtLaunch` did with one entry.
public struct WindowLedgerRecovery: Equatable, Sendable {
    public enum Discard: Equatable, Sendable {
        /// Written in another boot: every window ID and pid since means something else.
        case differentBoot
        /// Older than `WindowLedgerStore.maxAge`.
        case tooOld
        /// Its process is gone.
        case processGone
        /// The pid now belongs to another process (its start time differs, or was never known).
        case processReused
        /// The window server no longer lists the window (or another process owns the ID).
        case windowGone
        /// No single Accessibility window of the process is at the window's live frame.
        case ambiguous
    }

    public enum Outcome: Equatable, Sendable {
        case discarded(Discard)
        /// Put back: the original (`whole`), or its own size where it was moved.
        case restored(CGRect, whole: Bool)
        /// At its original frame with a size of the Host's possibly still on its way: written again.
        case settled(CGRect)
        /// Already where it would go (a crash before the first write lands here).
        case home
        /// Left as it is (resized on the Mac, or full screen).
        case left(WindowRestore.Reason)
        /// Gone by the time Accessibility was asked.
        case gone
        /// The restore failed; kept for the next launch.
        case failed(attempts: Int)
        /// The restore failed for the last allowed time; the entry is dropped.
        case dropped
        /// Accessibility is off: kept untouched for a launch that has it.
        case kept
    }

    public let windowID: CGWindowID
    public let outcome: Outcome

    public init(windowID: CGWindowID, outcome: Outcome) {
        self.windowID = windowID
        self.outcome = outcome
    }
}

/// The rules recovery adds to Sill's `decide`. Pure.
public enum WindowLedgerRecoveryRule {
    /// The record as a crash left it: a size the Host was about to ask (`pendingAsked`) counts as its
    /// own when the window has it.
    public static func record(for entry: WindowLedgerEntry, current: CGRect?) -> WindowRestore.Record {
        var r = entry.record
        if let pending = entry.pendingAsked, let current, WindowRestore.same(current.size, pending) { r.asked = pending }
        return r
    }

    /// A staged window after its stage display went away with the process (or a restore that failed):
    /// macOS put it on some real display at the stage's size. Still at the Host's size: back whole. At
    /// its original frame: home. At another size: the person's, left.
    public static func stagedDecision(_ r: WindowRestore.Record, current: CGRect?, fullScreen: Bool) -> WindowRestore.Decision {
        guard let current else { return .gone }
        if fullScreen { return .leave(.fullScreen) }
        if WindowRestore.same(current, r.original) { return .home }
        guard WindowRestore.same(current.size, r.set.size) || WindowRestore.same(current.size, r.asked) else { return .leave(.resized) }
        return .restore(r.original, whole: true)
    }

    /// A whole restore to an original frame on a display that is gone: its own size, kept on the main
    /// display's visible area.
    public static func onMainDisplay(_ original: CGRect, mainArea: CGRect) -> CGRect {
        CGRect(origin: WindowRestore.keep(original, in: mainArea), size: original.size)
    }
}

/// The ledger file and its write-ahead protocol: `begin` (before any Accessibility write), `willAsk`
/// (before a re-fit's write), `fitted` (after the write, with what the app took), `remove` (once the
/// restore went through). Every change is written at once, atomically, mode 0600, and flushed to the disk;
/// a write that fails (or a ledger another live Host holds) answers false, and the caller moves nothing.
@MainActor
public final class WindowLedgerStore {
    public static let fileName = "window-ledger.json"
    /// Entries older than this are discarded at launch: the person has long made the window their own.
    public static let maxAge: TimeInterval = 7 * 24 * 60 * 60
    /// Failed restores at launch before an entry is dropped.
    public static let maxAttempts = 3
    /// The most entries kept: the oldest go first.
    public static let maxEntries = 64

    /// `~/Library/Application Support/Darko Display/Host/window-ledger.json` (the app's container in a
    /// sandbox).
    public static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Darko Display", isDirectory: true)
            .appendingPathComponent("Host", isDirectory: true)
            .appendingPathComponent(fileName)
    }

    public let url: URL
    /// The advisory lock's file beside the ledger: whoever holds `flock(LOCK_EX)` on it owns the ledger.
    public var lockURL: URL { url.appendingPathExtension("lock") }
    public private(set) var entries: [CGWindowID: WindowLedgerEntry] = [:]
    /// Held from launch recovery or the first write until the process ends (`releaseLock`).
    private var fileLock: LedgerFileLock?
    /// The last write's error, nil after a write that went through.
    public private(set) var lastWriteError: String?
    /// Called after each write with what was written (tests: write-ahead ordering).
    public var onPersist: ((WindowLedgerFile) -> Void)?
    private let clock: () -> Date
    private let log: @MainActor (String) -> Void

    public init(url: URL = WindowLedgerStore.defaultURL, now: @escaping () -> Date = Date.init,
                log: @escaping @MainActor (String) -> Void = { _ in }) {
        self.url = url
        clock = now
        self.log = log
        load()
    }

    public func entry(_ id: CGWindowID) -> WindowLedgerEntry? { entries[id] }
    public var isEmpty: Bool { entries.isEmpty }

    /// Reads the file again (the init does). A file this build cannot read is set aside as empty.
    public func load() {
        entries = [:]
        guard let data = try? Data(contentsOf: url) else { return }
        guard let file = WindowLedgerFile.decode(data) else {
            log("Window ledger: \(url.lastPathComponent) is not a version \(WindowLedgerFile.currentVersion) ledger; ignoring it.")
            return
        }
        for e in file.entries { entries[e.windowID] = e }
    }

    // MARK: Write-ahead

    /// An entry for `windowID` as `system` sees it now, the record as given.
    public func makeEntry<S: WindowAaSystem>(windowID: CGWindowID, handle: S.W, record: WindowRestore.Record,
                                             pendingAsked: CGSize?, staged: Bool, on system: S) -> WindowLedgerEntry {
        WindowLedgerEntry(windowID: windowID, identity: system.identity(of: handle), record: record, pendingAsked: pendingAsked,
                          staged: staged, homeDisplayUUID: system.displayUUID(around: record.original),
                          bootSessionUUID: system.bootSessionUUID() ?? "", savedAt: clock())
    }

    /// Before the first Accessibility write to a window: its entry (replacing any), written at once. False
    /// when it is not on disk (the write failed, or another live Host holds the ledger): the entry is as it
    /// was, and the caller must not move the window (a crash would strand it with no way back).
    @discardableResult
    public func begin(_ entry: WindowLedgerEntry) -> Bool {
        let previous = entries[entry.windowID]
        entries[entry.windowID] = entry
        guard persist() else {
            entries[entry.windowID] = previous
            return false
        }
        return true
    }

    /// Before a later write to a window already in the ledger: the size about to be asked. False as for
    /// `begin` (the entry as it was; the caller asks nothing).
    @discardableResult
    public func willAsk(_ windowID: CGWindowID, size: CGSize) -> Bool {
        guard let previous = entries[windowID] else { return false }
        var e = previous
        e.pendingAsked = size
        e.savedAt = clock()
        entries[windowID] = e
        guard persist() else {
            entries[windowID] = previous
            return false
        }
        return true
    }

    /// After a fit: the record as WindowRestore keeps it; nothing pending.
    @discardableResult
    public func fitted(_ windowID: CGWindowID, record: WindowRestore.Record) -> Bool {
        guard var e = entries[windowID] else { return false }
        e.original = record.original
        e.set = record.set
        e.asked = record.asked
        e.moved = record.moved
        e.pendingAsked = nil
        e.savedAt = clock()
        entries[windowID] = e
        return persist()
    }

    /// Nothing was written after all (refused, full screen): an entry that only `begin` made goes, one
    /// with a fit before keeps it.
    @discardableResult
    public func abandon(_ windowID: CGWindowID, hadRecord: Bool) -> Bool {
        guard var e = entries[windowID] else { return false }
        if !hadRecord { return remove(windowID) }
        e.pendingAsked = nil
        entries[windowID] = e
        return persist()
    }

    /// Once the window is back (or there is nothing left to put back).
    @discardableResult
    public func remove(_ windowID: CGWindowID) -> Bool {
        guard entries.removeValue(forKey: windowID) != nil else { return true }
        return persist()
    }

    // MARK: Recovery

    /// First thing at launch, before any window is shared: the ledger's lock taken (held from now on),
    /// then every entry checked against the safety gates and put back as Sill's rules say, or discarded.
    /// Returns what became of each, in window ID order. Nothing when another live Host holds the lock:
    /// those windows are its own, still sized for its Viewer.
    public func recoverAtLaunch<S: WindowAaSystem>(on system: S) -> [WindowLedgerRecovery] {
        guard acquireLock() else {
            log("Window ledger: another Darko Host is running and holds \(url.lastPathComponent); the windows it sized are left to it.")
            return []
        }
        guard !entries.isEmpty else { return [] }
        let boot = system.bootSessionUUID()
        let trusted = system.isTrusted()
        let now = clock()
        var out: [WindowLedgerRecovery] = []
        for id in entries.keys.sorted() {
            guard let entry = entries[id] else { continue }
            let outcome = recover(entry, boot: boot, trusted: trusted, now: now, on: system)
            out.append(WindowLedgerRecovery(windowID: id, outcome: outcome))
            switch outcome {
            case .kept: break
            case .failed(let attempts): entries[id]?.attempts = attempts
            default: entries.removeValue(forKey: id)
            }
            log(Self.line(entry, outcome))
        }
        persist()
        return out
    }

    private func recover<S: WindowAaSystem>(_ entry: WindowLedgerEntry, boot: String?, trusted: Bool, now: Date,
                                            on system: S) -> WindowLedgerRecovery.Outcome {
        guard let boot, !entry.bootSessionUUID.isEmpty, entry.bootSessionUUID == boot else { return .discarded(.differentBoot) }
        guard now.timeIntervalSince(entry.savedAt) <= Self.maxAge else { return .discarded(.tooOld) }
        guard let started = system.processStartTime(pid: entry.pid) else { return .discarded(.processGone) }
        guard entry.pidStartTime != 0, started == entry.pidStartTime else { return .discarded(.processReused) }
        guard let listed = system.listedWindow(entry.windowID), listed.pid == entry.pid else { return .discarded(.windowGone) }
        guard trusted else { return .kept }
        guard let w = system.matchWindow(windowID: entry.windowID, pid: entry.pid, frame: listed.bounds, titleHash: entry.titleHash) else {
            return .discarded(.ambiguous)
        }
        var a = system
        let current = a.frame(w) ?? listed.bounds
        let fullScreen = a.isFullScreen(w)
        let r = WindowLedgerRecoveryRule.record(for: entry, current: current)
        var decision = entry.staged
            ? WindowLedgerRecoveryRule.stagedDecision(r, current: current, fullScreen: fullScreen)
            : WindowRestore.decide(r, current: current, fullScreen: fullScreen, area: a.visibleArea(around: current))
        // The original's display is gone: the original size, kept on the main display.
        if let uuid = entry.homeDisplayUUID, !system.displayExists(uuid: uuid), let main = system.mainVisibleArea() {
            switch decision {
            case .restore(let f, true) where WindowRestore.same(f, r.original):
                decision = .restore(WindowLedgerRecoveryRule.onMainDisplay(r.original, mainArea: main), whole: true)
            case .settle(let f) where WindowRestore.same(f, r.original):
                decision = .settle(WindowLedgerRecoveryRule.onMainDisplay(r.original, mainArea: main))
            default: break
            }
        }
        switch decision {
        case .gone: return .gone
        case .home: return .home
        case .leave(let why): return .left(why)
        case .restore(let frame, let whole):
            if a.put(w, at: frame) { return .restored(frame, whole: whole) }
        case .settle(let frame):
            if a.put(w, at: frame) { return .settled(frame) }
        }
        let attempts = entry.attempts + 1
        return attempts >= Self.maxAttempts ? .dropped : .failed(attempts: attempts)
    }

    static func line(_ e: WindowLedgerEntry, _ outcome: WindowLedgerRecovery.Outcome) -> String {
        let who = "\(e.appName) window \(e.windowID)"
        switch outcome {
        case .discarded(let why): return "Window ledger: discarded \(who) (\(why))."
        case .restored(let f, let whole): return "Window ledger: restored \(who) to \(WindowRestore.text(f))\(whole ? "" : ", its own size where it was moved")."
        case .settled(let f): return "Window ledger: settled \(who) at \(WindowRestore.text(f))."
        case .home: return "Window ledger: \(who) was already home."
        case .left(let why): return "Window ledger: left \(who) as it is (\(why))."
        case .gone: return "Window ledger: \(who) is gone."
        case .failed(let n): return "Window ledger: could not restore \(who) (attempt \(n) of \(maxAttempts)); trying again next launch."
        case .dropped: return "Window ledger: could not restore \(who) after \(maxAttempts) attempts; dropped."
        case .kept: return "Window ledger: kept \(who) for a launch with Accessibility."
        }
    }

    // MARK: The lock

    /// This store holds the ledger's lock now.
    public var holdsLock: Bool { fileLock != nil }

    /// Takes the ledger's lock (exclusive, non-blocking; the directory made 0700 when missing): true when
    /// this store holds it, false when another live Host does (or the lock file can't be made).
    @discardableResult
    public func acquireLock() -> Bool {
        if fileLock != nil { return true }
        fileLock = LedgerFileLock(url: lockURL)
        return fileLock != nil
    }

    /// Lets the lock go. The kernel does at the process's end, a crash included; tests stand in for a
    /// Host that ended with this.
    public func releaseLock() {
        fileLock = nil
    }

    // MARK: The file

    /// Writes every entry (newest `maxEntries`) atomically with mode 0600, or removes the file when
    /// there are none. Only while this store holds the ledger's lock.
    @discardableResult
    private func persist() -> Bool {
        if entries.count > Self.maxEntries {
            for e in entries.values.sorted(by: { $0.savedAt < $1.savedAt }).prefix(entries.count - Self.maxEntries) {
                entries.removeValue(forKey: e.windowID)
            }
        }
        let file = WindowLedgerFile(entries: entries.values.sorted { $0.windowID < $1.windowID })
        guard acquireLock() else {
            let why = "another Darko Host holds \(lockURL.lastPathComponent)"
            if lastWriteError != why { log("Window ledger: could not write \(url.path): \(why).") }
            lastWriteError = why
            onPersist?(file)
            return false
        }
        do {
            if file.entries.isEmpty {
                if unlink(url.path) != 0, errno != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            } else {
                try Self.atomicWrite(file.encoded(), to: url)
            }
            lastWriteError = nil
            onPersist?(file)
            return true
        } catch {
            lastWriteError = "\(error)"
            log("Window ledger: could not write \(url.path): \(error)")
            onPersist?(file)
            return false
        }
    }

    /// Writes `data` to a new file beside `url` created with mode 0600, flushes it to the disk itself
    /// (`F_FULLFSYNC`: `fsync` alone leaves it in the drive's cache, which a power loss empties), then
    /// renames it over `url` and flushes the directory: a reader sees the old ledger or the new one, never
    /// part of one, and never a moment of wider permissions. The directory is made 0700 when missing.
    public nonisolated static func atomicWrite(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(getpid()).\(UInt32.random(in: 0...UInt32.max)).tmp")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var renamed = false
        defer { if !renamed { unlink(tmp.path) } }
        do {
            try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
                guard let base = buffer.baseAddress else { return }
                var offset = 0
                while offset < buffer.count {
                    let n = write(fd, base + offset, buffer.count - offset)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    offset += n
                }
            }
            // A file system without F_FULLFSYNC (some network volumes) takes fsync.
            if fcntl(fd, F_FULLFSYNC) != 0 {
                guard fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            }
        } catch {
            close(fd)
            throw error
        }
        close(fd)
        guard rename(tmp.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        renamed = true
        // The rename itself, on disk.
        let dfd = open(dir.path, O_RDONLY | O_CLOEXEC)
        if dfd >= 0 {
            if fcntl(dfd, F_FULLFSYNC) != 0 { _ = fsync(dfd) }
            close(dfd)
        }
    }
}

/// An exclusive advisory lock (`flock(LOCK_EX | LOCK_NB)`) on one file, held while this lives: the
/// descriptor's close lets it go, and the kernel does at the process's end. Locks taken through two
/// opens of the same file conflict even within one process, so a second store stands for a second Host.
final class LedgerFileLock {
    private let fd: Int32

    /// Nil when another holder has it, or the file can't be made.
    init?(url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return nil
        }
        self.fd = fd
    }

    deinit {
        _ = flock(fd, LOCK_UN)
        close(fd)
    }
}
#endif
