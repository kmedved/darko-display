// DarkoAudio tests — AAC-ELD in memory: the Host's packetizer, encoder and test tone, the Viewer's decoder.
//
// Derived from Sill (https://github.com/Saffsanity/sill @16a7d44): Tests/checks/audio-codec/main.swift.
// Copyright 2026 Noah Saffer. Licensed under the Apache License, Version 2.0 (see LICENSE and NOTICE).
// Modifications Copyright 2026 darko-display contributors, under the same license.
//
// Changes from Sill (Apache-2.0 §4(b)):
// - Swift Testing; `check` is an expectation with Sill's wording.
// - One clock, the Host's: the tone's clicks are at whole seconds of it (`TestTone.clockAtFrame0`), and
//   each packet is placed by the `captureUS` it carries on the wire (an AUDIO_PACKETS message encoded
//   and parsed), not by a host-to-wall mapping.
// - The decoder's codec list is DarkoAudioWire's `AudioCodecID.supported`.

import DarkoAudioCodec
import DarkoAudioHost
import DarkoAudioWire
import Foundation
import Testing

private let rate = 48_000.0

/// Where each whole second's click is in a decoded timeline: the lag of the best match of the click
/// against the samples, searched ±600 frames around where the stamps put the second.
private func clickOffsets(samples: [Float], firstFrameClock: Double, seconds: ClosedRange<Int>) -> [Int: Int] {
    let click = TestTone.click(sampleRate: rate)
    var found: [Int: Int] = [:]
    for second in seconds {
        let want = Int(((Double(second) - firstFrameClock) * rate).rounded())
        guard want - 600 >= 0, want + 600 + click.count <= samples.count else { continue }
        var best = -Double.infinity, at = 0
        for lag in -600...600 {
            var acc = 0.0
            let start = want + lag
            for j in 0..<click.count { acc += Double(click[j]) * Double(samples[start + j]) }
            if acc > best { best = acc; at = lag }
        }
        found[second] = at
    }
    return found
}

private struct Run {
    var packets = 0
    var bytes = 0
    /// The first packet after each segment start: how far its kept frames are from the tone, in dB of
    /// the difference against the signal (the codec's own error is far below −20 dB; a segment that
    /// does not start clean on both ends is about −5).
    var segmentStartErrors: [Double] = []
    var perBlock = true
    var decodedPerPacket = true
    var wire = true
    var clicks: [Int: Int] = [:]
    var framesPerPacket = 0
    var priming = 0
    var cookie = Data()
}

/// The tone from Host time `host0` for `seconds`, in `chunk`-frame chunks, through the packetizer and
/// the encoder; each packet goes through an AUDIO_PACKETS message on the wire, is decoded at once and
/// placed on a timeline by its `captureUS`. `gapAt`: chunks dropped there (a gap of `gapChunks`), so a
/// new segment starts; the encoder is reset for it as the pipeline does, and the decoder as the Viewer
/// does for a segment's first packet.
private func run(chunk: Int, seconds: Double, gapAt: Int? = nil, gapChunks: Int = 0) throws -> Run {
    var r = Run()
    let F = AudioPacketizer.packetSize(firstChunkFrames: chunk)
    let enc = try AudioEncoder(framesPerPacket: F)
    r.framesPerPacket = enc.framesPerPacket
    r.priming = enc.priming
    r.cookie = enc.cookie
    let dec = try AudioDecoder(framesPerPacket: enc.framesPerPacket, cookie: enc.cookie)
    var packetizer = AudioPacketizer(framesPerPacket: enc.framesPerPacket, priming: enc.priming, channels: 2, sampleRate: rate)
    // Frame 0 at a Host time a quarter second past a whole one, as SyntheticAudio starts anywhere.
    let host0 = 5_000.25
    let tone = TestTone(sampleRate: rate, clockAtFrame0: host0)
    let total = Int(seconds * rate) / chunk
    // The decoded timeline, in frames from host0: each packet's samples at their stamp.
    var timeline = [Float](repeating: 0, count: Int((seconds + 1) * rate))
    var segmentStarts: [Int] = []
    var seq: UInt32 = 0
    for k in 0..<total {
        if let g = gapAt, k >= g, k < g + gapChunks { continue }
        if k == 0 || k == (gapAt ?? -1) + gapChunks { segmentStarts.append(k * chunk) }
        let c = PCMChunk(samples: tone.samples(from: k * chunk, frames: chunk), channels: 2, sampleRate: rate,
                         hostTime: host0 + Double(k * chunk) / rate)
        for b in packetizer.push(c) {
            if b.segmentStart { enc.reset(); dec.reset() }
            guard let packet = enc.encode(b.samples) else { r.perBlock = false; continue }
            r.packets += 1
            r.bytes += packet.count
            // Over the wire, as the pipeline stamps it: captureUS is the block's Host time in µs.
            let sent = AudioPacketsMessage(epoch: 1, seq: seq, segmentStart: b.segmentStart,
                                           captureUS: HostClock.microseconds(fromSeconds: b.hostTime), packets: [packet])
            seq &+= 1
            guard let body = try? sent.encodedBody(), let got = AudioPacketsMessage.parse(body: body),
                  got == sent, let wirePacket = got.packets.first else { r.wire = false; continue }
            guard let (left, _) = dec.decode(wirePacket) else { r.decodedPerPacket = false; continue }
            if left.count != enc.framesPerPacket { r.decodedPerPacket = false }
            // The stamp: the Host time of the packet's first decoded frame, from captureUS.
            let stamp = got.captureSeconds(ofPacket: 0, framesPerPacket: enc.framesPerPacket, sampleRate: rate)
            let at = Int(((stamp - host0) * rate).rounded())
            // A segment's first `priming` frames are the codec's own, before its first captured frame.
            let skip = got.segmentStart ? enc.priming : 0
            for i in skip..<left.count where at + i >= 0 && at + i < timeline.count { timeline[at + i] = left[i] }
        }
    }
    r.clicks = clickOffsets(samples: timeline, firstFrameClock: host0,
                            seconds: Int(host0.rounded(.up))...Int((host0 + seconds).rounded(.down)))
    // Each segment's first packet, after its priming: the tone's own frames, the timeline being indexed
    // by the tone's frame (frame k at host0 + k ÷ rate).
    for start in segmentStarts {
        let from = start, to = start + enc.framesPerPacket - enc.priming
        let want = tone.samples(from: from, frames: to - from)
        var e = 0.0, sig = 0.0
        for i in 0..<(to - from) {
            let d = Double(timeline[from + i]) - Double(want[2 * i])
            e += d * d
            sig += Double(want[2 * i]) * Double(want[2 * i])
        }
        r.segmentStartErrors.append(10 * log10(max(e, 1e-30) / max(sig, 1e-30)))
    }
    return r
}

