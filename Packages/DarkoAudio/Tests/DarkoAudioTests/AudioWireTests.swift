// DarkoAudio tests — AUDIO_FORMAT (0x01) and AUDIO_PACKETS (0x02): exact bytes, round trips, bounds, the
// TLV framing and deframer, the sink, and a deterministic fuzz.
// Copyright 2026 darko-display contributors. Licensed under the Apache License, Version 2.0 (see LICENSE).

import DarkoAudioWire
import Foundation
import Testing

private func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined(separator: " ") }
private func bytes(_ s: String) -> Data { Data(s.split(separator: " ").map { UInt8($0, radix: 16)! }) }

/// Every event a deframer gives for `data` fed in `chunks`-sized pieces (whole when nil), and whether it
/// ended malformed.
private func deframe(_ data: Data, chunks: [Int]? = nil) -> (events: [AudioStreamDeframer.Event], malformed: Bool) {
    var d = AudioStreamDeframer()
    var events: [AudioStreamDeframer.Event] = []
    var at = 0
    var k = 0
    while at < data.count {
        let n = chunks.map { max(1, $0[k % $0.count]) } ?? data.count
        k += 1
        d.append(data[(data.startIndex + at)..<(data.startIndex + min(data.count, at + n))])
        at += n
        while let e = d.next() { events.append(e) }
    }
    return (events, d.isMalformed)
}

private let cookie = Data([0xF8, 0xE8, 0x50, 0x00])
private let format = AudioFormatMessage(epoch: 0x0102, framesPerPacket: 480, primingFrames: 240, source: .app,
                                        cookie: cookie, label: "Safari")
private let packets = AudioPacketsMessage(epoch: 7, seq: 0x0102_0304, segmentStart: true, captureUS: 0x0011_2233_4455_6677,
                                          packets: [Data([0xAA, 0xBB]), Data([0xCC])])

/// An AUDIO_FORMAT body built by hand, for the fields an encoder never writes.
private func formatBody(sampleRate: UInt32 = 48_000, channels: UInt8 = 2, framesPerPacket: UInt16 = 480,
                        cookieLength: [UInt8] = [4], cookie: [UInt8] = [0xF8, 0xE8, 0x50, 0x00],
                        labelLength: UInt8? = nil, label: [UInt8] = Array("Safari".utf8), trailing: [UInt8] = []) -> Data {
    var b: [UInt8] = [0x02, 0x01, 0x01]
    b += withUnsafeBytes(of: sampleRate.littleEndian, Array.init)
    b.append(channels)
    b += withUnsafeBytes(of: framesPerPacket.littleEndian, Array.init)
    b += [0xF0, 0x00, 0x00, 0xF4, 0x01, 0x00, 0x01]
    b += cookieLength + cookie
    b.append(labelLength ?? UInt8(label.count))
    b += label + trailing
    return Data(b)
}

/// An AUDIO_PACKETS body built by hand.
private func packetsBody(flags: UInt8 = 1, count: UInt8, packets: [[UInt8]], lengths: [UInt16]? = nil, trailing: [UInt8] = []) -> Data {
    var b: [UInt8] = [0x07, 0x00, 0x04, 0x03, 0x02, 0x01, flags, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11, 0x00, count]
    for (i, p) in packets.enumerated() {
        let n = lengths?[i] ?? UInt16(p.count)
        b += [UInt8(truncatingIfNeeded: n), UInt8(truncatingIfNeeded: n >> 8)] + p
    }
    return Data(b + trailing)
}

@Suite("Wire: exact bytes")
struct AudioWireBytesTests {
    @Test("AUDIO_FORMAT is pinned byte for byte")
    func formatBytes() throws {
        let body = try format.encodedBody()
        let want = bytes("02 01 01 80 bb 00 00 02 e0 01 f0 00 00 f4 01 00 01 04 f8 e8 50 00 06 53 61 66 61 72 69")
        #expect(body == want, "\(hex(body))")
        #expect(body.count == AudioFormatMessage.fixedLength + 1 + 4 + 1 + 6)
        let framed = try AudioStreamMessage.format(format).framed()
        #expect(framed == bytes("01 1d") + want, "\(hex(framed))")
        #expect(AudioFormatMessage.parse(body: body) == format)
    }

