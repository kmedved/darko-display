// Darko Viewer: the running Viewer's half of the fleet handoff (DEC-05 / DEC-06; FleetDirectoryLock.swift,
// ViewerFleetCLI.swift). The Viewer owns the saved-Mac directory while it syncs: it holds `directory.lock` from before
// its backend starts until it quits. The fleet command line asks for it with a `fleet-handoff` marker; the Viewer then
// pauses its sync (`CloudHostDirectory.pauseForHandoff`: a live session and the connect window are untouched), lets
// go, waits off the main thread for the command line to finish, takes the lock back, and reloads everything from the
// files (`resumeFromHandoff`, the pins), never writing its older copy back. Your Macs updates live.
//
// The folder is watched with a vnode source and a 250 ms look (an event can be missed); the same look reloads
// `known_host_keys` when another process changed it (`pins forget`), so the next dial uses the pins on disk.

import AppKit
import DarkoSync
import Foundation
import GlassActTransport

@MainActor
final class DirectoryHandoffCoordinator {
    private let ownerLock: DirectoryOwnerLock
    private let backend: any HostDirectoryBackend
    private let folder: URL
    /// The directory changed under the model (a resume): it reads the backend again.
    private let onReload: @MainActor () -> Void
    private let log: @MainActor (String) -> Void
    private weak var app: (any ViewerAppControls)?
    private var source: (any DispatchSourceFileSystemObject)?
    private var timer: Timer?
    private var terminateObserver: (any NSObjectProtocol)?
    private var handingOff = false
    private var stopped = false
    private var pinsModified: Date?

    init(store: HostDirectoryStore, backend: any HostDirectoryBackend, onReload: @escaping @MainActor () -> Void,
         log: @escaping @MainActor (String) -> Void = { print("darko-viewer: \($0)") }) {
        ownerLock = DirectoryOwnerLock(store: store)
        self.backend = backend
        folder = store.url.deletingLastPathComponent()
        self.onReload = onReload
        self.log = log
    }

    /// This Viewer holds the directory and isn't handing it over: its sync may run, and the model may write to it
    /// (`HostDirectoryModel` writes nothing otherwise: the backend's copy predates the command line's edits).
    var ownsDirectory: Bool { ownerLock.isHeld && !handingOff }

    /// At launch: takes the owner lock (waiting while a command line holds it), then starts the backend's sync, and
    /// watches for handoff requests. The lock goes at Quit.
    func start(app: any ViewerAppControls) async {
        self.app = app
        pinsModified = Self.modified(ViewerFleetFiles.knownHostsURL)
        watch()
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
        if (try? ownerLock.tryAcquire()) != true {
            log("fleet: the saved Macs are held by the fleet command line; syncing once it's done")
            guard await reacquire() else { return }
            reloadFromDisk() // the command line may have changed the file while this Viewer waited
        }
        await backend.start()
        onReload()
    }

    /// Quit: stops watching and lets go of the lock (the process ending would too).
    func stop() {
        stopped = true
        source?.cancel()
        source = nil
        timer?.invalidate()
        timer = nil
        ownerLock.release()
    }

    private func watch() {
        let fd = open(folder.path(percentEncoded: false), O_EVTONLY)
        if fd >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                                                                   eventMask: [.write, .rename, .delete, .link],
                                                                   queue: .main)
            source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.check() } }
            source.setCancelHandler { close(fd) }
            source.resume()
            self.source = source
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
    }

    private func check() {
        guard !stopped else { return }
        let modified = Self.modified(ViewerFleetFiles.knownHostsURL)
        if modified != pinsModified {
            pinsModified = modified
            app?.knownHosts.reloadFromDisk()
        }
        guard !handingOff, ownerLock.isHeld, ownerLock.handoffRequested() else { return }
        handingOff = true
        Task { await handOff() }
    }

    /// Pause, let go, wait, take back, reload.
    private func handOff() async {
        defer { handingOff = false }
        log("fleet: handing the saved Macs to the fleet command line")
        if let cloud = backend as? CloudHostDirectory { await cloud.pauseForHandoff() }
        ownerLock.release()
        guard await reacquire() else { return }
        do {
            if let cloud = backend as? CloudHostDirectory {
                try await cloud.resumeFromHandoff()
            } else if let local = backend as? LocalHostDirectory {
                try local.reloadFromDisk()
            }
        } catch {
            log("fleet: the saved Macs couldn't be read back after the handoff: \(error.localizedDescription)")
        }
        app?.knownHosts.reloadFromDisk()
        pinsModified = Self.modified(ViewerFleetFiles.knownHostsURL)
        handingOff = false // the model's edits are fenced on `ownsDirectory`: open before it reloads
        onReload()
        log("fleet: took the saved Macs back")
    }

    /// Waits off the main thread until the command line is done and the lock is this Viewer's again (in 30 s turns,
    /// for as long as it takes). False only when the Viewer is quitting.
    private func reacquire() async -> Bool {
        let lock = ownerLock
        while !stopped {
            if await Task.detached(operation: { await lock.reacquireAfterHandoff(timeout: .seconds(30)) }).value {
                return true
            }
            log("fleet: still waiting for the fleet command line to let go of the saved Macs")
        }
        return false
    }

    /// The backend takes the file as it is (a local directory; a CloudKit one isn't running yet here).
    private func reloadFromDisk() {
        do {
            if let cloud = backend as? CloudHostDirectory {
                try cloud.reloadFromDisk()
            } else if let local = backend as? LocalHostDirectory {
                try local.reloadFromDisk()
            }
        } catch {
            log("fleet: the saved Macs couldn't be read: \(error.localizedDescription)")
        }
        app?.knownHosts.reloadFromDisk()
    }

    private static func modified(_ url: URL) -> Date? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
        return attributes?[.modificationDate] as? Date
    }
}
