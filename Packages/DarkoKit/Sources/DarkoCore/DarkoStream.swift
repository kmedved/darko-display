// The TLVs of darko-display's two Host-opened streams: `type u8 · length LEB128 (at most 4 bytes) · body` (Glass Act's
// framing), with a 64 KiB body cap. The darko stream (first byte 0xDA) carries audio. The All Screens snapshots (`0x10
// OVERVIEW_THUMB`, 8 KiB chunks), the Mac menus and app lists too large to go inline on control (`0x20 MENU_TREE`,
// `0x21 APP_LIST`) and a file from the Mac (`0x30 FILE_BYTES`) ride only the bulk stream (first byte 0xDB, Glass Act's `QUICTransport.darkoBulkPreamble`) at bulk
// priority, so a 30–40 KB picture stalls neither the control stream an edge-crossing waits on nor the audio. Each
// stream gets its own `DarkoStreamDeframer`. Pure: audio bodies are handed on as bytes (`AudioStreamMessage.parseBody`
// lives in DarkoAudio).
import Foundation

/// Darko stream TLV types.
public enum DarkoStreamType: UInt8, Sendable, CaseIterable {
    case audioFormat = 0x01
    case audioPackets = 0x02
    case overviewThumb = 0x10
    /// A `MENUBAR_TREE` too large to go inline (bulk stream only): the same payload as `DARKO_EXT 0x61`
    /// (`DarkoMenuBarTree.decode(body:)`), at most 60 KiB, under the 64 KiB body cap.
    case menuTree = 0x20
    /// An `APP_LIST` too large to go inline, likewise: the same payload as `DARKO_EXT 0x83`
    /// (`DarkoAppList.decode(body:)`).
    case appList = 0x21
    /// Part of the item the Viewer accepted from the Mac's clipboard (`DarkoFileBytes`; bulk stream only).
    case fileBytes = 0x30
}

public enum DarkoStream {
    /// The largest body any reader takes (Glass Act's and DarkoAudio's `maxBodyLength`).
    public static let maxBodyLength = 65_536
    /// LEB128 length bytes at most.
    public static let maxVarintBytes = 4

    /// One whole TLV. Nil for a body over `maxBodyLength`, which no reader would take.
    public static func encodeTLV(type: UInt8, body: Data) -> Data? {
        guard body.count <= maxBodyLength else { return nil }
        var w = DarkoByteWriter()
        w(type)
        w.varint(UInt32(body.count))
        return Data(w.bytes) + body
    }
}

// MARK: - Deframer

/// Splits one darko (0xDA) or bulk (0xDB) stream into `(type, body)` TLVs, whatever their type, across arbitrary read
/// boundaries. A fifth length byte or a body over 64 KiB is malformed: the stream is out of step, so the deframer
/// stops (`isMalformed`) until `reset()` (the stream reset or a new one opened). The caller routes each type.
public struct DarkoStreamDeframer: Sendable {
    private var buffer: [UInt8] = []
    private var readOffset = 0
    public private(set) var isMalformed = false

    public init() {}

    /// Bytes buffered and not yet framed.
    public var pendingByteCount: Int { buffer.count - readOffset }

    public mutating func append(_ data: some Sequence<UInt8>) {
        guard !isMalformed else { return }
        buffer.append(contentsOf: data)
    }

    /// The next whole TLV, or nil when more bytes are needed (or the stream is malformed).
    public mutating func next() -> (type: UInt8, body: Data)? {
        guard !isMalformed, readOffset < buffer.count else { return nil }
        let type = buffer[readOffset]
        var length = 0
        var lengthBytes = 0
        while true {
            let i = readOffset + 1 + lengthBytes
            guard i < buffer.count else { return nil }
            let b = buffer[i]
            length |= Int(b & 0x7F) << (7 * lengthBytes)
            lengthBytes += 1
            if b & 0x80 == 0 { break }
            if lengthBytes == DarkoStream.maxVarintBytes { return fail() }
        }
        guard length <= DarkoStream.maxBodyLength else { return fail() }
        let start = readOffset + 1 + lengthBytes
        let end = start + length
        guard end <= buffer.count else { return nil }
        let body = Data(buffer[start ..< end])
        readOffset = end
        compact()
        return (type, body)
    }

    /// Every whole TLV buffered now.
    public mutating func drain() -> [(type: UInt8, body: Data)] {
        var out: [(type: UInt8, body: Data)] = []
        while let frame = next() { out.append(frame) }
        return out
    }

    /// A new stream: everything buffered is dropped and a malformed state cleared.
    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
        readOffset = 0
        isMalformed = false
    }

    private mutating func fail() -> (type: UInt8, body: Data)? {
        isMalformed = true
        buffer.removeAll(keepingCapacity: false)
        readOffset = 0
        return nil
    }

    private mutating func compact() {
        if readOffset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            readOffset = 0
        } else if readOffset > 4096 {
            buffer.removeFirst(readOffset)
            readOffset = 0
        }
    }
}

// MARK: - 0x10 OVERVIEW_THUMB

/// One `0x10 OVERVIEW_THUMB` chunk: a 27-byte header, `seq u16 · displayID u32 · chunkIndex u16 · chunkCount u16 ·
/// totalBytes u32 · width u16 · height u16 · format u8 · capturedAtUS u64`, then 1…8192 bytes of the encoded image.
/// Bounds: `totalBytes` 1…512 KiB and no more than `chunkCount × 8192`, `chunkCount` 1…64, `chunkIndex` below it,
/// width and height 1…1024.
public struct OverviewThumbChunk: Equatable, Sendable {
    public static let headerLength = 27
    public static let maxChunkBytes = 8192
    public static let maxTotalBytes: UInt32 = 512 * 1024
    public static let maxChunkCount: UInt16 = 64
    public static let dimensionRange: ClosedRange<UInt16> = 1 ... 1024