    @Test("AUDIO_PACKETS is pinned byte for byte")
    func packetsBytes() throws {
        let body = try packets.encodedBody()
        let want = bytes("07 00 04 03 02 01 01 77 66 55 44 33 22 11 00 02 02 00 aa bb 01 00 cc")
        #expect(body == want, "\(hex(body))")
        let framed = try AudioStreamMessage.packets(packets).framed()
        #expect(framed == bytes("02 17") + want, "\(hex(framed))")
        #expect(AudioPacketsMessage.parse(body: body) == packets)
        var notStart = packets
        notStart.segmentStart = false
        let notStartBody = try notStart.encodedBody()
        #expect(notStartBody[6] == 0, "flags 0 when not a segment start")
    }

    @Test("varints: canonical LEB128 of at most 4 bytes")
    func varints() {
        let cases: [(UInt32, [UInt8])] = [(0, [0]), (1, [1]), (127, [0x7F]), (128, [0x80, 0x01]), (300, [0xAC, 0x02]),
                                          (16_383, [0xFF, 0x7F]), (16_384, [0x80, 0x80, 0x01]), (65_536, [0x80, 0x80, 0x04]),
                                          (AudioStreamFraming.maxVarint, [0xFF, 0xFF, 0xFF, 0x7F])]
        for (v, want) in cases {
            #expect(AudioStreamFraming.varint(v) == want, "varint(\(v))")
        }
        #expect(AudioStreamFraming.maxVarint == (1 << 28) - 1 && AudioStreamFraming.maxVarintBytes == 4)
    }

    @Test("the types and their words")
    func types() {
        #expect(AudioStreamMessage.typeFormat == 0x01 && AudioStreamMessage.typePackets == 0x02)
        #expect(AudioStreamMessage.maxBodyLength == 65_536)
        #expect(AudioStreamMessage.isKnownType(1) && AudioStreamMessage.isKnownType(2))
        #expect(!AudioStreamMessage.isKnownType(0) && !AudioStreamMessage.isKnownType(3) && !AudioStreamMessage.isKnownType(0xFF))
        #expect(AudioStreamMessage.format(format).type == 1 && AudioStreamMessage.packets(packets).type == 2)
        #expect(AudioSourceKind.desktop.rawValue == 0 && AudioSourceKind.app.rawValue == 1 && AudioSourceKind.test.rawValue == 2)
        #expect(AudioSourceKind.test.isKnown && !AudioSourceKind(rawValue: 3).isKnown && AudioSourceKind(rawValue: 9).description == "source(9)")
        #expect([AudioStreamStatus.off, .starting, .capturing, .failed, .locked].map(\.rawValue) == [0, 1, 2, 3, 4])
        #expect([AudioStreamStatus.off, .starting, .capturing, .failed, .locked].map(\.description) == ["off", "starting", "capturing", "failed", "locked"])
        #expect(AudioStreamStatus.locked.isKnown && !AudioStreamStatus(rawValue: 5).isKnown)
        #expect(AudioCodecID.choose(offered: [AudioCodecID(rawValue: 9), .aacELD]) == .aacELD, "the first offered that the Host makes")
        #expect(AudioCodecID.choose(offered: [AudioCodecID(rawValue: 9)]) == nil && AudioCodecID.choose(offered: nil) == nil
                && AudioCodecID.choose(offered: []) == nil, "nothing in common, or no list: no audio")
        #expect(AudioCodecID(rawValue: 9).description == "codec(9)")
    }
}

@Suite("Wire: AUDIO_FORMAT bounds")
struct AudioFormatBoundsTests {
    @Test("the hand-built body is the encoder's")
    func handBuilt() throws {
        let encoded = try format.encodedBody()
        #expect(formatBody() == encoded)
    }

    @Test("playable formats")
    func playable() {
        #expect(format.isPlayable)
        var f = format
        f.framesPerPacket = 512
        #expect(f.isPlayable)
        let changes: [(inout AudioFormatMessage) -> Void] = [{ $0.framesPerPacket = 1024 }, { $0.sampleRate = 44_100 },
                                                              { $0.channels = 1 }, { $0.codec = AudioCodecID(rawValue: 2) }]
        for change in changes {
            var g = format
            change(&g)
            #expect(!g.isPlayable, "\(g)")
        }
    }

