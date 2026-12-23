// DarkoAudio tests — the Host pipeline end to end: a tone, the packetizer, AAC-ELD, the epochs, and what
// reaches the darko stream's sink, read back and decoded.
// Copyright 2026 darko-display contributors. Licensed under the Apache License, Version 2.0 (see LICENSE).

import DarkoAudioCodec
import DarkoAudioHost
import DarkoAudioWire
import Foundation
import Testing

@Suite("Host pipeline")
struct AudioPipelineTests {
    /// `count` 10 ms chunks of the test tone from Host time `start`, into the pipeline on its queue.
    private func feed(_ source: HandSource, count: Int, from start: Double, on queue: DispatchQueue) async {
        let tone = TestTone(sampleRate: 48_000, clockAtFrame0: start)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async {
                for k in 0..<count {
                    source.onPCM?(PCMChunk(samples: tone.samples(from: k * 480, frames: 480), channels: 2, sampleRate: 48_000,
                                           hostTime: start + Double(k) * 0.01))
                }
                done.resume()
            }
        }
    }

    @Test("a tone: its format first, then packets in order, stamped on the Host clock, that decode")
    @MainActor
    func tone() async throws {
        let pipeline = AudioPipeline()
        pipeline.prepare()
        let sink = CollectingSink()
        pipeline.sink = sink
        let source = HandSource()
        let make: @MainActor (AudioKey) async -> AudioPipeline.Made = { _ in .source(source, line: "Audio: the test tone.") }
        pipeline.follow(.app(pid: 7, name: "Tone"), make: make)
        await pipeline.settle()
        check(pipeline.status?.capturing == true && pipeline.status?.source == "Tone" && pipeline.status?.kind == .app,
              "capturing the tone: \(String(describing: pipeline.status))")
        let start = HostClock.now()
        await feed(source, count: 70, from: start, on: pipeline.queue)
        pipeline.follow(.none, reason: "the test ended", make: make)
        await pipeline.settle()
        check(pipeline.status == nil, "nothing wanted: no status")
        await feed(source, count: 5, from: start + 0.7, on: pipeline.queue)

        let messages = sink.frames.compactMap(message(in:))
        check(messages.count == sink.frames.count, "every frame read back")
        guard case .format(let format)? = messages.first else {
            Issue.record("the first message is not AUDIO_FORMAT: \(messages.prefix(1))")
            return
        }
        check(format.isPlayable && format.framesPerPacket == 480 && format.primingFrames == 240 && format.source == .app
              && !format.cookie.isEmpty && format.label == "Tone", "the format: AAC-ELD 480/240, the app (\(format))")
        let packets = messages.dropFirst().compactMap { if case .packets(let p) = $0 { return p } else { return nil } }
        check(packets.count == 70 && messages.count == 71, "one format, a packet a chunk, none once stopped (\(packets.count))")
        check(packets.allSatisfy { $0.epoch == format.epoch && $0.packets.count == 1 }, "one packet a message, all of the format's epoch")
        check(packets.map(\.seq) == Array(0..<UInt32(packets.count)), "seq from 0, in order, none missing")
        check(packets.first?.segmentStart == true && packets.dropFirst().allSatisfy { !$0.segmentStart }, "one segment")
        // captureUS: the Host's mach µs of each packet's first decoded sample, 10 ms apart (480 frames),
        // the first one priming (5 ms) before the tone's first frame.
        let steps = zip(packets, packets.dropFirst()).map { Int64($1.captureUS) - Int64($0.captureUS) }
        check(steps.allSatisfy { abs($0 - 10_000) <= 1 }, "captureUS 10 ms apart, ±1 µs: \(Set(steps).sorted())")
        let first = packets.first?.captureUS ?? 0
        check(first == HostClock.microseconds(fromSeconds: start - 0.005), "captureUS on the Host clock: \(first) from \(start) s, less the priming")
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
        let source = HandSource()
        let make: @MainActor (AudioKey) async -> AudioPipeline.Made = { _ in .source(source, line: "Audio: by hand.") }
        for run in 0..<2 {
            pipeline.follow(.desktop(), make: make)
            await pipeline.settle()
            await feed(source, count: 20, from: 1_000 + Double(run) * 10, on: pipeline.queue)
            pipeline.follow(.none, reason: "off", make: make)
            await pipeline.settle()
        }

        let messages = sink.frames.compactMap(message(in:))
        check(messages.count == sink.frames.count, "every frame read back")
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
        check(epochs.allSatisfy { seqs[$0] == Array(0..<20) }, "each epoch's seq from 0: \(seqs.mapValues(\.count))")
    }

    @Test("the Host clock's seconds as captureUS: whole µs, truncated")
    func hostClock() {
        check(HostClock.microseconds(fromSeconds: 5_000.25) == 5_000_250_000, "whole µs")
        check(HostClock.microseconds(fromSeconds: 1.0000019) == 1_000_001, "truncated, as Glass Act's FRAME captureUS")
        check(HostClock.microseconds(fromSeconds: -1) == 0 && HostClock.microseconds(fromSeconds: .nan) == 0
              && HostClock.microseconds(fromSeconds: .infinity) == 0, "before boot or not finite: 0")
    }
}
