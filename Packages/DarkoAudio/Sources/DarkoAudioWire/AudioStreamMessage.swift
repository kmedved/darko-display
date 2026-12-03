// DarkoAudio — the audio messages of the darko stream, their TLV framing, a deframer, and the sink.
//
// Derived in part from Sill (https://github.com/Saffsanity/sill @16a7d44): Sources/StreamProtocol/
// Audio.swift (`AudioMessage`). Copyright 2026 Noah Saffer. Licensed under the Apache License, Version
// 2.0 (see LICENSE and NOTICE). Modifications Copyright 2026 darko-display contributors, same license.
//
// Changes from Sill (Apache-2.0 §4(b)):
// - The message rides a TLV stream (`type u8 | len varint | body`, the Glass Act control framing) on the
//   darko stream instead of Sill's kind-43 payload with a leading type byte.
// - Body bound 64 KiB for both types (Sill: 4 KB format, 16 KB packets).
// - New: `AudioStreamFraming`, `AudioStreamDeframer` (the same rules as Glass Act's TLVDeframer, so
//   DarkoCore may use either) and `AudioPacketSink`.

public import Foundation

/// One audio message of the darko stream.
public enum AudioStreamMessage: Hashable, Sendable {
    case format(AudioFormatMessage)
    case packets(AudioPacketsMessage)

    /// `0x01 AUDIO_FORMAT`.
    public static let typeFormat: UInt8 = 0x01
    /// `0x02 AUDIO_PACKETS`.
    public static let typePackets: UInt8 = 0x02
    /// The largest body a reader takes, for every type (INV-6: no unbounded buffering). A TLV whose
    /// declared length is over it makes the stream malformed.
    public static let maxBodyLength: UInt32 = 65_536

    /// The types this build parses. Another type with a valid length is skipped (forward
    /// compatibility); a known type with an invalid body is malformed.
    public static func isKnownType(_ t: UInt8) -> Bool { t == typeFormat || t == typePackets }

    public var type: UInt8 {
        switch self {
        case .format: return Self.typeFormat
        case .packets: return Self.typePackets
        }
    }

    public func encodedBody() throws(AudioWireError) -> Data {
        switch self {
        case .format(let f): return try f.encodedBody()
        case .packets(let p): return try p.encodedBody()
        }
    }

    /// The whole TLV: `type u8 | len varint | body`, ready for the darko stream.
    public func framed() throws(AudioWireError) -> Data {
        try AudioStreamFraming.frame(type: type, body: encodedBody())
    }

    /// The message for a known type and a valid body; nil otherwise (an unknown type included, which the
    /// caller tells apart with `isKnownType`). The shape of Glass Act's `TLVMessage.parseBody`, so
    /// DarkoCore's stream message can forward to it. Never traps.
    public static func parseBody(type: UInt8, _ body: UnsafeRawBufferPointer) -> AudioStreamMessage? {
        switch type {
        case typeFormat: return AudioFormatMessage.parse(body: body).map(AudioStreamMessage.format)
        case typePackets: return AudioPacketsMessage.parse(body: body).map(AudioStreamMessage.packets)
        default: return nil
        }
    }

    public static func parseBody(type: UInt8, _ body: Data) -> AudioStreamMessage? {
        body.withUnsafeBytes { parseBody(type: type, $0) }
    }
}

/// The darko stream's TLV framing: `type u8 | len varint | body`, the length canonical unsigned LEB128
/// of at most 4 bytes (Glass Act DESIGN §3.5, `ByteWriter.writeVarint`).
public enum AudioStreamFraming {
    public static let maxVarintBytes = 4
    /// The largest value 4 LEB128 bytes hold.
    public static let maxVarint: UInt32 = (1 << 28) - 1

    /// `v` as canonical LEB128. `v` must be at most `maxVarint`.
    public static func varint(_ v: UInt32) -> [UInt8] {
        precondition(v <= maxVarint, "varint value exceeds 4-byte LEB128 range")
        var out: [UInt8] = []
        var x = v
        repeat {
            var b = UInt8(truncatingIfNeeded: x) & 0x7F
            x >>= 7
            if x != 0 { b |= 0x80 }
            out.append(b)
        } while x != 0
        return out
    }