    @Test("the cookie: at most 1024 bytes, its length canonical")
    func cookies() throws {
        var f = format
        f.cookie = Data(repeating: 0x5A, count: 1024)
        let body = try f.encodedBody()
        #expect(AudioFormatMessage.parse(body: body) == f, "a 1024-byte cookie")
        #expect(body[17] == 0x80 && body[18] == 0x08, "its length is two varint bytes")
        f.cookie = Data(repeating: 0x5A, count: 1025)
        let tooLong = f
        #expect(throws: AudioWireError.cookieTooLong(1025)) { try tooLong.encodedBody() }
        #expect(AudioFormatMessage.parse(body: formatBody(cookieLength: [0x81, 0x08], cookie: Array(repeating: 0x5A, count: 1025))) == nil,
                "a 1025-byte cookie is refused")
        #expect(AudioFormatMessage.parse(body: formatBody(cookieLength: [0x84, 0x00])) == nil, "an overlong cookie length (84 00) is refused")
        #expect(AudioFormatMessage.parse(body: formatBody(cookieLength: [0x80, 0x80, 0x80, 0x80, 0x00], cookie: [])) == nil, "a fifth varint byte is refused")
        #expect(AudioFormatMessage.parse(body: formatBody(cookieLength: [0xFF, 0xFF, 0xFF, 0x7F], cookie: [])) == nil, "a cookie length past the end is refused")
        f.cookie = Data()
        #expect(AudioFormatMessage.parse(body: try f.encodedBody()) == f, "an empty cookie is a valid body (the decoder refuses it later)")
    }

    @Test("the label: at most 64 UTF-8 bytes, valid UTF-8, cleaned")
    func labels() throws {
        let sixtyFour = Array(String(repeating: "a", count: 64).utf8)
        #expect(AudioFormatMessage.parse(body: formatBody(label: sixtyFour))?.label.utf8.count == 64, "64 bytes")
        #expect(AudioFormatMessage.parse(body: formatBody(label: sixtyFour + [0x61])) == nil, "65 bytes are refused")
        #expect(AudioFormatMessage.parse(body: formatBody(labelLength: 200, label: sixtyFour)) == nil, "a label length past the end is refused")
        #expect(AudioFormatMessage.parse(body: formatBody(label: [0x53, 0xFF, 0x61])) == nil, "invalid UTF-8 is refused")
        #expect(AudioFormatMessage.parse(body: formatBody(label: [0xC3])) == nil, "a cut UTF-8 sequence is refused")
        #expect(AudioFormatMessage.parse(body: formatBody(label: Array("Saf\u{202E}ari\n".utf8)))?.label == "Safari", "a label is cleaned on read")
        #expect(AudioFormatMessage.parse(body: formatBody(label: []))?.label == "", "an empty label")
        let long = AudioFormatMessage(epoch: 1, framesPerPacket: 480, primingFrames: 240, source: .app, cookie: cookie,
                                      label: String(repeating: "é", count: 40))
        let longBody = try long.encodedBody()
        #expect(long.label.utf8.count == 64 && longBody.count == 17 + 1 + 4 + 1 + 64, "a long name is cut to 64 bytes when made")
        var forced = format
        forced.label = "Line\none\u{0}" + String(repeating: "b", count: 100)
        let read = AudioFormatMessage.parse(body: try forced.encodedBody())
        #expect(read?.label == AudioLabel.clean(forced.label) && (read?.label.utf8.count ?? 99) <= 64, "a label set after init is cleaned when written")
    }

    @Test("fields the format forbids")
    func forbidden() {
        let cases: [(String, (inout AudioFormatMessage) -> Void)] = [
            ("sampleRate 0", { $0.sampleRate = 0 }), ("channels 0", { $0.channels = 0 }),
            ("framesPerPacket 0", { $0.framesPerPacket = 0 }), ("framesPerPacket 8193", { $0.framesPerPacket = 8193 }),
        ]
        for (field, change) in cases {
            var f = format
            change(&f)
            let bad = f
            #expect(throws: AudioWireError.invalidField(field)) { try bad.encodedBody() }
        }
        #expect(AudioFormatMessage.parse(body: formatBody(sampleRate: 0)) == nil)
        #expect(AudioFormatMessage.parse(body: formatBody(channels: 0)) == nil)
        #expect(AudioFormatMessage.parse(body: formatBody(framesPerPacket: 0)) == nil)
        #expect(AudioFormatMessage.parse(body: formatBody(framesPerPacket: 8193)) == nil)
        #expect(AudioFormatMessage.parse(body: formatBody(framesPerPacket: 8192))?.framesPerPacket == 8192)
        // Unknown codec and source values are kept (a later Host's), and simply not played.
        var later = format
        later.codec = AudioCodecID(rawValue: 7)
        later.source = AudioSourceKind(rawValue: 9)
        #expect(AudioFormatMessage.parse(body: (try? later.encodedBody()) ?? Data()) == later)
    }

    @Test("bytes after the label are ignored; the body is bounded")
    func trailing() {
        #expect(AudioFormatMessage.parse(body: formatBody(trailing: [1, 2, 3])) == format, "a later Host's fields are ignored")
        let full = formatBody(trailing: Array(repeating: 0, count: 65_536 - formatBody().count))
        #expect(full.count == 65_536 && AudioFormatMessage.parse(body: full) == format, "a 65536-byte body is read")
        #expect(AudioFormatMessage.parse(body: full + Data([0])) == nil, "a 65537-byte body is refused")
    }

    @Test("every truncation is refused")
    func truncations() {
        let body = formatBody()
        for n in 0..<body.count {
            #expect(AudioFormatMessage.parse(body: body.prefix(n)) == nil, "the first \(n) of \(body.count) bytes")
        }
    }
}

