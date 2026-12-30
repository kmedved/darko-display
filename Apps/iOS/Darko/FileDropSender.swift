import CoreTransferable
import DarkoCore
import DarkoViewerEngine
import Foundation
import ImageIO
import Observation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
final class FileDropSender {
    static let selectionLimit = 20

    enum Progress: Equatable {
        case preparing
        case sending(received: UInt64, total: UInt64)
    }

    enum Receipt {
        case saved(id: UInt32, name: String)
        case notice(String)
    }

    private enum Selection {
        case photo(PhotosPickerItem)
        case file(URL)
        case shared(URL)
        case drop(Task<StagedDropFile, Error>)

        func stage() async throws -> StagedDropFile {
            switch self {
            case .drop(let load):
                return try await load.value
            case .photo(let item):
                guard let photo = try await item.loadTransferable(type: DropPhoto.self) else {
                    throw StagedDropFile.Failure.unreadable
                }
                return photo.file
            case .file(let url), .shared(let url):
                let shared: Bool = if case .shared = self { true } else { false }
                return try await Task.detached {
                    defer { if shared { StagedDropFile.removeInboxCopy(url) } }
                    return try StagedDropFile.copyDocument(url)
                }.value
            }
        }

        func discard() {
            if case .shared(let url) = self { Task.detached { StagedDropFile.removeInboxCopy(url) } }
            if case .drop(let load) = self { Task { try? await load.value.discard() } }
        }
    }

    private struct Sending {
        let id: UInt32
        let file: StagedDropFile
        let reader: FileDropReader
        var sent: UInt64 = 0
        var received: UInt64 = 0
    }

    private let session: DarkoViewerSession
    @ObservationIgnored private var queue: [Selection] = []
    @ObservationIgnored private var preparing: Task<Void, Never>?
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var sending: Sending?
    @ObservationIgnored private var id: UInt32 = 0
    @ObservationIgnored private var sequence: UInt16 = 0
    private var pendingAction: (UInt16, DarkoFileAction.Action)?
    /// The Mac hasn't answered the last Paste or Copy yet.
    var actionPending: Bool { pendingAction != nil }

    private(set) var waiting: [URL] = []
    private(set) var progress: Progress?
    private(set) var receipts: [Receipt] = []
    private(set) var receiptIndex = 0
    private(set) var receiptVersion = 0
    private(set) var resultTouched = false
    private(set) var actionNotice: String?

    var hasBanner: Bool { !waiting.isEmpty || progress != nil || !receipts.isEmpty }

    init(session: DarkoViewerSession) {
        self.session = session
        session.onFileState = { [weak self] in self?.answered($0) }
        session.onFileActionResult = { [weak self] in self?.actionAnswered($0) }
    }

    func sendPhotos(_ items: [PhotosPickerItem]) { enqueue(items.map(Selection.photo)) }
    func sendFiles(_ urls: [URL]) {
        guard urls.count <= Self.selectionLimit else {
            return record(.notice("Choose up to 20 files at a time."))
        }
        enqueue(urls.map(Selection.file))
    }

    /// Start every provider before onDrop returns, even though the sender processes files one at a time.
    func sendDroppedFiles(_ providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty, progress == nil else { return false }
        guard providers.count <= Self.selectionLimit else {
            record(.notice("Choose up to 20 files at a time."))
            return false
        }
        enqueue(providers.map { .drop(StagedDropFile.loadDrop($0)) })
        return true
    }

    func open(_ url: URL, sendNow: Bool) {
        guard url.isFileURL else { return }
        if sendNow {
            enqueue([.shared(url)])
        } else {
            waiting.append(url)
        }
    }

    func sendWaiting() {
        let selections = waiting.map(Selection.shared)
        waiting.removeAll()
        enqueue(selections)
    }

    func discardWaiting() {
        let discarded = waiting
        waiting.removeAll()
        Task.detached { for url in discarded { StagedDropFile.removeInboxCopy(url) } }
    }

    private func enqueue(_ selections: [Selection]) {
        guard !selections.isEmpty else { return }
        queue.append(contentsOf: selections)
        guard progress == nil else { return }
        dismissResult()
        startNext()
    }

    private func startNext() {
        guard !queue.isEmpty else {
            progress = nil
            return
        }
        let selection = queue.removeFirst()
        progress = .preparing
        preparing = Task { [weak self] in
            do {
                let file = try await selection.stage()
                guard !Task.isCancelled, let self else { file.discard(); return }
                self.preparing = nil
                self.offer(file)
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.preparing = nil
                self.record(.notice(StagedDropFile.message(for: error)))
                self.startNext()
            }
        }
    }

