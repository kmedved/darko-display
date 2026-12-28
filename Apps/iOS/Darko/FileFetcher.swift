// darko-display (MIT). Get from Mac: asks what is copied on the Mac, takes it once the person accepts it, and keeps it
// in the app's temporary folder until they share or save it, or dismiss it.
import DarkoCore
import DarkoViewerEngine
import Foundation
import Observation

@MainActor @Observable
final class FileFetcher {
    struct Offer: Equatable {
        let id: UInt32
        let name: String
        let size: UInt64
    }

    enum State: Equatable {
        case idle, asking
        case offered(Offer)
        case receiving(Offer, received: UInt64)
        case ready(URL)
        case notice(String)
    }

    /// Longer than the Mac takes to answer, unless it is waiting for someone at its own permission prompt.
    private static let patience: Duration = .seconds(20)

    private let session: DarkoViewerSession
    @ObservationIgnored private var seq: UInt16 = 0
    @ObservationIgnored private var file: FetchedFile?
    /// Bytes handed to `file`: the next part starts here.
    @ObservationIgnored private var queued: UInt64 = 0
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    private(set) var state = State.idle

    var hasBanner: Bool { state != .idle }

    init(session: DarkoViewerSession) {
        self.session = session
        FetchedFile.removeLeftovers()
        session.onFileCopied = { [weak self] in self?.answered($0) }
        session.onFileBytes = { [weak self] in self?.arrived($0) }
        session.onFileGetState = { [weak self] in self?.ended($0) }
    }

    /// Asks what is copied on the Mac. A file got before and not dismissed goes.
    func ask() {
        if case .receiving = state { return }
        clear()
        seq &+= 1
        guard session.requestCopiedFile(seq: seq) else { return state = .notice("The connection paused. Try again.") }
        state = .asking
        watch("Your Mac didn’t answer. If it’s asking to let Darko Host read a folder, allow it there and try again.")
    }

    private func answered(_ copied: DarkoFileCopied) {
        guard state == .asking, copied.seq == seq else { return }
        watchdog?.cancel()
        state = copied.status == .ready
            ? .offered(Offer(id: copied.id, name: FetchedFile.name(for: copied.name), size: copied.size))
            : .notice(Self.message(for: copied.status))
    }

    func accept() {
        guard case .offered(let offer) = state else { return }
        // Ready before the Mac hears of it: the bytes and the answers come on two streams.
        file = FetchedFile()
        queued = 0
        state = .receiving(offer, received: 0)
        guard session.getCopiedFile(offer.id) else { return fail("The connection paused. Try again.") }
        watchTransfer()
    }

    private func arrived(_ part: DarkoFileBytes) {
        guard case .receiving(let offer, _) = state, offer.id == part.id, let file else { return }
        guard part.offset == queued, UInt64(part.bytes.count) <= offer.size - queued else {
            return fail("The file couldn’t be received. Try again.")
        }
        queued += UInt64(part.bytes.count)
        let received = queued
        file.append(part.bytes) { [weak self] written in
            guard let self, self.file === file, case .receiving = self.state else { return }
            guard written else { return self.fail("This device couldn’t save the file. Check its free space.") }
            self.state = .receiving(offer, received: received)
            self.session.acknowledgeCopiedFile(offer.id, received: received)
            self.watchTransfer()
        }
    }

    private func ended(_ ended: DarkoFileGetState) {
        switch state {
        case .offered(let offer) where offer.id == ended.id:
            clear()
            state = .notice(Self.message(for: ended.status))
        case .receiving(let offer, let received) where offer.id == ended.id:
            guard ended.status == .sent, received == offer.size, let file else {
                return fail(Self.message(for: ended.status == .sent ? .failed : ended.status), tellHost: false)
            }
            watchdog?.cancel()
            file.finish(named: offer.name) { [weak self] url in
                guard let self, self.file === file, case .receiving = self.state else { return }
                guard let url else { return self.fail("This device couldn’t save the file. Try again.", tellHost: false) }
                self.state = .ready(url)
            }
        default: break
        }
    }

    /// Cancel, or Dismiss once it is over: whatever arrived goes.
    func dismiss() {
        switch state {
        case .offered(let offer), .receiving(let offer, _): session.cancelCopiedFile(offer.id)
        default: break
        }
        clear()
    }