@Suite("Wire: AUDIO_PACKETS bounds")
struct AudioPacketsBoundsTests {
    private func message(count: Int, length: Int = 3) -> AudioPacketsMessage {
        AudioPacketsMessage(epoch: 1, seq: 9, segmentStart: false, captureUS: 1,
                            packets: (0..<count).map { Data(repeating: UInt8($0 & 0xFF), count: length) })
    }

    @Test("the hand-built body is the encoder's")
    func handBuilt() throws {
        let encoded = try packets.encodedBody()
        #expect(packetsBody(count: 2, packets: [[0xAA, 0xBB], [0xCC]]) == encoded)
    }

    @Test("count: 1...32")
    func counts() throws {
        #expect(throws: AudioWireError.packetCount(0)) { try message(count: 0).encodedBody() }
        #expect(throws: AudioWireError.packetCount(33)) { try message(count: 33).encodedBody() }
        for n in [1, 2, 31, 32] {
            let m = message(count: n)
            #expect(AudioPacketsMessage.parse(body: try m.encodedBody()) == m, "\(n) packets")
        }
        #expect(AudioPacketsMessage.parse(body: packetsBody(count: 0, packets: [])) == nil, "count 0 is refused")
        #expect(AudioPacketsMessage.parse(body: packetsBody(count: 33, packets: Array(repeating: [1], count: 33))) == nil, "count 33 is refused")
        #expect(AudioPacketsMessage.parse(body: packetsBody(count: 255, packets: Array(repeating: [1], count: 255))) == nil, "count 255 is refused")
        #expect(AudioPacketsMessage.parse(body: packetsBody(count: 3, packets: [[1], [2]])) == nil, "fewer packets than the count are refused")
    }