    private func offer(_ file: StagedDropFile) {
        id &+= 1
        let offer = DarkoFileOffer(id: id, size: file.size, kind: file.kind, name: file.name)
        sending = Sending(id: id, file: file, reader: FileDropReader(url: file.url))
        progress = .sending(received: 0, total: file.size)
        if !session.sendFileOffer(offer) { interrupt("The connection paused. Send the file again.") }
    }

    private func answered(_ state: DarkoFileState) {
        guard var transfer = sending, transfer.id == state.id else { return }
        switch state.status {
        case .receiving:
            guard state.received >= transfer.received, state.received <= transfer.sent else {
                return interrupt("The file couldn’t be sent. Try again.")
            }
            transfer.received = state.received
            sending = transfer
            progress = .sending(received: state.received, total: transfer.file.size)
            pump(transfer)
        case .saved:
            finishTransfer()
            record(.saved(id: state.id, name: state.name))
            startNext()
        case .locked, .notAllowed, .notOffered, .late, .busy:
            interrupt(Self.message(for: state.status), tellHost: false)
        case .tooBig, .noSpace, .cancelled, .failed:
            finishTransfer()
            record(.notice(Self.message(for: state.status)))
            startNext()
        }
    }

    private func pump(_ transfer: Sending) {
        let budget = Int(min(transfer.file.size - transfer.sent,
                             DarkoFileChunk.windowBytes - (transfer.sent - transfer.received)))
        guard budget > 0, reading == nil else { return }
        let reader = transfer.reader
        reading = Task { [weak self] in
            let bytes = try? await reader.read(count: budget)
            guard !Task.isCancelled, let self else { return }
            self.reading = nil
            guard let bytes, !bytes.isEmpty else { return self.interrupt("Couldn’t read the file. Try again.") }
            var offset = transfer.sent
            for start in stride(from: 0, to: bytes.count, by: DarkoFileChunk.maxBytes) {
                let end = min(start + DarkoFileChunk.maxBytes, bytes.count)
                let chunk = DarkoFileChunk(id: transfer.id, offset: offset, bytes: Array(bytes[start ..< end]))!
                guard self.session.sendFileChunk(chunk) else {
                    return self.interrupt("The connection ended. Send the file again.")
                }
                offset += UInt64(end - start)
            }
            self.sending?.sent = offset
            if let current = self.sending { self.pump(current) }
        }
    }

    private func finishTransfer() {
        sending?.file.discard()
        sending = nil
        reading?.cancel()
        reading = nil
    }

    func interrupt(_ message: String, tellHost: Bool = true) {
        guard progress != nil else { return }
        if tellHost, let sending { session.cancelFileDrop(sending.id) }
        finishTransfer()
        preparing?.cancel()
        preparing = nil
        let discarded = queue
        queue.removeAll()
        for selection in discarded { selection.discard() }
        progress = nil
        record(.notice(message))
    }

    func sessionEnded() {
        if progress != nil {
            receipts.removeAll()
            pendingAction = nil
            interrupt("The connection ended. Send the file again.")
        } else {
            receipts.removeAll { if case .saved = $0 { true } else { false } }
            receiptIndex = max(0, receipts.count - 1)
            pendingAction = nil
            actionNotice = nil
        }
    }

    func pickerFailed() { record(.notice("Couldn’t open the file. Try again.")) }

    func act(_ action: DarkoFileAction.Action, on id: UInt32) {
        resultTouched = true
        sequence &+= 1
        pendingAction = nil
        let request = DarkoFileAction(seq: sequence, id: id, action: action)
        if session.sendFileAction(request) {
            pendingAction = (sequence, action)
            actionNotice = nil
        } else {
            actionNotice = "The connection paused. Try again."
        }
    }

    private func actionAnswered(_ result: DarkoFileActionResult) {
        guard let (sequence, action) = pendingAction, sequence == result.seq else { return }
        pendingAction = nil
        actionNotice = switch result.status {
        case .ok: action == .paste ? "Paste sent to your Mac." : "Copied on your Mac."
        case .locked: "Unlock your Mac and try again."
        case .notAllowed: "This connection can’t control the Mac."
        case .notOffered: "This Mac doesn’t support that action."
        case .late: "That was interrupted. Try again."
        case .gone: "The file is no longer available on your Mac."
        case .noAccessibility:
            "Darko Host needs System & App Protection Override (Accessibility on older macOS) to paste."
        case .secureField: "Your Mac is in a secure text field."
        case .failed: "That action didn’t work. Try again."
        }
    }

    private func record(_ receipt: Receipt) {
        receipts.append(receipt)
        receiptIndex = receipts.count - 1
        actionNotice = nil
        resultTouched = false
        receiptVersion += 1
    }

    func touchResult() { resultTouched = true }

    func showReceipt(at index: Int) {
        receiptIndex = index
        resultTouched = true
        actionNotice = nil
        pendingAction = nil
    }

