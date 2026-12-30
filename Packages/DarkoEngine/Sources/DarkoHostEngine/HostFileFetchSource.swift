#if os(macOS)
public import Foundation
import Darwin
import DarkoCore
import ImageIO
import UniformTypeIdentifiers

/// The Mac's clipboard as the Host app reads it for Get from Mac: the one thing copied, and the pasteboard's change
/// count, which ties an offer to that copy.
public struct DarkoCopiedItem: Sendable {
    public enum Content: Sendable {
        case nothing
        /// More than one file.
        case several
        /// macOS doesn't let the Host read the clipboard.
        case denied
        case file(URL)
        /// Image data in any format ImageIO reads (a screenshot copied without a file).
        case image(Data)
    }

    public let changeCount: Int
    public let content: Content

    public init(changeCount: Int, content: Content) {
        self.changeCount = changeCount
        self.content = content
    }
}

/// Holds the one item offered to the Viewer, open, on its own serial queue: opening a file in a protected folder can
/// wait for someone to answer macOS's prompt.
final class HostFileFetchSource: @unchecked Sendable {   // `held` confined to `queue`
    struct Item: Sendable {
        let name: String
        let size: UInt64
        let kind: DarkoFileOffer.Kind
    }

    private enum Bytes {
        /// The file as it was when it was offered: replacing it leaves this handle on the old one, and writing to it
        /// changes `stamp`.
        case file(FileHandle, stamp: Stamp)
        case data(Data)
    }

    private struct Stamp: Equatable {
        let size: Int64
        let seconds: Int
        let nanoseconds: Int
    }

    private let queue = DispatchQueue(label: "darko.fileFetch.disk", qos: .utility)
    private var held: (key: UUID, bytes: Bytes)?

    /// Opens the item and keeps it as `key`'s, in place of any before it.
    func open(_ content: DarkoCopiedItem.Content, key: UUID,
              reply: @escaping @Sendable (DarkoFileCopied.Status, Item?) -> Void) {
        queue.async {
            self.held = nil
            switch content {
            case .nothing: reply(.nothing, nil)
            case .several: reply(.several, nil)
            case .denied: reply(.denied, nil)
            case .file(let url): self.openFile(url, key: key, reply: reply)
            case .image(let data):
                guard let png = Self.png(data) else { return reply(.failed, nil) }
                guard DarkoFileOffer.sizeRange.contains(UInt64(png.count)) else { return reply(.badSize, nil) }
                self.held = (key, .data(png))
                reply(.ready, Item(name: "Copied Image.png", size: UInt64(png.count), kind: .image))
            }
        }
    }

    private func openFile(_ url: URL, key: UUID, reply: (DarkoFileCopied.Status, Item?) -> Void) {
        // Without O_NONBLOCK a copied named pipe would never open.
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            return reply(errno == EPERM || errno == EACCES ? .denied : errno == ENOENT ? .nothing : .failed, nil)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { return reply(.failed, nil) }
        // A package (an app, a Pages document) is a folder too.
        guard info.st_mode & S_IFMT == S_IFREG else { return reply(.folder, nil) }
        guard info.st_size > 0, DarkoFileOffer.sizeRange.contains(UInt64(info.st_size)) else {
            return reply(.badSize, nil)
        }
        let isImage = UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
        held = (key, .file(handle, stamp: Self.stamp(info)))
        reply(.ready, Item(name: url.lastPathComponent, size: UInt64(info.st_size), kind: isImage ? .image : .file))
    }

    /// `count` bytes at `offset` (inside the item), or nil when they can't all be read.
    func read(offset: UInt64, count: Int, key: UUID, reply: @escaping @Sendable (Data?) -> Void) {
        queue.async {
            guard let held = self.held, held.key == key else { return reply(nil) }
            switch held.bytes {
            case .data(let data):
                let start = data.startIndex + Int(offset)
                reply(start + count <= data.endIndex ? data.subdata(in: start ..< start + count) : nil)
            case .file(let handle, _):
                var bytes = Data()
                do {
                    try handle.seek(toOffset: offset)
                    while bytes.count < count, let more = try handle.read(upToCount: count - bytes.count),
                          !more.isEmpty {
                        bytes.append(more)
                    }
                } catch {
                    return reply(nil)
                }
                reply(bytes.count == count ? bytes : nil)
            }
        }
    }

    /// Whether the item is still what was offered (nothing wrote to the file since).
    func isUnchanged(key: UUID, reply: @escaping @Sendable (Bool) -> Void) {
        queue.async {
            guard let held = self.held, held.key == key else { return reply(false) }
            guard case .file(let handle, let stamp) = held.bytes else { return reply(true) }
            var info = stat()
            reply(fstat(handle.fileDescriptor, &info) == 0 && Self.stamp(info) == stamp)
        }
    }

    func close(_ key: UUID) {
        queue.async { if self.held?.key == key { self.held = nil } }
    }

    private static func stamp(_ info: stat) -> Stamp {
        Stamp(size: info.st_size, seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
    }

    /// The image as a PNG: `data` itself when it is one.
    private static func png(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 else {
            return nil
        }
        if CGImageSourceGetType(source) as String? == UTType.png.identifier { return data }
        let png = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImageFromSource(destination, source, 0, nil)
        return CGImageDestinationFinalize(destination) ? png as Data : nil
    }
}
#endif