@Suite("Codec")
struct AudioCodecTests {
    @Test("480-frame chunks: ELD 480")
    func eld480() throws {
        let a = try run(chunk: 480, seconds: 6.5)
        check(a.framesPerPacket == 480 && a.priming == 240, "480-frame chunks: 480 frames a packet, 240 frames of priming (\(a.framesPerPacket), \(a.priming))")
        check(!a.cookie.isEmpty && a.cookie.count <= 64, "the magic cookie is there (\(a.cookie.count) bytes)")
        check(a.perBlock && a.packets == 650, "one packet for every block, from the first (\(a.packets))")
        check(a.wire, "every packet through AUDIO_PACKETS and back unchanged")
        check(a.decodedPerPacket, "each packet decodes on its own to 480 frames")
        check(a.clicks.count == 6 && a.clicks.values.allSatisfy { abs($0) <= 2 }, "every click at its whole second ±2 frames: \(a.clicks.sorted { $0.key < $1.key })")
    }

    @Test("1024-frame chunks: ELD 512")
    func eld512() throws {
        let b = try run(chunk: 1024, seconds: 6.5)
        check(b.framesPerPacket == 512 && b.priming == 256, "1024-frame chunks: 512 frames a packet, 256 frames of priming (\(b.framesPerPacket), \(b.priming))")
        check(b.perBlock && b.decodedPerPacket && b.wire, "one packet a block, 512 frames each")
        check(b.clicks.count == 6 && b.clicks.values.allSatisfy { abs($0) <= 2 }, "every click at its whole second ±2 frames: \(b.clicks.sorted { $0.key < $1.key })")
    }

    @Test("a gap: a new segment, the encoder reset, placed by its own stamps")
    func gaps() throws {
        let g = try run(chunk: 480, seconds: 6.5, gapAt: 230, gapChunks: 5)   // 50 ms missing at 2.3 s
        check(g.clicks.count == 6 && g.clicks.values.allSatisfy { abs($0) <= 2 }, "after a 50 ms gap: every click still at its second ±2 frames: \(g.clicks.sorted { $0.key < $1.key })")
        check(g.packets == 645, "nothing made for the gap, nothing flushed: 645 packets (\(g.packets))")
        check(g.segmentStartErrors.count == 2 && g.segmentStartErrors.allSatisfy { $0 < -20 },
              "both segments start clean (the encoder and the decoder reset): the first packet's kept frames within -20 dB of the tone: \(g.segmentStartErrors.map { Int($0) })")
        let g2 = try run(chunk: 1024, seconds: 6.5, gapAt: 180, gapChunks: 23)   // ~0.5 s missing across a second
        check(g2.clicks.values.allSatisfy { abs($0) <= 2 } && g2.clicks.count >= 5, "after a 0.5 s gap (512-frame packets): clicks at their seconds: \(g2.clicks.sorted { $0.key < $1.key })")
    }