    func dismissResult() {
        receipts.removeAll()
        receiptIndex = 0
        actionNotice = nil
        pendingAction = nil
    }

    private static func message(for status: DarkoFileState.Status) -> String {
        switch status {
        case .locked: "Unlock your Mac and send the file again."
        case .notAllowed: "This connection can’t control the Mac."
        case .notOffered: "This Mac doesn’t accept files."
        case .tooBig: "Choose a file from 1 byte to 200 MB."
        case .noSpace: "Your Mac is out of space."
        case .busy: "Your Mac is already receiving a file. Try again."
        case .late: "The connection paused. Send the file again."
        case .cancelled: "Sending cancelled."
        case .failed, .receiving, .saved: "The file couldn’t be sent. Try again."
        }
    }
}

private actor FileDropReader {
    let url: URL
    private var handle: FileHandle?

    init(url: URL) { self.url = url }

    func read(count: Int) throws -> Data {
        if handle == nil { handle = try FileHandle(forReadingFrom: url) }
        return try handle?.read(upToCount: count) ?? Data()
    }
}

private struct StagedDropFile: Sendable {
    enum Failure: Error { case size, unreadable }

    let url: URL
    let name: String
    let size: UInt64
    let kind: DarkoFileOffer.Kind

    /// The provider deletes its temporary file when the callback returns. Copy it before resuming the queue.
    @MainActor static func loadDrop(_ provider: NSItemProvider) -> Task<Self, Error> {
        Task.immediate {
            try await withCheckedThrowingContinuation { continuation in
                provider.loadFileRepresentation(forTypeIdentifier: UTType.data.identifier) { @Sendable url, _ in
                    continuation.resume(with: Result {
                        guard let url else { throw Failure.unreadable }
                        return try copyDocument(url)
                    })
                }
            }
        }
    }

    static func copyDocument(_ url: URL) throws -> Self {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var coordinatorError: NSError?
        var result: Result<Self, any Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinatorError) { source in
            result = Result {
                let type = try source.resourceValues(forKeys: [.contentTypeKey]).contentType
                return try copy(source, name: url.lastPathComponent, kind: type?.conforms(to: .image) == true ? .image : .file)
            }
        }
        if let coordinatorError { throw coordinatorError }
        guard let result else { throw Failure.unreadable }
        return try result.get()
    }

    static func copyPhoto(_ url: URL) throws -> Self {
        _ = try size(of: url)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw Failure.unreadable }
        let type = CGImageSourceGetType(source) as String?
        if type == UTType.jpeg.identifier || type == UTType.png.identifier {
            let ext = type == UTType.png.identifier ? "png" : "jpg"
            let name = url.deletingPathExtension().lastPathComponent + "." + ext
            return try copy(url, name: name, kind: .image)
        }
        let name = url.deletingPathExtension().lastPathComponent + ".png"
        return try stage(name: name, kind: .image) { temporary in
            guard let destination = CGImageDestinationCreateWithURL(temporary as CFURL, UTType.png.identifier as CFString,
                                                                    1, nil) else { throw Failure.unreadable }
            CGImageDestinationAddImageFromSource(destination, source, 0, nil)
            guard CGImageDestinationFinalize(destination) else { throw Failure.unreadable }
        }
    }

    private static func copy(_ url: URL, name: String, kind: DarkoFileOffer.Kind) throws -> Self {
        _ = try size(of: url)
        return try stage(name: name, kind: kind) { try FileManager.default.copyItem(at: url, to: $0) }
    }

    private static func stage(name: String, kind: DarkoFileOffer.Kind, write: (URL) throws -> Void) throws -> Self {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try write(url)
            return Self(url: url, name: name, size: try size(of: url), kind: kind)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private static func size(of url: URL) throws -> UInt64 {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize else { throw Failure.unreadable }
        guard DarkoFileOffer.sizeRange.contains(UInt64(size)) else { throw Failure.size }
        return UInt64(size)
    }

    func discard() {
        let url = url
        Task.detached { try? FileManager.default.removeItem(at: url) }
    }

    static func removeInboxCopy(_ url: URL) {
        let inbox = URL.documentsDirectory.appendingPathComponent("Inbox", isDirectory: true).standardizedFileURL
        if url.deletingLastPathComponent().standardizedFileURL.path == inbox.path {
            try? FileManager.default.removeItem(at: url)
        }
    }

    static func message(for error: any Error) -> String {
        if case .size? = error as? Failure { return "Choose a file from 1 byte to 200 MB." }
        return "Couldn’t open the file. Try again."
    }
}

private struct DropPhoto: Transferable {
    let file: StagedDropFile

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            Self(file: try StagedDropFile.copyPhoto(received.file))
        }
    }
}
