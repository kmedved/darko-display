// DarkoAudio — AUDIO_PACKETS (darko stream type 0x02): codec packets of one epoch, stamped in Host µs.
//
// Derived from Sill (https://github.com/Saffsanity/sill @16a7d44): Sources/StreamProtocol/Audio.swift
// (`AudioPackets`). Copyright 2026 Noah Saffer. Licensed under the Apache License, Version 2.0 (see
// LICENSE and NOTICE). Modifications Copyright 2026 darko-display contributors, under the same license.
//
// Changes from Sill (Apache-2.0 §4(b)):
// - Little-endian (blueprint §3) instead of big-endian, with no type byte in the body (the TLV framing
//   carries it).
// - A `captureUS u64` field on the Host's mach µs clock (the clock of Glass Act's FRAME captureUS)
//   replaces Sill's StreamMessage wall-clock header stamp.
// - `epoch` is UInt16; count is 1...32 (was 1...255); an empty packet is malformed; the body is capped
//   at `AudioStreamMessage.maxBodyLength`. Encoding throws instead of silently truncating.

public import Foundation

/// Host → Viewer: one or more codec packets of one epoch, back to back.
///
///     epoch u16 · seq u32 · flags u8 · captureUS u64 · count u8 · count × (len u16 · bytes)
///
/// Little-endian. `flags` bit 0: the first packet is the first of a segment (the Viewer resets its
/// decoder and drops the format's `primingFrames`); bits 1–7 are written 0 and ignored on read.
///
/// `captureUS` is the Host's mach-uptime clock in microseconds (`DispatchTime.uptimeNanoseconds / 1000`,
/// Glass Act's `MonotonicClock`), the same clock as video FRAME `captureUS`: the host time of the first
/// decoded sample of the first packet. Packet `i` starts `i × framesPerPacket ÷ sampleRate` later. The
/// Viewer never needs the offset between the two machines' clocks: its playout compares everything
/// through its floor (AudioPlayout rule 1).
public struct AudioPacketsMessage: Hashable, Sendable {
    public var epoch: UInt16
    /// The first packet's number in its epoch, from 0 (wrapping).
    public var seq: UInt32
    public var segmentStart: Bool
    public var captureUS: UInt64
    /// 1 to `maxCount` packets of 1 to `maxPacketLength` bytes each.
    public var packets: [Data]

    /// Before the packets.
    public static let headerLength = 16
    public static let maxCount = 32
    public static let maxPacketLength = 65_535
    /// Flags bit 0.
    public static let segmentStartFlag: UInt8 = 1

    public init(epoch: UInt16, seq: UInt32, segmentStart: Bool, captureUS: UInt64, packets: [Data]) {
        self.epoch = epoch
        self.seq = seq
        self.segmentStart = segmentStart
        self.captureUS = captureUS
        self.packets = packets
    }

    /// The Host time, in seconds, of packet `index`'s first decoded sample.
    public func captureSeconds(ofPacket index: Int, framesPerPacket: Int, sampleRate: Double = 48_000) -> Double {
        Double(captureUS) / 1_000_000 + Double(index * framesPerPacket) / sampleRate
    }

    // MARK: Encoding

    public func encodedBody() throws(AudioWireError) -> Data {
        guard (1...Self.maxCount).contains(packets.count) else { throw .packetCount(packets.count) }
        var total = Self.headerLength
        for (i, p) in packets.enumerated() {
            guard !p.isEmpty else { throw .emptyPacket(index: i) }
            guard p.count <= Self.maxPacketLength else { throw .packetTooLong(index: i, length: p.count) }
            total += 2 + p.count
        }
        guard total <= Int(AudioStreamMessage.maxBodyLength) else { throw .bodyTooLong(total) }
        var w = WireWriter(reserving: total)
        w.u16(epoch)
        w.u32(seq)
        w.u8(segmentStart ? Self.segmentStartFlag : 0)
        w.u64(captureUS)
        w.u8(UInt8(packets.count))
        for p in packets {
            w.u16(UInt16(p.count))
            w.append(p)
        }
        return Data(w.bytes)
    }

    // MARK: Decoding

    /// The message, or nil for a body over `AudioStreamMessage.maxBodyLength`, a header cut short, a
    /// count outside 1...32, an empty packet, a length past the end, or bytes left over. Never traps.
    public static func parse(body: UnsafeRawBufferPointer) -> AudioPacketsMessage? {
        guard body.count <= Int(AudioStreamMessage.maxBodyLength) else { return nil }
        var r = WireReader(body)
        guard let epoch = r.u16(), let seq = r.u32(), let flags = r.u8(), let captureUS = r.u64(),
              let count = r.u8(), (1...maxCount).contains(Int(count)) else { return nil }
        var packets: [Data] = []
        packets.reserveCapacity(Int(count))
        for _ in 0..<count {
            guard let length = r.u16(), length > 0, let bytes = r.bytes(Int(length)) else { return nil }
            packets.append(Data(bytes))
        }
        guard r.remaining == 0 else { return nil }   // the layout is fixed: a change is a new type
        return AudioPacketsMessage(epoch: epoch, seq: seq, segmentStart: flags & segmentStartFlag != 0,
                                   captureUS: captureUS, packets: packets)
    }

    public static func parse(body: Data) -> AudioPacketsMessage? {
        body.withUnsafeBytes { parse(body: $0) }
    }
}
