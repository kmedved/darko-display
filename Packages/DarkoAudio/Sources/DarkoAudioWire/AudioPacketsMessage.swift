// DarkoAudio — AUDIO_PACKETS (darko stream type 0x02): codec packets of one epoch, stamped in Host µs.
//
// Derived from Sill (https://github.com/Saffsanity/sill @16a7d44): Sources/StreamProtocol/Audio.swift
// (`AudioPackets`). Copyright 2026 Noah Saffer. Licensed under the Apache License, Version 2.0 (see
// LICENSE and NOTICE). Modified by darko-display contributors. Modifications Copyright 2026
// darko-display contributors, under the same license.

public import Foundation
import DarkoCore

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

    // MARK: Encoding

    public func encodedBody() throws(AudioWireError) -> Data {
        guard (1...Self.maxCount).contains(packets.count) else { throw .packetCount(packets.count) }
        var total = Self.headerLength
        for (i, p) in packets.enumerated() {
            guard !p.isEmpty else { throw .emptyPacket(index: i) }
            guard p.count <= Self.maxPacketLength else { throw .packetTooLong(index: i, length: p.count) }
            total += 2 + p.count
        }
        guard total <= DarkoStream.maxBodyLength else { throw .bodyTooLong(total) }
        var w = DarkoByteWriter()
        w(epoch, seq, segmentStart ? Self.segmentStartFlag : 0, captureUS, UInt8(packets.count))
        for p in packets {
            w(UInt16(p.count))
            w.bytes(p)
        }
        return Data(w.bytes)
    }

    // MARK: Decoding

    /// The message, or nil for a body over `DarkoStream.maxBodyLength`, a header cut short, a
    /// count outside 1...32, an empty packet, a length past the end, or bytes left over. Never traps.
    public static func parse(body: Data) -> AudioPacketsMessage? {
        guard body.count <= DarkoStream.maxBodyLength else { return nil }
        var r = DarkoByteReader([UInt8](body)[...])
        guard let epoch: UInt16 = try? r(), let seq: UInt32 = try? r(), let flags: UInt8 = try? r(),
              let captureUS: UInt64 = try? r(), let count = try? r(in: 1 ... UInt8(maxCount)) else { return nil }
        var packets: [Data] = []
        packets.reserveCapacity(Int(count))
        for _ in 0..<count {
            guard let length: UInt16 = try? r(in: 1 ... .max), let bytes = try? r.take(Int(length)) else { return nil }
            packets.append(Data(bytes))
        }
        guard r.isAtEnd else { return nil }   // the layout is fixed: a change is a new type
        return AudioPacketsMessage(epoch: epoch, seq: seq, segmentStart: flags & segmentStartFlag != 0,
                                   captureUS: captureUS, packets: packets)
    }
}