    @Test("packets: none empty, none past the end, no bytes left over")
    func packetShapes() {
        #expect(throws: AudioWireError.emptyPacket(index: 1)) {
            try AudioPacketsMessage(epoch: 0, seq: 0, segmentStart: false, captureUS: 0, packets: [Data([1]), Data()]).encodedBody()
        }
        #expect(AudioPacketsMessage.parse(body: packetsBody(count: 1, packets: [[]])) == nil, "an empty packet is refused")
        #expect(AudioPacketsMessage.parse(body: packetsBody(count: 1, packets: [[1, 2]], lengths: [3])) == nil, "a length past the end is refused")
        #expect(AudioPacketsMessage.parse(body: packetsBody(count: 1, packets: [[1, 2]], trailing: [0])) == nil, "a byte left over is refused")
        #expect(AudioPacketsMessage.parse(body: packetsBody(count: 1, packets: [[1, 2]], lengths: [1])) == nil, "a length short of the bytes leaves some over: refused")
    }

    @Test("the body: at most 65536 bytes")
    func bodyBound() throws {
        let fits = AudioPacketsMessage(epoch: 0, seq: 0, segmentStart: true, captureUS: 0, packets: [Data(repeating: 1, count: 65_518)])
        let body = try fits.encodedBody()
        #expect(body.count == 65_536 && AudioPacketsMessage.parse(body: body) == fits, "a 65518-byte packet makes a 65536-byte body")
        let over = AudioPacketsMessage(epoch: 0, seq: 0, segmentStart: true, captureUS: 0, packets: [Data(repeating: 1, count: 65_519)])
        #expect(throws: AudioWireError.bodyTooLong(65_537)) { try over.encodedBody() }
        let tooLong = AudioPacketsMessage(epoch: 0, seq: 0, segmentStart: true, captureUS: 0, packets: [Data(repeating: 1, count: 65_536)])
        #expect(throws: AudioWireError.packetTooLong(index: 0, length: 65_536)) { try tooLong.encodedBody() }
        let many = message(count: 32, length: 2_100)
        #expect(throws: AudioWireError.bodyTooLong(16 + 32 * 2_102)) { try many.encodedBody() }
        #expect(AudioPacketsMessage.parse(body: packetsBody(count: 1, packets: [Array(repeating: 1, count: 65_535)])) == nil,
                "a 65553-byte body is refused even though each field is in range")
    }

    @Test("flags: bit 0 is the segment start; bits 1–7 are ignored")
    func flags() {
        #expect(AudioPacketsMessage.parse(body: packetsBody(flags: 0xFE, count: 1, packets: [[1]]))?.segmentStart == false)
        #expect(AudioPacketsMessage.parse(body: packetsBody(flags: 0xFF, count: 1, packets: [[1]]))?.segmentStart == true)
        #expect(AudioPacketsMessage.parse(body: packetsBody(flags: 0x00, count: 1, packets: [[1]]))?.segmentStart == false)
    }

    @Test("captureUS: Host µs of the first packet; later packets follow by frames")
    func captureTimes() {
        let m = AudioPacketsMessage(epoch: 0, seq: 0, segmentStart: false, captureUS: 5_000_250_000, packets: [Data([1]), Data([2]), Data([3])])
        #expect(m.captureSeconds(ofPacket: 0, framesPerPacket: 480) == 5_000.25)
        #expect(near(m.captureSeconds(ofPacket: 2, framesPerPacket: 480), 5_000.27, 1e-9))
        #expect(near(m.captureSeconds(ofPacket: 1, framesPerPacket: 512, sampleRate: 48_000), 5_000.25 + 512.0 / 48_000, 1e-9))
        #expect(AudioPacketsMessage.parse(body: packetsBody(count: 1, packets: [[1]]))?.captureUS == 0x0011_2233_4455_6677)
    }

    @Test("every truncation is refused")
    func truncations() throws {
        let body = try packets.encodedBody()
        for n in 0..<body.count {
            #expect(AudioPacketsMessage.parse(body: body.prefix(n)) == nil, "the first \(n) of \(body.count) bytes")
        }
    }
}

@Suite("Wire: framing, deframer, sink")
struct AudioFramingTests {
    @Test("frames round-trip through the deframer, whole or a byte at a time")
    func roundTrip() throws {
        let messages: [AudioStreamMessage] = [.format(format), .packets(packets), .packets(packets), .format(format)]
        var stream = Data()
        for m in messages { stream += try m.framed() }
        for chunks in [nil, [1], [2, 3, 5], [7], [64, 1]] as [[Int]?] {
            let (events, malformed) = deframe(stream, chunks: chunks)
            #expect(!malformed && events == messages.map { .message($0) }, "chunks \(chunks ?? [])")
        }
    }

