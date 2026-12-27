#if os(macOS)
public import Foundation
import Darwin
import DarkoCore
import ImageIO
import UniformTypeIdentifiers

/// What an explicit file action can put on the Mac's pasteboard.
public enum DarkoFilePasteboardContent: Sendable {
    case png(Data)
    case file(URL)
    case path(String)
}

/// Owns the open file and all disk I/O on its serial queue.
final class HostFileDropStore: @unchecked Sendable {
    private struct Incoming {
        let key: UUID
        let handle: FileHandle
        var url: URL
    }

    private static let partialPrefix = ".darko-drop-"
    private let queue = DispatchQueue(label: "darko.fileDrop.disk", qos: .utility)
    private var incoming: Incoming?
    private let folder: URL

    init(folder: URL) { self.folder = folder }

    func recoverAtLaunch() {
        queue.async {
            let files = try? FileManager.default.contentsOfDirectory(at: self.folder, includingPropertiesForKeys: nil)
            for file in files ?? [] where file.lastPathComponent.hasPrefix(Self.partialPrefix) && file.pathExtension == "part" {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    func prepare(_ offer: DarkoFileOffer, key: UUID, reply: @escaping @Sendable (DarkoFileState.Status) -> Void) {
        queue.async {
            do {
                let files = FileManager.default
                if !files.fileExists(atPath: self.folder.path) {
                    try files.createDirectory(at: self.folder, withIntermediateDirectories: false,
                                              attributes: [.posixPermissions: 0o700])
                }
                let values = try self.folder.resourceValues(forKeys: [.volumeAvailableCapacityKey])
                if let available = values.volumeAvailableCapacity, UInt64(max(0, available)) < offer.size {
                    return reply(.noSpace)
                }
                let url = self.folder.appendingPathComponent(Self.partialPrefix + key.uuidString + ".part")
                let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
                guard fd >= 0 else { return reply(errno == ENOSPC ? .noSpace : .failed) }
                self.incoming = Incoming(key: key, handle: FileHandle(fileDescriptor: fd, closeOnDealloc: true), url: url)
                reply(.receiving)
            } catch {
                reply(Self.status(error))
            }
        }
    }

    func write(_ bytes: [UInt8], key: UUID, reply: @escaping @Sendable (DarkoFileState.Status) -> Void) {
        queue.async {
            guard let incoming = self.incoming, incoming.key == key else { return }
            do {
                try incoming.handle.write(contentsOf: bytes)
                reply(.receiving)
            } catch {
                self.remove(key)
                reply(Self.status(error))
            }
        }
    }

    func finish(_ offer: DarkoFileOffer, key: UUID,
                reply: @escaping @Sendable (DarkoFileState.Status, URL?) -> Void) {
        queue.async {
            guard var incoming = self.incoming, incoming.key == key else { return }
            do {
                try incoming.handle.close()
                var values = URLResourceValues()
                values.quarantineProperties = [
                    "LSQuarantineType": "LSQuarantineTypeOtherDownload",
                    "LSQuarantineAgentName": "Darko Display"
                ]
                try incoming.url.setResourceValues(values)
                var number = 1
                while true {
                    let name = Self.name(for: offer.name, kind: offer.kind, number: number)
                    let destination = self.folder.appendingPathComponent(name)
                    if renamex_np(incoming.url.path, destination.path, UInt32(RENAME_EXCL)) == 0 {
                        incoming.url = destination
                        self.incoming = incoming
                        return reply(.saved, destination)
                    }
                    let error = errno
                    guard error == EEXIST else { return reply(error == ENOSPC ? .noSpace : .failed, nil) }
                    number += 1
                }
            } catch {
                reply(Self.status(error), nil)
            }
        }
    }

    /// Until main accepts a completed file, a lock or disconnect can still discard it.
    func release(_ key: UUID, keep: Bool = false) {
        queue.async {
            if keep {
                if self.incoming?.key == key { self.incoming = nil }
            } else {
                self.remove(key)
            }
        }
    }

    func read(_ url: URL, kind: DarkoFileOffer.Kind, action: DarkoFileAction.Action,
              reply: @escaping @Sendable (DarkoFileActionResult.Status, DarkoFilePasteboardContent?) -> Void) {
        queue.async(qos: .userInitiated) {
            guard FileManager.default.fileExists(atPath: url.path) else { return reply(.gone, nil) }
            if action == .copyPath { return reply(.ok, .path(Self.shellPath(url.path))) }
            guard kind == .image else { return reply(.ok, .file(url)) }
            let png = NSMutableData()
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil)
            else { return reply(.failed, nil) }
            if let image = Self.forPasteboard(source) {
                CGImageDestinationAddImage(destination, image, nil)
            } else {
                CGImageDestinationAddImageFromSource(destination, source, 0, nil)
            }
            guard CGImageDestinationFinalize(destination) else { return reply(.failed, nil) }
            reply(.ok, .png(png as Data))
        }
    }

    /// Larger than any screenshot. A 48-megapixel photo whole takes seconds to make into a PNG, and the saved file
    /// still has every pixel.
    private static let maxPasteboardSide = 4096

    /// A photo stored sideways with a note to turn it, turned (few apps read that note in a PNG), or a very large one
    /// made smaller. Nil: as it is.
    private static func forPasteboard(_ source: CGImageSource) -> CGImage? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let side = max(width, height)
        guard side > maxPasteboardSide || (properties[kCGImagePropertyOrientation] as? Int ?? 1) != 1 else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(side, maxPasteboardSide),
        ] as CFDictionary)
    }

    private func remove(_ key: UUID) {
        guard let incoming, incoming.key == key else { return }
        self.incoming = nil
        try? incoming.handle.close()
        try? FileManager.default.removeItem(at: incoming.url)
    }

    private static func status(_ error: any Error) -> DarkoFileState.Status {
        let error = error as NSError
        let outOfSpace = (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOSPC)) ||
            (error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError)
        return outOfSpace ? .noSpace : .failed
    }

    static func name(for offered: String, kind: DarkoFileOffer.Kind, number: Int = 1) -> String {
        let leaf = offered.split(separator: "/").last ?? ""
        let stripped = String(leaf.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && $0 != ":" && $0 != "/"
        }).drop(while: { $0 == "." })
        let fallback = kind == .image ? "photo" : "file"
        let leafName = stripped.isEmpty ? fallback : String(stripped)
        let suffix = number == 1 ? "" : " \(number)"
        let ext = (leafName as NSString).pathExtension
        let extensionWithDot = ext.isEmpty ? "" : "." + ext
        let stem = ext.isEmpty ? leafName : (leafName as NSString).deletingPathExtension
        let first = stem.unicodeScalars.first.map { String($0).utf8.count } ?? 0
        let limit = DarkoFileState.maxNameBytes - suffix.utf8.count
        let cappedExtension = utf8Prefix(extensionWithDot, limit: limit - first)
        let cappedStem = utf8Prefix(stem, limit: limit - cappedExtension.utf8.count)
        return (cappedStem.isEmpty ? utf8Prefix(fallback, limit: limit - cappedExtension.utf8.count) : cappedStem)
            + suffix + cappedExtension
    }

    private static func utf8Prefix(_ name: String, limit: Int) -> String {
        // Unicode scalars can be kept even when one combined character takes the whole budget.
        let bytes = name.utf8
        let end = bytes.index(bytes.startIndex, offsetBy: max(0, limit), limitedBy: bytes.endIndex) ?? bytes.endIndex
        var validEnd = end
        while validEnd < bytes.endIndex, bytes[validEnd] & 0xC0 == 0x80 { bytes.formIndex(before: &validEnd) }
        return String(decoding: bytes[..<validEnd], as: UTF8.self)
    }

    static func shellPath(_ path: String) -> String {
        let safe = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/_-.+@%=,"
        guard !path.allSatisfy({ safe.contains($0) }) else { return path }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
#endif
