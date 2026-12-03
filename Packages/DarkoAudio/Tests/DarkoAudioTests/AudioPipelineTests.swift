// DarkoAudio tests — the Host pipeline end to end: the synthetic tone, the packetizer, AAC-ELD, the epochs,
// and what reaches the darko stream's sink, read back through the deframer and decoded.
// Copyright 2026 darko-display contributors. Licensed under the Apache License, Version 2.0 (see LICENSE).

import DarkoAudioCodec
import DarkoAudioHost
import DarkoAudioWire
import Foundation
import Testing

@Suite("Host pipeline")
struct AudioPipelineTests {
    /// What the sink got, read back as the Viewer's deframer reads the darko stream.
    private func received(_ sink: CollectingSink) -> (messages: [AudioStreamMessage], malformed: Bool) {
        var d = AudioStreamDeframer()
        var messages: [AudioStreamMessage] = []
        for frame in sink.frames {
            d.append(frame)
            while let e = d.next() {
                if case .message(let m) = e { messages.append(m) }
            }
        }
        return (messages, d.isMalformed)
    }

    private func drain(_ queue: DispatchQueue) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in queue.async { c.resume() } }
    }

    @Test("the test tone: its format first, then packets in order, stamped on the Host clock, that decode")
    @MainActor
    func testTone() async throws {
        let pipeline = AudioPipeline()
        pipeline.prepare()
        let sink = CollectingSink()
        pipeline.sink = sink
        let make: @MainActor (AudioKey) async -> AudioPipeline.Made = { _ in
            .source(SyntheticAudio(queue: pipeline.queue, environment: [:], isolatedStarts: true), line: "Audio: the test tone.")
        }
        let startUS = HostClock.nowUS
        pipeline.follow(.test, make: make)
        await pipeline.settle()
        check(pipeline.status?.capturing == true && pipeline.status?.wireStatus == .capturing && pipeline.status?.kind == .test,
              "capturing the test tone: \(String(describing: pipeline.status))")
        try await Task.sleep(for: .milliseconds(400))
        // A reopened darko stream gets the live format again, ahead of the packets after it.
        pipeline.resendCurrentFormat()
        try await Task.sleep(for: .milliseconds(300))
        pipeline.follow(.none, reason: "the test ended", make: make)
        await pipeline.settle()
        await drain(pipeline.queue)
        let endUS = HostClock.nowUS
        check(pipeline.status == nil && pipeline.currentFormat == nil, "nothing wanted: no status, no live format")

        let (messages, malformed) = received(sink)
        check(!malformed, "every frame read back")
        guard case .format(let format)? = messages.first else {
            Issue.record("the first message is not AUDIO_FORMAT: \(messages.prefix(1))")
            return
        }
        check(format.isPlayable && format.framesPerPacket == 480 && format.primingFrames == 240 && format.source == .test
              && !format.cookie.isEmpty && format.label == "", "the format: AAC-ELD 480/240, the test tone (\(format))")
        let packets = messages.compactMap { if case .packets(let p) = $0 { return p } else { return nil } }
        let formats = messages.compactMap { if case .format(let f) = $0 { return f } else { return nil } }
        check(formats.count == 2 && formats.allSatisfy { $0 == format }, "the format resent once, unchanged (\(formats.count))")
        check(packets.count >= 20, "packets for 0.7 s of the tone (\(packets.count))")
        check(packets.allSatisfy { $0.epoch == format.epoch && $0.packets.count == 1 }, "one packet a message, all of the format's epoch")
        check(packets.map(\.seq) == Array(0..<UInt32(packets.count)), "seq from 0, in order, none missing")
        check(packets.first?.segmentStart == true && packets.dropFirst().allSatisfy { !$0.segmentStart }, "one segment")
        // captureUS: the Host's mach µs of each packet's first decoded sample, 10 ms apart (480 frames),
        // the first one priming (5 ms) before the tone's first frame.
        let steps = zip(packets, packets.dropFirst()).map { Int64($1.captureUS) - Int64($0.captureUS) }
        check(steps.allSatisfy { abs($0 - 10_000) <= 1 }, "captureUS 10 ms apart, ±1 µs: \(Set(steps).sorted())")
        let first = packets.first?.captureUS ?? 0
        check(first + 5_000 >= startUS && first <= endUS, "captureUS on the Host clock: \(first) within \(startUS)…\(endUS) (less the priming)")
        check(pipeline.counters.packetsOut == packets.count && pipeline.counters.epochs == 1 && pipeline.counters.gaps == 0,
              "counters: \(pipeline.counters)")
        let decoder = try AudioDecoder(framesPerPacket: Int(format.framesPerPacket), cookie: format.cookie)
        let decoded = packets.compactMap { decoder.decode($0.packets[0]) }
        check(decoded.count == packets.count && decoded.allSatisfy { $0.left.count == 480 && $0.right.count == 480 }, "every packet decodes to 480 frames")
        // The tone (−30 dBFS, 440 Hz) is in there: the decoded level after the first packets.
        let tail = decoded.dropFirst(4).flatMap(\.left)
        let rms = (tail.reduce(0.0) { $0 + Double($1 * $1) } / Double(max(1, tail.count))).squareRoot()
        check(rms > 0.01 && rms < 0.06, "the tone's level comes back (rms \(rms))")
    }

    @Test("a source started again is a new epoch, its format first and its seq from 0")
    @MainActor
    func newEpoch() async throws {
        let pipeline = AudioPipeline()
        let sink = CollectingSink()
        pipeline.sink = sink
        let make: @MainActor (AudioKey) async -> AudioPipeline.Made = { key in
            .source(SyntheticAudio(queue: pipeline.queue, pitch: key == .test ? 440 : 660, environment: [:], isolatedStarts: true),
                    line: "Audio: \(key).")
        }
        pipeline.follow(.test, make: make)
        await pipeline.settle()
        try await Task.sleep(for: .milliseconds(200))
        pipeline.follow(.none, reason: "off", make: make)
        await pipeline.settle()
        pipeline.follow(.test, make: make)
        await pipeline.settle()
        try await Task.sleep(for: .milliseconds(200))
        pipeline.follow(.none, reason: "the test ended", make: make)
        await pipeline.settle()
        await drain(pipeline.queue)

        let (messages, malformed) = received(sink)
        check(!malformed, "every frame read back")
        var epochs: [UInt16] = []
        var seqs: [UInt16: [UInt32]] = [:]
        var formatFirst = true
        for m in messages {
            switch m {
            case .format(let f): epochs.append(f.epoch)
            case .packets(let p):
                if epochs.last != p.epoch { formatFirst = false }
                seqs[p.epoch, default: []].append(p.seq)
            }
        }
        check(epochs.count == 2 && epochs[1] == epochs[0] &+ 1, "two epochs, one after the other: \(epochs)")
        check(formatFirst, "each epoch's format before its packets")
        check(epochs.allSatisfy { (seqs[$0] ?? []) == Array(0..<UInt32(seqs[$0]?.count ?? 0)) && (seqs[$0]?.count ?? 0) > 5 },
              "each epoch's seq from 0: \(seqs.mapValues(\.count))")
        check(pipeline.counters.epochs == 2, "counters: \(pipeline.counters)")
    }

    @Test("the Host clock is mach uptime in µs, truncated")
    func hostClock() {
        let a = HostClock.nowUS, s = HostClock.now(), b = HostClock.nowUS
        check(Double(a) / 1e6 <= s + 1e-6 && s <= Double(b) / 1e6 + 1e-6, "seconds and µs read the same clock")
        check(HostClock.microseconds(fromSeconds: 5_000.25) == 5_000_250_000, "whole µs")
        check(HostClock.microseconds(fromSeconds: 1.0000019) == 1_000_001, "truncated, as Glass Act's FRAME captureUS")
        check(HostClock.microseconds(fromSeconds: -1) == 0 && HostClock.microseconds(fromSeconds: .nan) == 0
              && HostClock.microseconds(fromSeconds: .infinity) == 0, "before boot or not finite: 0")
    }

    @Test("the synthetic tone's clicks land on whole seconds of the Host clock")
    func toneOnHostClock() {
        let rate = 48_000.0
        let tone = TestTone(sampleRate: rate, clockAtFrame0: 1_000.75)
        // Frame 12,000 is at 1,001.0 s: the click starts there.
        let before = tone.samples(from: 11_900, frames: 100)
        let at = tone.samples(from: 12_000, frames: 100)
        let peak = { (s: [Float]) in s.map { abs($0) }.max() ?? 0 }
        check(peak(at) > 0.3 && peak(before) < 0.05, "a click at the whole second (\(peak(at)) against \(peak(before)))")
    }
}
