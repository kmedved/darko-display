// darko-display (MIT). Who may write the host directory, and when. Two locks, both `flock` on a
// companion file beside `darko-host-directory.json` (never on the JSON itself: an atomic save renames a new file
// over it, so a lock on the old inode would guard nothing):
//
// - `<file>.lock`, held for one read-modify-write of the file (`HostDirectoryStore.save` / `mutate`), so no two
//   writers interleave.
// - `directory.lock`, held by the directory's owner for as long as it syncs: the Viewer while its
//   `CloudHostDirectory` runs, or the fleet command line while it edits and flushes. The command line asks the
//   Viewer for it through a `fleet-handoff` marker; the Viewer pauses its sync (`CloudHostDirectory
//   .pauseForHandoff`), lets go, and takes it back once the command line is done. Nobody is ever killed: a Viewer
//   that doesn't let go in time leaves the command line with `FleetDirectoryLockError.viewerBusy`.
import Foundation

public enum FleetDirectoryLockError: Error, Equatable, Sendable {
    /// The Viewer holds the directory and didn't hand it over in time.
    case viewerBusy
    /// A lock or marker file couldn't be opened or locked (`errno`).
    case io(Int32)
}

/// An exclusive `flock` on `url`, made 0600 (its folder 0700 if missing). Each acquisition opens its own descriptor,
/// so two threads of one process exclude each other as two processes do; a process that dies releases it.
struct FileLock: Sendable {
    let url: URL

    /// Runs `body` holding the lock, waiting for any other holder. Unlocked and closed on every path.
    func withLock<R>(_ body: () throws -> R) throws -> R {
        let fd = try Self.open(url)
        while flock(fd, LOCK_EX) != 0 {
            let code = errno
            guard code == EINTR else {
                close(fd)
                throw FleetDirectoryLockError.io(code)
            }
        }
        defer {
            flock(fd, LOCK_UN)
            close(fd)
        }
        return try body()
    }

    /// The lock file's descriptor (made if missing), unlocked.
    static func open(_ url: URL) throws -> Int32 {
        let folder = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        var fd: Int32
        repeat {
            fd = Darwin.open(url.path(percentEncoded: false), O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        } while fd < 0 && errno == EINTR
        guard fd >= 0 else { throw FleetDirectoryLockError.io(errno) }
        return fd
    }
}

/// The host directory's owner lock (`directory.lock`) and the `fleet-handoff` marker, in the directory's folder.
/// Held across calls: the instance keeps the descriptor until `release()` (or its deinit).
public final class DirectoryOwnerLock: @unchecked Sendable {
    public static let lockName = "directory.lock"
    public static let handoffName = "fleet-handoff"

    public let lockURL: URL
    public let handoffURL: URL
    private let lock = NSLock()
    private var fd: Int32? // under `lock`

    /// The lock for the directory in `folder`.
    public init(folder: URL) {
        lockURL = folder.appending(path: Self.lockName, directoryHint: .notDirectory)
        handoffURL = folder.appending(path: Self.handoffName, directoryHint: .notDirectory)
    }

    /// The lock for the directory `store` writes.
    public convenience init(store: HostDirectoryStore) {
        self.init(folder: store.url.deletingLastPathComponent())
    }

    deinit { release() }

    /// This instance holds the lock.
    public var isHeld: Bool { lock.withLock { fd != nil } }

    /// Takes the lock without waiting: true when this instance holds it now (already held included), false while
    /// another holder (another process, or another instance) has it.
    @discardableResult
    public func tryAcquire() throws -> Bool {
        try lock.withLock {
            if fd != nil { return true }
            let candidate = try FileLock.open(lockURL)
            if flock(candidate, LOCK_EX | LOCK_NB) == 0 {
                fd = candidate
                return true
            }
            let code = errno
            close(candidate)
            if code == EWOULDBLOCK || code == EINTR { return false }
            throw FleetDirectoryLockError.io(code)
        }
    }

    /// Lets go (no-op when not held).
    public func release() {
        lock.withLock {
            guard let held = fd else { return }
            flock(held, LOCK_UN)
            close(held)
            fd = nil
        }
    }

    // MARK: Handoff

    /// Asks the owner to hand the directory over: makes the marker (who asked, and when) afresh. The owner watches
    /// the folder, which hears of a file made there and not of one rewritten in place.
    public func touchHandoff() throws {
        clearHandoff()
        let fd = try FileLock.open(handoffURL)
        defer { close(fd) }
        let stamp = Array("\(getpid()) \(Int(Date().timeIntervalSince1970))\n".utf8)
        guard stamp.withUnsafeBytes({ pwrite(fd, $0.baseAddress, $0.count, 0) }) == stamp.count
        else { throw FleetDirectoryLockError.io(errno) }
    }

    /// Withdraws the request (no-op when there is none).
    public func clearHandoff() {
        unlink(handoffURL.path(percentEncoded: false))
    }

    /// A handoff is asked for: the marker exists and is younger than `staleAfter` (a command line that died
    /// mid-handoff leaves one behind; past that age the owner ignores it).
    public func handoffRequested(staleAfter: Duration = .seconds(30)) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: handoffURL.path(percentEncoded: false)),
              let modified = attributes[.modificationDate] as? Date else { return false }
        return Date().timeIntervalSince(modified) < staleAfter / .seconds(1)
    }

    /// The command line's side: takes the lock at once when nobody holds it; otherwise asks the owner for it
    /// (`touchHandoff`) and waits up to `timeout` for it to let go. The marker is gone afterwards either way.
    /// Throws `.viewerBusy` when the owner kept it; never forces it.
    public func acquireWithHandoff(timeout: Duration = .seconds(10), poll: Duration = .milliseconds(50)) async throws {
        if try tryAcquire() { return }
        try touchHandoff()
        defer { clearHandoff() }
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            try await Task.sleep(for: poll)
            if try tryAcquire() { return }
        }
        if try tryAcquire() { return }
        throw FleetDirectoryLockError.viewerBusy
    }

    /// The owner's side, once it paused its sync and called `release()`: waits for the handoff to end (the
    /// marker gone or stale), then takes the lock back as soon as the command line lets go. False when `timeout`
    /// (nil: none) passes first or the task is cancelled; the owner then holds nothing and may try again.
    public func reacquireAfterHandoff(timeout: Duration? = nil, poll: Duration = .milliseconds(100)) async -> Bool {
        let clock = ContinuousClock()
        let deadline = timeout.map { clock.now + $0 }
        while !Task.isCancelled {
            if !handoffRequested(), (try? tryAcquire()) == true { return true }
            if let deadline, clock.now >= deadline { return false }
            do { try await Task.sleep(for: poll) } catch { return false }
        }
        return false
    }
}
