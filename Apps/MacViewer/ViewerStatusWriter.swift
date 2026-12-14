// Darko Viewer: `viewer-status.json` for the fleet command line (DEC-05 / DEC-06; ViewerFleetCLI.swift), in the
// container's `Darko Display` folder: the session and the saved Macs as allowlisted diagnostics, with this process's
// PID (which proves the Viewer is running). Written at launch, at each session's start and end and on demand, every
// 5 s while a session is live, and removed at Quit. 0600, replaced whole.

import AppKit
import DarkoCore
import Foundation

@MainActor
final class ViewerStatusWriter {
    private let session: @MainActor () -> RedactedDiagnostics.Session
    private let directory: @MainActor () -> RedactedDiagnostics.Directory
    private var timer: Timer?
    private var pending = false
    private var stopped = false
    private var terminateObserver: (any NSObjectProtocol)?

    init(session: @escaping @MainActor () -> RedactedDiagnostics.Session,
         directory: @escaping @MainActor () -> RedactedDiagnostics.Directory) {
        self.session = session
        self.directory = directory
    }

    func start() {
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
        write()
    }

    /// A session started: written now, then every 5 s until it ends.
    func sessionStarted() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.write() }
        }
        poke()
    }

    func sessionEnded() {
        timer?.invalidate()
        timer = nil
        poke()
    }

    /// Something changed: written on the next main turn (once, however many pokes came).
    func poke() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.pending = false
                self?.write()
            }
        }
    }

    private func stop() {
        stopped = true
        timer?.invalidate()
        timer = nil
        try? FileManager.default.removeItem(at: ViewerFleetFiles.statusURL)
    }

    private func write() {
        guard !stopped else { return }
        let status = ViewerFleetFiles.Status(pid: getpid(), updatedAt: Date(), build: ViewerFleetFiles.buildStamp,
                                             session: session(), directory: directory())
        try? FleetFiles.writeJSON(status, to: ViewerFleetFiles.statusURL)
    }
}
