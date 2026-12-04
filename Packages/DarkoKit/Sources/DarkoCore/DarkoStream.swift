// The TLVs of darko-display's two Host-opened streams (extras blueprint §1.3). The darko stream (first byte 0xDA)
// carries audio since M1 (`0x01 AUDIO_FORMAT`, `0x02 AUDIO_PACKETS`). The All Screens snapshots (`0x10
// OVERVIEW_THUMB`, 8 KiB chunks) ride only the dedicated bulk stream (first byte 0xDB, Glass Act's
// `QUICTransport.darkoBulkPreamble`, DESIGN §15) at bulk priority: the Viewer reads it through
// `onDarkoBulkStream` / `onDarkoBulkStreamReset`, never through the 0xDA audio stream's callbacks, so a 30–40 KB
// picture stalls neither the control stream an edge-crossing waits on nor the audio. M3 adds `0x20 MENU_TREE` on
// the bulk stream: a Mac menu too large to go inline on control (over 8 KiB). Both streams use the same
// framing, Glass Act's TLV: `type u8 · length LEB128 (at most 4 bytes) · body`, with a 64 KiB body cap; each stream
// gets its own `DarkoStreamDeframer`. Pure: audio bodies are handed on as bytes (`AudioStreamMessage.parseBody`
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
        w.u8(type)
        w.varint(UInt32(body.count))
        var out = Data(w.bytes)
        out.append(body)
        return out
    }
}

// MARK: - Deframer

/// Splits one darko (0xDA) or bulk (0xDB) stream into `(type, body)` TLVs, whatever their type, across arbitrary read
/// boundaries. A fifth length byte or a body over 64 KiB is malformed: the stream is out of step, so the deframer
/// stops (`isMalformed`) until `reset()` (the stream reset or a new one opened). Replaces `AudioStreamDeframer` at the
/// stream feeder; the caller routes each type.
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
        w.u16(seq)
        w.u32(displayID)
        w.u16(chunkIndex)
        w.u16(chunkCount)
        w.u32(totalBytes)
        w.u16(width)
        w.u16(height)
        w.u8(format.rawValue)
        w.u64(capturedAtUS)
        var out = Data(w.bytes)
        out.append(data)
        return out
    }

    /// The whole TLV (type 0x10). A chunk is at most 27 + 8192 bytes, far below the 64 KiB cap.
    public func encodeTLV() -> Data {
        DarkoStream.encodeTLV(type: DarkoStreamType.overviewThumb.rawValue, body: encodeBody()) ?? Data()
    }

    /// Nil for a short header, a bound broken, or an unknown format. Every byte after the header is image data.
    public static func decode(body: Data) -> OverviewThumbChunk? {
        let bytes = [UInt8](body)
        var r = DarkoByteReader(bytes[...])
        guard let seq = r.u16(), let id = r.u32(), let index = r.u16(), let count = r.u16(), let total = r.u32(),
              let w = r.u16(), let h = r.u16(), let f = r.u8(), let format = OverviewImageFormat(rawValue: f),
              let at = r.u64() else { return nil }
        return OverviewThumbChunk(seq: seq, displayID: id, chunkIndex: index, chunkCount: count, totalBytes: total,
                                  width: w, height: h, format: format, capturedAtUS: at,
                                  data: Data(bytes[headerLength...]))
    }
}

// MARK: - Assembler

/// Puts `OVERVIEW_THUMB` chunks back together, per `(seq, displayID)`. Chunks arrive in order on the bulk stream, so
/// each must be the next index with the same header; anything else drops that thumbnail. A partial thumbnail is
/// dropped when the stream resets (`reset()`), when a newer `seq` starts (serial-number order, so the 16-bit counter
/// may wrap), or when no chunk for it has come for `timeout` seconds (injected clock: `now` is passed in). Chunks of
/// an older `seq` are ignored.
public struct OverviewThumbAssembler: Sendable {
    public static let timeout: TimeInterval = 5
    /// At most this many thumbnails in progress at once (one per display of the current `seq`).
    public static let maxPartials = 8

    public struct Key: Hashable, Sendable {
        public var seq: UInt16
        public var displayID: UInt32
        public init(seq: UInt16, displayID: UInt32) {
            self.seq = seq
            self.displayID = displayID
        }
    }