    public var seq: UInt16
    public var displayID: UInt32
    public var chunkIndex: UInt16
    public var chunkCount: UInt16
    public var totalBytes: UInt32
    public var width: UInt16
    public var height: UInt16
    public var format: OverviewImageFormat
    /// The Host's capture time, microseconds (its own clock; for ordering and age display only).
    public var capturedAtUS: UInt64
    public var data: Data

    /// Nil when any bound above is broken.
    public init?(seq: UInt16, displayID: UInt32, chunkIndex: UInt16, chunkCount: UInt16, totalBytes: UInt32,
                 width: UInt16, height: UInt16, format: OverviewImageFormat, capturedAtUS: UInt64, data: Data) {
        guard (1 ... Self.maxChunkCount).contains(chunkCount), chunkIndex < chunkCount,
              (1 ... Self.maxTotalBytes).contains(totalBytes),
              UInt64(totalBytes) <= UInt64(chunkCount) * UInt64(Self.maxChunkBytes),
              Self.dimensionRange.contains(width), Self.dimensionRange.contains(height),
              (1 ... Self.maxChunkBytes).contains(data.count), UInt64(data.count) <= UInt64(totalBytes) else {
            return nil
        }
        self.seq = seq
        self.displayID = displayID
        self.chunkIndex = chunkIndex
        self.chunkCount = chunkCount
        self.totalBytes = totalBytes
        self.width = width
        self.height = height
        self.format = format
        self.capturedAtUS = capturedAtUS
        self.data = data
    }

    /// An encoded image cut into chunks (Host side). Nil when the image breaks a bound.
    public static func chunks(of image: Data, seq: UInt16, displayID: UInt32, width: UInt16, height: UInt16,
                              format: OverviewImageFormat, capturedAtUS: UInt64) -> [OverviewThumbChunk]? {
        guard !image.isEmpty, image.count <= Int(maxTotalBytes) else { return nil }
        let count = (image.count + maxChunkBytes - 1) / maxChunkBytes
        var out: [OverviewThumbChunk] = []
        for i in 0 ..< count {
            let lo = image.startIndex + i * maxChunkBytes
            let hi = min(lo + maxChunkBytes, image.endIndex)
            guard let c = OverviewThumbChunk(seq: seq, displayID: displayID, chunkIndex: UInt16(i),
                                             chunkCount: UInt16(count), totalBytes: UInt32(image.count),
                                             width: width, height: height, format: format,
                                             capturedAtUS: capturedAtUS, data: image.subdata(in: lo ..< hi)) else {
                return nil
            }
            out.append(c)
        }
        return out
    }

    public func encodeBody() -> Data {
        var w = DarkoByteWriter()
        w(seq, displayID, chunkIndex, chunkCount, totalBytes, width, height, format, capturedAtUS)
        return Data(w.bytes) + data
    }

    /// The whole TLV (type 0x10). A chunk is at most 27 + 8192 bytes, far below the 64 KiB cap.
    public func encodeTLV() -> Data {
        DarkoStream.encodeTLV(type: DarkoStreamType.overviewThumb.rawValue, body: encodeBody()) ?? Data()
    }

    /// Nil for a short header, a bound broken, or an unknown format. Every byte after the header is image data.
    public static func decode(body: Data) -> OverviewThumbChunk? {
        var r = DarkoByteReader([UInt8](body)[...])
        return try? OverviewThumbChunk(seq: r(), displayID: r(), chunkIndex: r(), chunkCount: r(), totalBytes: r(),
                                       width: r(), height: r(), format: r(), capturedAtUS: r(), data: Data(r.rest()))
    }
}

// MARK: - Assembler

/// Puts `OVERVIEW_THUMB` chunks back together. The Host sends one thumbnail at a time, chunk after chunk on an ordered
/// stream, so there is at most one partial: chunk 0 starts it, and every later chunk must be the next of the same
/// thumbnail. Anything else drops it, as a stream reset does (`reset()`).
public struct OverviewThumbAssembler: Sendable {
    /// A whole snapshot, ready to decode (the caller still checks the image's own type and size before decoding).
    public struct Thumbnail: Equatable, Sendable {
        public var seq: UInt16
        public var displayID: UInt32
        public var width: UInt16
        public var height: UInt16
        public var format: OverviewImageFormat
        public var image: Data
    }

    private var partial: (first: OverviewThumbChunk, received: UInt16, image: Data)?
    /// Thumbnails dropped before they were whole.
    public private(set) var dropCount = 0

    public init() {}

    /// The whole thumbnail when this was its last chunk.
    public mutating func receive(_ chunk: OverviewThumbChunk) -> Thumbnail? {
        if chunk.chunkIndex == 0 {
            reset()
            partial = (chunk, 0, Data(capacity: Int(chunk.totalBytes)))
        }
        guard var current = partial else { return nil } // its start was missed
        partial = nil
        var expected = current.first
        expected.chunkIndex = current.received
        expected.data = chunk.data
        current.image.append(chunk.data)
        current.received += 1
        let isLast = current.received == chunk.chunkCount
        let size = current.image.count, total = Int(chunk.totalBytes)
        guard chunk == expected, isLast ? size == total : size < total else {
            dropCount += 1
            return nil
        }
        guard isLast else {
            partial = current
            return nil
        }
        return Thumbnail(seq: chunk.seq, displayID: chunk.displayID, width: chunk.width, height: chunk.height,
                         format: chunk.format, image: current.image)
    }

    public mutating func reset() {
        if partial != nil { dropCount += 1 }
        partial = nil
    }
}
