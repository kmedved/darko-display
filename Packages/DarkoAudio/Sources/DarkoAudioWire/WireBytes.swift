// DarkoAudio — little-endian byte writer and checked reader for the audio messages.
// Copyright 2026 darko-display contributors. Licensed under the Apache License, Version 2.0 (see LICENSE).

/// Growable little-endian writer (the `ByteWriter` convention of the Glass Act wire, §3 of the
/// darko-display blueprint).
struct WireWriter {
    private(set) var bytes: [UInt8] = []

    init(reserving capacity: Int = 0) {
        bytes.reserveCapacity(capacity)
    }

    mutating func u8(_ v: UInt8) { bytes.append(v) }

    mutating func u16(_ v: UInt16) {
        bytes.append(UInt8(truncatingIfNeeded: v))
        bytes.append(UInt8(truncatingIfNeeded: v >> 8))
    }

    mutating func u32(_ v: UInt32) {
        for shift in stride(from: 0, to: 32, by: 8) { bytes.append(UInt8(truncatingIfNeeded: v >> UInt32(shift))) }
    }

    mutating func u64(_ v: UInt64) {
        for shift in stride(from: 0, to: 64, by: 8) { bytes.append(UInt8(truncatingIfNeeded: v >> UInt64(shift))) }
    }

    /// Canonical unsigned LEB128 of at most 4 bytes (`AudioStreamFraming.maxVarint`). The caller has
    /// checked the bound.
    mutating func varint(_ v: UInt32) {
        bytes.append(contentsOf: AudioStreamFraming.varint(v))
    }

    mutating func append(_ b: some Sequence<UInt8>) { bytes.append(contentsOf: b) }
}

/// Bounds-checked little-endian reader over a borrowed buffer: every read either succeeds in full or
/// returns nil and leaves the reader where it was. It never traps, whatever the input.
struct WireReader {
    private let buffer: UnsafeRawBufferPointer
    private(set) var offset = 0

    init(_ buffer: UnsafeRawBufferPointer) {
        self.buffer = buffer
    }

    var remaining: Int { buffer.count - offset }

    mutating func u8() -> UInt8? {
        guard remaining >= 1 else { return nil }
        defer { offset += 1 }
        return buffer[offset]
    }

    mutating func u16() -> UInt16? {
        guard remaining >= 2 else { return nil }
        defer { offset += 2 }
        return UInt16(buffer[offset]) | UInt16(buffer[offset + 1]) << 8
    }

    mutating func u32() -> UInt32? {
        guard remaining >= 4 else { return nil }
        var v: UInt32 = 0
        for i in 0..<4 { v |= UInt32(buffer[offset + i]) << UInt32(8 * i) }
        offset += 4
        return v
    }

    mutating func u64() -> UInt64? {
        guard remaining >= 8 else { return nil }
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(buffer[offset + i]) << UInt64(8 * i) }
        offset += 8
        return v
    }

    /// Canonical LEB128 of at most 4 bytes. Nil for a truncated value, a fifth byte, or an overlong
    /// encoding (a last byte of 0 after the first: `80 00` for 0), which no honest writer makes.
    mutating func varint() -> UInt32? {
        var value: UInt32 = 0
        var i = 0
        while i < AudioStreamFraming.maxVarintBytes {
            guard offset + i < buffer.count else { return nil }
            let b = buffer[offset + i]
            value |= UInt32(b & 0x7F) << UInt32(7 * i)
            i += 1
            if b & 0x80 == 0 {
                if i > 1, b == 0 { return nil }   // overlong
                offset += i
                return value
            }
        }
        return nil
    }

    /// `count` bytes, copied out. Nil when fewer remain.
    mutating func bytes(_ count: Int) -> [UInt8]? {
        guard count >= 0, remaining >= count else { return nil }
        defer { offset += count }
        return Array(UnsafeRawBufferPointer(rebasing: buffer[offset..<(offset + count)]))
    }
}