    @Test("an unknown type is skipped, and the stream goes on")
    func unknown() throws {
        var stream = try AudioStreamFraming.frame(type: 0x7F, body: Data([1, 2, 3]))
        stream += try AudioStreamMessage.packets(packets).framed()
        stream += try AudioStreamFraming.frame(type: 0x00, body: Data())
        stream += try AudioStreamFraming.frame(type: 0x10, body: Data(repeating: 0xEE, count: 65_536))
        stream += try AudioStreamMessage.format(format).framed()
        let (events, malformed) = deframe(stream, chunks: [1000])
        #expect(!malformed)
        #expect(events == [.skippedUnknown(type: 0x7F), .message(.packets(packets)), .skippedUnknown(type: 0x00),
                           .skippedUnknown(type: 0x10), .message(.format(format))])
    }

    @Test("a known type with a bad body latches the stream as malformed")
    func malformedBody() throws {
        var d = AudioStreamDeframer()
        d.append(try AudioStreamMessage.packets(packets).framed())
        d.append(try AudioStreamFraming.frame(type: AudioStreamMessage.typePackets, body: Data([1, 2, 3])))
        d.append(try AudioStreamMessage.format(format).framed())
        #expect(d.next() == .message(.packets(packets)), "what came before is delivered")
        #expect(d.next() == nil && d.isMalformed && d.pendingByteCount == 0, "then malformed, the buffer dropped")
        d.append(try AudioStreamMessage.format(format).framed())
        #expect(d.next() == nil && d.pendingByteCount == 0, "nothing after it is read")
        #expect(deframe(try AudioStreamFraming.frame(type: AudioStreamMessage.typeFormat, body: Data())).malformed, "an empty AUDIO_FORMAT")
    }

    @Test("lengths: at most 65536, at most 4 varint bytes")
    func lengths() throws {
        var over = Data([0x7F])
        over += AudioStreamFraming.varint(65_537)
        #expect(deframe(over).malformed, "a declared length over 65536 is malformed before its body comes")
        #expect(deframe(Data([0x7F, 0x80, 0x80, 0x80, 0x80, 0x01])).malformed, "a fifth varint byte is malformed")
        let four = deframe(Data([0x7F, 0xFF, 0xFF, 0xFF]))
        #expect(!four.malformed && four.events.isEmpty, "three continued bytes wait for the fourth")
        #expect(deframe(Data([0x7F, 0xFF, 0xFF, 0xFF, 0x7F])).malformed, "a 4-byte length over 65536 is malformed")
        #expect(throws: AudioWireError.bodyTooLong(65_537)) { try AudioStreamFraming.frame(type: 1, body: Data(count: 65_537)) }
        var d = AudioStreamDeframer()
        let framed = try AudioStreamMessage.format(format).framed()
        d.append(framed.prefix(10))
        #expect(d.next() == nil && !d.isMalformed && d.pendingByteCount == 10, "half a frame waits")
        d.append(framed.dropFirst(10))
        #expect(d.next() == .message(.format(format)) && d.pendingByteCount == 0)
    }

    @Test("the sink gets one whole TLV per message")
    func sink() throws {
        let sink = CollectingSink()
        try sink.send(.format(format))
        try sink.send(.packets(packets))
        try sink.sendAudioFrame(type: 0x33, body: Data([9]))
        #expect(throws: AudioWireError.packetCount(0)) {
            try sink.send(.packets(AudioPacketsMessage(epoch: 0, seq: 0, segmentStart: false, captureUS: 0, packets: [])))
        }
        let sent = sink.frames
        #expect(sent.count == 3, "nothing sent for a message that does not encode")
        let framedFormat = try AudioStreamMessage.format(format).framed()
        #expect(sent[0] == framedFormat && sent[2] == Data([0x33, 0x01, 0x09]))
        let (events, malformed) = deframe(sent.reduce(into: Data()) { $0 += $1 })
        #expect(!malformed && events == [.message(.format(format)), .message(.packets(packets)), .skippedUnknown(type: 0x33)])
    }
}

@Suite("Wire: deterministic fuzz")
struct AudioWireFuzzTests {
    private func randomData(_ r: inout LCG, count: Int) -> Data { Data((0..<count).map { _ in UInt8(truncatingIfNeeded: r.next() >> 24) }) }

    private func randomFormat(_ r: inout LCG) -> AudioFormatMessage {
        let labels = ["", "Safari", "Music", "Final Cut Pro", String(repeating: "ø", count: 50), "🇫🇷 Radio", "x\u{202E}y"]
        return AudioFormatMessage(epoch: UInt16(truncatingIfNeeded: r.next()), codec: AudioCodecID(rawValue: UInt8(r.next() % 4)),
                                  sampleRate: [48_000, 44_100, 1, UInt32.max][Int(r.next() % 4)], channels: UInt8(1 + r.next() % 8),
                                  framesPerPacket: UInt16(1 + r.next() % 8192), primingFrames: UInt16(truncatingIfNeeded: r.next()),
                                  bitrate: UInt32(truncatingIfNeeded: r.next()), source: AudioSourceKind(rawValue: UInt8(r.next() % 4)),
                                  cookie: randomData(&r, count: Int(r.next() % 1025)), label: labels[Int(r.next() % UInt64(labels.count))])
    }