    /// A whole snapshot, ready to decode (the caller still checks the image's own type and size before decoding).
    public struct Thumbnail: Equatable, Sendable {
        public var seq: UInt16
        public var displayID: UInt32
        public var width: UInt16
        public var height: UInt16
        public var format: OverviewImageFormat
        public var capturedAtUS: UInt64
        public var image: Data
    }

    /// Why a partial thumbnail was dropped.
    public enum DropReason: Equatable, Sendable {
        case reset, superseded, timedOut, outOfOrder, mismatched, tooManyPartials
    }

    private struct Partial: Sendable {
        var first: OverviewThumbChunk
        var received: UInt16
        var image: Data
        var lastChunkAt: TimeInterval
    }

    private var partials: [Key: Partial] = [:]
    /// The newest `seq` seen since the last reset.
    public private(set) var currentSeq: UInt16?
    /// Every drop, newest last (tests and the log; bounded).
    public private(set) var drops: [(key: Key, reason: DropReason)] = []

    public init() {}

    /// The thumbnails in progress.
    public var pendingKeys: Set<Key> { Set(partials.keys) }

    /// One chunk at `now`: the whole thumbnail when this was its last chunk.
    public mutating func receive(_ chunk: OverviewThumbChunk, now: TimeInterval) -> Thumbnail? {
        expire(now: now)
        if let current = currentSeq, chunk.seq != current {
            guard Self.isNewer(chunk.seq, than: current) else { return nil } // a stale chunk: ignored
            for key in partials.keys { drop(key, .superseded) }
        }
        currentSeq = chunk.seq
        let key = Key(seq: chunk.seq, displayID: chunk.displayID)
        var partial: Partial
        if chunk.chunkIndex == 0 {
            if partials[key] != nil { drop(key, .outOfOrder) }
            if partials.count >= Self.maxPartials,
               let oldest = partials.min(by: { $0.value.lastChunkAt < $1.value.lastChunkAt })?.key {
                drop(oldest, .tooManyPartials)
            }
            partial = Partial(first: chunk, received: 0, image: Data(), lastChunkAt: now)
            partial.image.reserveCapacity(Int(chunk.totalBytes))
        } else {
            guard let existing = partials[key] else { return nil } // its start was missed
            guard chunk.chunkIndex == existing.received else {
                drop(key, .outOfOrder)
                return nil
            }
            guard Self.sameHeader(existing.first, chunk) else {
                drop(key, .mismatched)
                return nil
            }
            partial = existing
        }
        guard partial.image.count + chunk.data.count <= Int(chunk.totalBytes) else {
            drop(key, .mismatched)
            return nil
        }
        partial.image.append(chunk.data)
        partial.received += 1
        partial.lastChunkAt = now
        guard partial.received == chunk.chunkCount else {
            partials[key] = partial
            return nil
        }
        partials[key] = nil
        guard partial.image.count == Int(chunk.totalBytes) else {
            record(key, .mismatched)
            return nil
        }
        let f = partial.first
        return Thumbnail(seq: f.seq, displayID: f.displayID, width: f.width, height: f.height, format: f.format,
                         capturedAtUS: f.capturedAtUS, image: partial.image)
    }

    /// Drops every partial idle for `timeout` or longer; returns their keys.
    @discardableResult
    public mutating func expire(now: TimeInterval) -> [Key] {
        let stale = partials.filter { now - $0.value.lastChunkAt >= Self.timeout }.map(\.key)
        for key in stale { drop(key, .timedOut) }
        return stale
    }

    /// The stream reset (or the session ended): every partial is dropped and the `seq` order forgotten.
    public mutating func reset() {
        for key in partials.keys { drop(key, .reset) }
        currentSeq = nil
    }

    /// Serial-number order (RFC 1982) on 16 bits.
    public static func isNewer(_ a: UInt16, than b: UInt16) -> Bool {
        a != b && a &- b < 0x8000
    }

    private static func sameHeader(_ a: OverviewThumbChunk, _ b: OverviewThumbChunk) -> Bool {
        a.chunkCount == b.chunkCount && a.totalBytes == b.totalBytes && a.width == b.width && a.height == b.height
            && a.format == b.format && a.capturedAtUS == b.capturedAtUS
    }

    private mutating func drop(_ key: Key, _ reason: DropReason) {
        guard partials.removeValue(forKey: key) != nil else { return }
        record(key, reason)
    }

    private mutating func record(_ key: Key, _ reason: DropReason) {
        drops.append((key, reason))
        if drops.count > 32 { drops.removeFirst(drops.count - 32) }
    }
}
