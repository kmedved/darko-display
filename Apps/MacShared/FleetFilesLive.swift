// darko-display (MIT). How a running Mac app follows and answers the fleet command line through its data folder: a
// watch on the folder, and the status file the command line reads.

import DarkoCore
import Foundation

/// Runs `onChange` on the main thread when a file in a folder is made, replaced by a rename or removed, and every few
/// seconds besides: a file rewritten in place changes no folder entry.
@MainActor
final class FolderWatcher {
    static let fallbackInterval: TimeInterval = 3

    private var source: (any DispatchSourceFileSystemObject)?
    private let timer: Timer

    init(_ folder: URL, onChange: @escaping @MainActor () -> Void) {
        timer = Timer.scheduledTimer(withTimeInterval: Self.fallbackInterval, repeats: true) { _ in
            MainActor.assumeIsolated { onChange() }
        }
        timer.tolerance = 1
        let fd = open(folder.path(percentEncoded: false), O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        source.setEventHandler { MainActor.assumeIsolated { onChange() } }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
    }

    func stop() {
        source?.cancel()
        source = nil
        timer.invalidate()
    }
}

/// Keeps one status file current: the value is made on the main thread, then encoded and written on a queue of its
/// own (0600, replaced whole).
@MainActor
final class StatusFileWriter<Status: Encodable & Sendable> {
    private let url: URL
    private let make: @MainActor () -> Status?
    private let queue = DispatchQueue(label: "app.darko-display.status-file", qos: .utility)
    private var timer: Timer?
    private var pending = false
    private var stopped = false

    init(_ url: URL, make: @escaping @MainActor () -> Status?) {
        self.url = url
        self.make = make
    }

    /// Written now, then this often (nil: only when poked).
    func write(every interval: TimeInterval?) {
        timer?.invalidate()
        timer = interval.map { interval in
            Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.write() }
            }
        }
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

    /// Quit: the file goes, after any write under way, so nothing reads an app that isn't there.
    func stop() {
        stopped = true
        timer?.invalidate()
        queue.sync {}
        try? FileManager.default.removeItem(at: url)
    }

    private func write() {
        guard !stopped, let status = make() else { return }
        queue.async { [url] in try? FleetFiles.writeJSON(status, to: url) }
    }
}