    private func randomPackets(_ r: inout LCG) -> AudioPacketsMessage {
        let count = Int(1 + r.next() % 32)
        return AudioPacketsMessage(epoch: UInt16(truncatingIfNeeded: r.next()), seq: UInt32(truncatingIfNeeded: r.next()),
                                   segmentStart: r.next() % 2 == 0, captureUS: r.next(),
                                   packets: (0..<count).map { _ in randomData(&r, count: Int(1 + r.next() % 400)) })
    }

    /// A body changed the ways a peer bug or an attacker would: bytes flipped, inserted, removed, cut.
    private func mutate(_ body: Data, _ r: inout LCG) -> Data {
        var b = [UInt8](body)
        for _ in 0..<(1 + r.next() % 4) {
            switch r.next() % 5 {
            case 0 where !b.isEmpty: b[Int(r.next() % UInt64(b.count))] = UInt8(truncatingIfNeeded: r.next())
            case 1 where !b.isEmpty: b[Int(r.next() % UInt64(b.count))] ^= UInt8(1 << (r.next() % 8))
            case 2: b.insert(UInt8(truncatingIfNeeded: r.next()), at: Int(r.next() % UInt64(b.count + 1)))
            case 3 where !b.isEmpty: b.remove(at: Int(r.next() % UInt64(b.count)))
            default: b = Array(b.prefix(Int(r.next() % UInt64(b.count + 1))))
            }
        }
        return Data(b)
    }

    @Test("random valid messages round-trip exactly")
    func validRoundTrips() throws {
        var r = LCG(seed: 0xDA_0001)
        for _ in 0..<2_000 {
            let f = randomFormat(&r)
            #expect(AudioFormatMessage.parse(body: try f.encodedBody()) == f)
            let p = randomPackets(&r)
            #expect(AudioPacketsMessage.parse(body: try p.encodedBody()) == p)
        }
    }

    @Test("mutated bodies never trap, and what parses re-encodes to itself")
    func mutatedBodies() throws {
        var r = LCG(seed: 0xDA_0002)
        var parsed = 0
        for i in 0..<20_000 {
            if i % 2 == 0 {
                let body = mutate(try randomFormat(&r).encodedBody(), &r)
                if let m = AudioFormatMessage.parse(body: body) {
                    parsed += 1
                    let again = try m.encodedBody()
                    #expect(AudioFormatMessage.parse(body: again) == m)
                    #expect(again.count <= body.count, "a parsed format re-encodes to no more than it read")
                }
            } else {
                let body = mutate(try randomPackets(&r).encodedBody(), &r)
                if let m = AudioPacketsMessage.parse(body: body) {
                    parsed += 1
                    let again = try m.encodedBody()
                    #expect(AudioPacketsMessage.parse(body: again) == m)
                    // Only the ignored flag bits may differ.
                    #expect(again.count == body.count && Array(again.prefix(6)) == Array(body.prefix(6)) && again.dropFirst(7) == body.dropFirst(7))
                }
            }
        }
        #expect(parsed > 100, "the mutations leave some bodies valid, so the re-encode is exercised (\(parsed))")
    }

    @Test("random streams never trap, and chunking never changes what a deframer reads")
    func streams() throws {
        var r = LCG(seed: 0xDA_0003)
        for _ in 0..<1_000 {
            var stream = Data()
            for _ in 0..<(1 + r.next() % 6) {
                switch r.next() % 4 {
                case 0: stream += try AudioStreamMessage.format(randomFormat(&r)).framed()
                case 1: stream += try AudioStreamMessage.packets(randomPackets(&r)).framed()
                case 2: stream += try AudioStreamFraming.frame(type: UInt8(3 + r.next() % 250), body: randomData(&r, count: Int(r.next() % 300)))
                default: stream += randomData(&r, count: Int(r.next() % 40))
                }
            }
            if r.next() % 2 == 0 { stream = mutate(stream, &r) }
            let whole = deframe(stream)
            let chunked = deframe(stream, chunks: [Int(1 + r.next() % 17), Int(1 + r.next() % 300), 1])
            #expect(whole.events == chunked.events && whole.malformed == chunked.malformed)
        }
    }
}

/// A sink that keeps what it is sent.
final class CollectingSink: AudioPacketSink, @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [Data] = []
    func send(_ bytes: Data) { lock.withLock { sent.append(bytes) } }
    var frames: [Data] { lock.withLock { sent } }
}