    /// One TLV. Throws for a body over `AudioStreamMessage.maxBodyLength`, which no reader would take.
    public static func frame(type: UInt8, body: Data) throws(AudioWireError) -> Data {
        guard body.count <= Int(AudioStreamMessage.maxBodyLength) else { throw .bodyTooLong(body.count) }
        var out = Data(capacity: 1 + 3 + body.count)
        out.append(type)
        out.append(contentsOf: varint(UInt32(body.count)))
        out.append(body)
        return out
    }
}

/// Incremental deframer for the audio TLVs of the darko stream, with the rules of Glass Act's
/// `TLVDeframer` (§3.5): feed chunks with `append`, drain with `next()` until nil. An unknown type with a
/// valid length is skipped; a length over `maxBodyLength`, a fifth varint byte, or a known type with an
/// invalid body latches `isMalformed` and drops what is buffered (the stream is reliable and ordered, so
/// that is a peer bug, never damage).
public struct AudioStreamDeframer: Sendable {
    public enum Event: Hashable, Sendable {
        case message(AudioStreamMessage)
        case skippedUnknown(type: UInt8)
    }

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

    private enum Scan {
        case needMore
        case malformed
        case event(Event, nextOffset: Int)
    }

    public mutating func next() -> Event? {
        guard !isMalformed else { return nil }
        let offset = readOffset
        let scan = buffer.withUnsafeBytes { raw -> Scan in
            guard offset < raw.count else { return .needMore }
            let type = raw[offset]
            var length: UInt32 = 0
            var lengthBytes = 0
            while true {
                let i = offset + 1 + lengthBytes
                guard i < raw.count else { return .needMore }
                let b = raw[i]
                length |= UInt32(b & 0x7F) << UInt32(7 * lengthBytes)
                lengthBytes += 1
                if b & 0x80 == 0 { break }
                if lengthBytes == AudioStreamFraming.maxVarintBytes { return .malformed }
            }
            guard length <= AudioStreamMessage.maxBodyLength else { return .malformed }
            let bodyStart = offset + 1 + lengthBytes
            let bodyEnd = bodyStart + Int(length)
            guard raw.count >= bodyEnd else { return .needMore }
            let body = UnsafeRawBufferPointer(rebasing: raw[bodyStart..<bodyEnd])
            if let message = AudioStreamMessage.parseBody(type: type, body) {
                return .event(.message(message), nextOffset: bodyEnd)
            }
            if AudioStreamMessage.isKnownType(type) { return .malformed }
            return .event(.skippedUnknown(type: type), nextOffset: bodyEnd)
        }
        switch scan {
        case .needMore:
            return nil
        case .malformed:
            isMalformed = true
            buffer.removeAll(keepingCapacity: false)
            readOffset = 0
            return nil
        case .event(let event, let nextOffset):
            readOffset = nextOffset
            if readOffset == buffer.count {
                buffer.removeAll(keepingCapacity: true)
                readOffset = 0
            } else if readOffset > 4096 {
                buffer.removeFirst(readOffset)
                readOffset = 0
            }
            return event
        }
    }
}

/// Where the Host's audio messages go: the darko stream. DarkoCore implements it over
/// `QUICTransport.sendDarkoStream` (which writes the `0xDA` preamble once, when it opens the stream).
///
/// Called on the audio pipeline's queue, in order, one whole TLV per call.
public protocol AudioPacketSink: AnyObject {
    /// One whole TLV (`type u8 | len varint | body`), to be written to the darko stream as it is.
    func send(_ bytes: Data)
}

extension AudioPacketSink {
    /// Frames `body` as `type` and sends it.
    public func sendAudioFrame(type: UInt8, body: Data) throws(AudioWireError) {
        send(try AudioStreamFraming.frame(type: type, body: body))
    }

    /// Frames and sends one message.
    public func send(_ message: AudioStreamMessage) throws(AudioWireError) {
        send(try message.framed())
    }
}