    /// The app locked or left the foreground. A file already here stays.
    func interrupt(_ message: String) {
        switch state {
        case .asking, .offered, .receiving: fail(message)
        case .idle, .ready, .notice: break
        }
    }

    private func fail(_ message: String, tellHost: Bool = true) {
        switch state {
        case .offered(let offer), .receiving(let offer, _): if tellHost { session.cancelCopiedFile(offer.id) }
        default: break
        }
        clear()
        state = .notice(message)
    }

    private func clear() {
        watchdog?.cancel()
        file?.discard()
        file = nil
        state = .idle
    }

    private func watchTransfer() { watch("The connection stalled. Try again.") }

    /// `message`, when nothing more comes for `patience`.
    private func watch(_ message: String) {
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            do { try await Task.sleep(for: Self.patience) } catch { return }
            self?.fail(message)
        }
    }

    private static func message(for status: DarkoFileCopied.Status) -> String {
        switch status {
        case .nothing: "Copy a file or image on your Mac first."
        case .several: "Copy one file at a time on your Mac."
        case .folder: "Folders can’t be sent. Compress it on your Mac, then copy the archive."
        case .badSize: "Choose a file from 1 byte to 200 MB."
        case .denied: "macOS didn’t let Darko Host read that. Allow it in Privacy & Security on your Mac, then try again."
        case .locked: "Unlock your Mac and try again."
        case .notAllowed: "This connection can’t control the Mac."
        case .notOffered: "This Mac doesn’t send files."
        case .late: "The connection paused. Try again."
        case .busy: "Your Mac is already sending a file. Try again."
        case .ready, .failed: "Your Mac couldn’t send that. Try again."
        }
    }

    private static func message(for status: DarkoFileGetState.Status) -> String {
        switch status {
        case .gone: "That offer ran out. Get it from your Mac again."
        case .changed: "It changed on your Mac. Get it again."
        case .locked: "Your Mac locked. Unlock it and try again."
        case .notAllowed: "This connection can’t control the Mac."
        case .notOffered: "This Mac doesn’t send files."
        case .late: "The connection paused. Try again."
        case .sent, .failed: "Your Mac couldn’t send that. Try again."
        }
    }

    #if DEBUG
    /// Launch fakes: the banner in `state`, with no Mac.
    func applyFake(_ state: State) { self.state = state }
    #endif
}

/// One file as it arrives, in a folder of its own. All its disk work is on its serial queue, in order.
private final class FetchedFile: @unchecked Sendable {   // `handle` confined to `queue`
    private static let root = FileManager.default.temporaryDirectory.appendingPathComponent("FromMac", isDirectory: true)
    private static let leftoversRemoved: Void = { try? FileManager.default.removeItem(at: root) }()

    /// What an earlier run of the app left, once per launch: the app's windows share the folder.
    static func removeLeftovers() { _ = leftoversRemoved }

    private let queue = DispatchQueue(label: "darko.fileFetch.disk", qos: .userInitiated)
    private let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private var partial: URL { folder.appendingPathComponent(".partial") }
    private var handle: FileHandle?

    func append(_ bytes: Data, reply: @escaping @MainActor @Sendable (Bool) -> Void) {
        queue.async { [self] in
            var written = false
            do {
                if handle == nil {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try Data().write(to: partial)
                    handle = try FileHandle(forWritingTo: partial)
                }
                try handle?.write(contentsOf: bytes)
                written = true
            } catch {}
            DispatchQueue.main.async { [written] in reply(written) }
        }
    }

    /// Only a whole file gets its name.
    func finish(named name: String, reply: @escaping @MainActor @Sendable (URL?) -> Void) {
        queue.async { [self] in
            let url = folder.appendingPathComponent(name)
            var finished = false
            do {
                try handle?.close()
                handle = nil
                try FileManager.default.moveItem(at: partial, to: url)
                finished = true
            } catch {}
            DispatchQueue.main.async { [finished] in reply(finished ? url : nil) }
        }
    }

    func discard() {
        queue.async { [self] in
            try? handle?.close()
            handle = nil
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// The Mac's name for it, safe as a file name here.
    static func name(for offered: String) -> String {
        let leaf = offered.split(separator: "/").last ?? ""
        let kept = String(leaf.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .drop(while: { $0 == "." })
        return kept.isEmpty ? "File" : String(kept)
    }
}