    @Test("a late join: the first packet on a fresh decoder is not the signal")
    func lateJoin() throws {
        let enc = try AudioEncoder(framesPerPacket: 480)
        let tone = TestTone(sampleRate: rate, clockAtFrame0: 0.5)
        var packets: [Data] = []
        for k in 0..<60 { packets.append(try #require(enc.encode(tone.samples(from: k * 480, frames: 480)))) }
        let whole = try AudioDecoder(framesPerPacket: 480, cookie: enc.cookie)
        var reference: [[Float]] = []
        for p in packets { reference.append(try #require(whole.decode(p)).left) }
        let late = try AudioDecoder(framesPerPacket: 480, cookie: enc.cookie)
        func error(_ x: [Float], _ y: [Float]) -> Double {   // dB of the difference against the signal
            let e = zip(x, y).reduce(0.0) { $0 + Double(($1.0 - $1.1) * ($1.0 - $1.1)) }
            let s = y.reduce(0.0) { $0 + Double($1 * $1) }
            return 10 * log10(max(e, 1e-30) / max(s, 1e-30))
        }
        var errs: [Double] = []
        for i in 37..<43 { errs.append(error(try #require(late.decode(packets[i])).left, reference[i])) }
        check(errs[0] > -20, "a decoder joining at packet 37: its first packet is noise (\(Int(errs[0])) dB)")
        check(errs[3] < -100, "…and its fourth exact (\(Int(errs[3])) dB): the Viewer drops the first and fades in the next")
    }

    @Test("the busy signal's rate: 5 s at 120–140 kbps")
    func busySignal() throws {
        let enc = try AudioEncoder(framesPerPacket: 480)
        var random = LCG(seed: 42)
        var bytes = 0, packets = 0
        let n: Float = 0.063   // −24 dBFS
        for k in 0..<500 {
            var block = [Float](repeating: 0, count: 960)
            for i in 0..<480 {
                let t = Double(k * 480 + i) / rate
                let low: Double = 0.1 * sin(2 * .pi * 220 * t)
                let mid: Double = 0.07 * sin(2 * .pi * 1_375 * t)
                let high: Double = 0.05 * sin(2 * .pi * 5_100 * t)
                let tones = Float(low + mid + high)
                block[2 * i] = tones + n * Float(random.unit() * 2 - 1)
                block[2 * i + 1] = tones + n * Float(random.unit() * 2 - 1)
            }
            if let p = enc.encode(block) { bytes += p.count; packets += 1 }
        }
        let kbps = Double(bytes * 8) / 5 / 1000
        check(packets == 500 && (120...140).contains(kbps), "5 s of a busy signal: \(packets) packets, \(kbps) kbps")
        check(enc.bitrate == 128_000, "the encoder reads back 128 kbps (\(enc.bitrate))")
    }

    @Test("what the encoder and decoder refuse")
    func refusals() throws {
        check(AudioEncoder.sampleRate == 48_000 && AudioEncoder.channels == 2 && AudioEncoder.bitrate == 128_000, "48 kHz stereo at 128 kbps")
        check((try? AudioEncoder(framesPerPacket: 480))?.encode([Float](repeating: 0, count: 959)) == nil, "a block of the wrong size makes no packet")
        check((try? AudioDecoder(framesPerPacket: 0, cookie: Data())) == nil, "a decoder for 0-frame packets is refused")
        check((try? AudioDecoder(framesPerPacket: 8193, cookie: Data())) == nil, "a decoder for more than 8192 frames a packet is refused")
        check(AudioCodecID.supported == [.aacELD] && AudioCodecID.aacELD.description == "aac-eld", "the decoder plays aac-eld")
        let enc = try AudioEncoder(framesPerPacket: 480)
        check((try? AudioDecoder(framesPerPacket: 480, cookie: enc.cookie))?.decode(Data()) == nil, "an empty packet decodes to nothing")
        // The format the Host announces for this encoder is one the Viewer plays.
        let format = AudioFormatMessage(epoch: 1, framesPerPacket: UInt16(enc.framesPerPacket), primingFrames: UInt16(enc.priming),
                                        source: .test, cookie: enc.cookie)
        check(format.isPlayable && format.bitrate == UInt32(enc.bitrate), "the encoder's AUDIO_FORMAT is playable")
    }
}
