// DarkoAudio tests — silence suppression (DTX): the gate by hand, the Host pipeline before and after, the first
// sound after a silence decoded through the Viewer's playout, and the Viewer's output kept running.
// Copyright 2026 darko-display contributors. Licensed under the Apache License, Version 2.0 (see LICENSE).

import DarkoAudioCodec
@testable import DarkoAudioHost
@testable import DarkoAudioPlayout
import DarkoAudioWire
import Foundation
import Testing

private let rate = 48_000.0

// MARK: - Blocks and PCM

/// A block of silence, and one of a tone, at 480 and 512 frames (made once).
private let blocks = [480, 512].reduce(into: [Int: (silent: [Float], sound: [Float])]()) { all, F in
    all[F] = ([Float](repeating: 0, count: 2 * F), (0..<(2 * F)).map { 0.1 * sin(Float($0 / 2) * 0.0576) })
}
private func silent(_ F: Int = 480) -> [Float] { blocks[F]!.silent }
private func sound(_ F: Int = 480) -> [Float] { blocks[F]!.sound }

/// Block `index` of a segment whose first frame is at Host time `start`, stamped as the packetizer stamps it
/// (frame index × F − P).
private func block(_ index: Int, F: Int = 480, start: Double = 1_000, _ samples: [Float]) -> AudioBlock {
    AudioBlock(samples: samples, index: index, segmentStart: index == 0, hostTime: start + Double(index * F - F / 2) / rate)
}

/// `seconds` of PCM in `frames`-frame chunks from Host time `start`: frame f is `signal(f)` on both channels.
private func pcm(seconds: Double, frames: Int = 960, start: Double = 2_000, _ signal: (Int) -> Float) -> [PCMChunk] {
    (0..<(Int(seconds * rate) / frames)).map { k in
        var s = [Float](repeating: 0, count: 2 * frames)
        for i in 0..<frames {
            let v = signal(k * frames + i)
            s[2 * i] = v
            s[2 * i + 1] = v
        }
        return PCMChunk(samples: s, channels: 2, sampleRate: rate, hostTime: start + Double(k * frames) / rate)
    }
}

private func tone(_ f: Int, hz: Float = 440, level: Float = 0.1) -> Float { level * sin(2 * .pi * hz * Float(f) / Float(rate)) }

/// dB of the difference against the signal.
private func errorDB(_ got: ArraySlice<Float>, _ want: ArraySlice<Float>) -> Double {
    var e = 0.0, s = 0.0
    for (g, w) in zip(got, want) {
        e += Double(g - w) * Double(g - w)
        s += Double(w) * Double(w)
    }
    return 10 * log10(max(e, 1e-30) / max(s, 1e-30))
}

// MARK: - The gate

@Suite("Silence suppression: the gate")
struct AudioSilenceGateTests {
    @Test("Silence: sent as before for 0.4 s, then a packet a second, each a segment of its own", arguments: [480, 512])
    func silence(F: Int) {
        var g = AudioSilenceGate(framesPerPacket: F, sampleRate: rate)
        let soundBlocks = Int(rate) / F, silentBlocks = Int(60 * rate) / F
        var sent: [AudioBlock] = []
        for i in 0..<(soundBlocks + silentBlocks) {
            let out = g.admit(block(i, F: F, i < soundBlocks ? sound(F) : silent(F)))
            check(out.count <= 1, "block \(i): never more than itself in a silence")
            sent += out
        }
        let afterSound = sent.filter { $0.index >= soundBlocks }
        let hangover = afterSound.filter { !$0.segmentStart }
        check(hangover.count == Int(AudioSilenceGate.hangover * rate) / F && hangover.map(\.index) == Array(soundBlocks..<(soundBlocks + hangover.count)),
              "the first 0.4 s of silence as before, one segment with the sound (\(hangover.count) blocks)")
        let keepalives = afterSound.filter(\.segmentStart)
        check(keepalives.count == afterSound.count - hangover.count && keepalives.count == g.keepalives,
              "after it, only keepalives, each a segment's start (\(keepalives.count))")
        let spacing = zip([hangover.last!] + keepalives, keepalives).map { $1.hostTime - $0.hostTime }
        let blockSeconds = Double(F) / rate
        check(spacing.allSatisfy { $0 >= 1 - blockSeconds && $0 <= 1 + blockSeconds },
              "one a second: \(Set(spacing.map { Int(($0 * 1000).rounded()) }).sorted()) ms apart")
        let quietSeconds = 60 - AudioSilenceGate.hangover
        let pps = Double(keepalives.count) / quietSeconds
        check(pps <= 1 && keepalives.count >= 58, "\(String(format: "%.2f", pps)) packets a second past the hangover (\(keepalives.count) in \(quietSeconds) s)")
        check(g.silences == 1 && g.resumes == 0 && g.quiet, "one silence, still quiet")
        check(g.suppressed + afterSound.count + 1 == silentBlocks, "every silent block sent, suppressed, or held last (\(g.suppressed) suppressed)")
    }

    @Test("Sound after a silence: the block before it first, as a segment's start, then the sound in the same segment, each with its own stamp")
    func resume() {
        var g = AudioSilenceGate(framesPerPacket: 480, sampleRate: rate)
        var outs: [[AudioBlock]] = []
        for i in 0..<400 { outs.append(g.admit(block(i, i < 100 || i >= 300 ? sound() : silent()))) }
        check(outs[299].isEmpty, "the block before the sound was held back")
        let at = outs[300]
        check(at.count == 2 && at[0].index == 299 && at[0].segmentStart && at[0].samples == silent()
              && at[1].index == 300 && !at[1].segmentStart && at[1].samples == sound(),
              "the pre-roll (block 299, a segment's start), then the sound (block 300, the same segment): \(at.map { ($0.index, $0.segmentStart) })")
        check(at[0].hostTime == block(299, silent()).hostTime && at[1].hostTime == block(300, sound()).hostTime,
              "each keeps the packetizer's stamp: a reset encoder's first packet decodes, after its priming, to its block's first frame")
        check(outs[301...].allSatisfy { $0.count == 1 && !$0[0].segmentStart }, "then on, as one segment")
        check(g.resumes == 1 && g.silences == 1 && !g.quiet, "one silence, one resume")

        // Sound right after a keepalive: it follows the keepalive (sent), so no pre-roll and no new segment.
        guard let keepalive = outs.firstIndex(where: { $0.count == 1 && $0[0].index > 140 && $0[0].segmentStart }) else {
            Issue.record("no keepalive")
            return
        }
        var k = AudioSilenceGate(framesPerPacket: 480, sampleRate: rate)
        for i in 0...keepalive { _ = k.admit(block(i, i < 100 ? sound() : silent())) }
        let after = k.admit(block(keepalive + 1, sound()))
        check(after.count == 1 && after[0].index == keepalive + 1 && !after[0].segmentStart && k.resumes == 1,
              "sound right after a keepalive (block \(keepalive)): it follows it, unflagged, no pre-roll")
    }

    @Test("Quiet sound is never held back: noise at −60 and −90 dBFS, one sample over the threshold, a NaN; under it is silence")
    func quietIsNotSilence() {
        var lcg = LCG(seed: 7)
        func noise(_ amplitude: Float) -> [Float] { (0..<960).map { _ in amplitude * Float(lcg.unit() * 2 - 1) } }
        let cases: [(String, () -> [Float])] = [
            ("−60 dBFS noise", { noise(0.001) }),
            ("−90 dBFS noise", { noise(3.2e-5) }),
            ("one sample a block at 1.5e-5", { var z = silent(); z[517] = 1.5e-5; return z }),
            ("a NaN", { var z = silent(); z[3] = .nan; return z }),
        ]
        for (what, make) in cases {
            var g = AudioSilenceGate(framesPerPacket: 480, sampleRate: rate)
            var all = true
            for i in 0..<3000 {
                let out = g.admit(block(i, make()))
                if out.count != 1 || out[0].index != i || out[0].segmentStart != (i == 0) { all = false }
            }
            check(all && g.suppressed == 0 && g.keepalives == 0 && g.silences == 0, "\(what): 30 s, every block sent as before")
        }
        var under = AudioSilenceGate(framesPerPacket: 480, sampleRate: rate)
        for i in 0..<3000 { _ = under.admit(block(i, noise(0.9e-5))) }
        check(under.silences == 1 && under.suppressed > 2800, "noise under −100 dBFS is digital silence: held back (\(under.suppressed))")
        check(AudioSilenceGate.isSilent(silent()) && !AudioSilenceGate.isSilent([0, 1e-5]) && AudioSilenceGate.isSilent([0, -0.99e-5]),
              "the threshold: under 1e-5 in magnitude")
    }

    @Test("Pauses under 0.4 s never stop the stream")
    func shortPauses() {
        var g = AudioSilenceGate(framesPerPacket: 480, sampleRate: rate)
        var i = 0, all = true
        for _ in 0..<20 {
            for _ in 0..<100 { if g.admit(block(i, sound())).count != 1 { all = false }; i += 1 }
            for _ in 0..<40 { if g.admit(block(i, silent())).count != 1 { all = false }; i += 1 }   // 0.4 s
        }
        check(all && g.silences == 0 && g.suppressed == 0, "20 pauses of 0.4 s: every block sent")
    }

    @Test("A gap in the capture while silent: the block held back goes, and sound at the new segment's start goes alone")
    func captureGap() {
        var g = AudioSilenceGate(framesPerPacket: 480, sampleRate: rate)
        for i in 0..<200 { _ = g.admit(block(i, i < 50 ? sound() : silent())) }
        check(g.quiet, "quiet before the gap")
        let suppressed = g.suppressed
        let first = g.admit(block(0, start: 1_005, sound()))
        check(first.count == 1 && first[0].index == 0 && first[0].segmentStart && g.suppressed == suppressed + 1 && g.resumes == 1,
              "the new segment's first block alone, flagged; the old segment's held block counted suppressed")
        // A new segment that starts silent while quiet: held, and sound in it starts a block early as usual.
        var h = AudioSilenceGate(framesPerPacket: 480, sampleRate: rate)
        for i in 0..<200 { _ = h.admit(block(i, i < 50 ? sound() : silent())) }
        var outs: [[AudioBlock]] = []
        for i in 0..<8 { outs.append(h.admit(block(i, start: 1_005, i < 5 ? silent() : sound()))) }
        check(outs[5].count == 2 && outs[5][0].index == 4 && outs[5][0].segmentStart && outs[5][1].index == 5 && !outs[5][1].segmentStart,
              "sound within the new segment: its pre-roll from the same segment (\(outs[5].map { ($0.index, $0.segmentStart) }))")
    }

    @Test("Random sound, silence and gaps: each packet decodes where it is, sound always goes, silence never waits past the interval")
    func randomRuns() {
        var r = LCG(seed: 20_261_204)
        var resumes = 0, silences = 0
        for run in 0..<120 {
            let F = r.unit() < 0.3 ? 512 : 480
            let interval = r.unit() < 0.5 ? 1 : 0.3 + 1.7 * r.unit()
            var g = AudioSilenceGate(framesPerPacket: F, sampleRate: rate, keepaliveInterval: interval)
            var start = 1_000.0, index = 0, segment = 0
            var quietRun = r.unit() < 0.5, left = Int(r.unit() * 300)
            var last: (segment: Int, index: Int, time: Double)?
            var seen = Set<[Int]>(), total = 0, sentCount = 0, heldLast = false
            var bad: [String] = []
            for _ in 0..<3_000 {
                if r.unit() < 0.002 {
                    // A gap in the capture: a new segment.
                    segment += 1
                    start += Double(index * F) / rate + 0.02 + r.unit()
                    index = 0
                }
                if left == 0 { quietRun.toggle(); left = Int(r.unit() * (quietRun ? 400 : 150)) + 1 }
                left -= 1
                let silentNow = quietRun || r.unit() < 0.02
                let b = block(index, F: F, start: start, silentNow ? silent(F) : sound(F))
                let out = g.admit(b)
                total += 1
                for o in out {
                    if !seen.insert([segment, o.index]).inserted { bad.append("block \(segment).\(o.index) sent twice") }
                    if !o.segmentStart, last.map({ $0.segment != segment || $0.index != o.index - 1 }) ?? true {
                        bad.append("block \(segment).\(o.index) unflagged after \(String(describing: last))")
                    }
                    if o.segmentStart, o.index != 0, !AudioSilenceGate.isSilent(o.samples) {
                        // Sound mid-segment always has the block before it sent first (a pre-roll or a keepalive).
                        bad.append("sound \(segment).\(o.index) flagged mid-segment")
                    }
                    last = (segment, o.index, o.hostTime)
                    sentCount += 1
                }
                if !silentNow, out.last?.index != index { bad.append("sound \(segment).\(index) not sent") }
                if let l = last, b.hostTime - l.time >= interval - 0.5 * Double(F) / rate, out.isEmpty {
                    bad.append("silence waited \(b.hostTime - l.time) s")
                }
                heldLast = out.isEmpty
                index += 1
                if bad.count > 3 { break }
            }
            check(bad.isEmpty, "run \(run): \(bad.prefix(3))")
            check(sentCount + g.suppressed + (heldLast ? 1 : 0) == total, "run \(run): every block sent once, suppressed, or held last")
            resumes += g.resumes
            silences += g.silences
        }
        check(resumes > 300 && silences > 300, "\(silences) silences and \(resumes) resumes")
    }
}

// MARK: - The Host pipeline

/// A source the test drives: its chunks reach the pipeline, on its queue, when the test hands them over.
private final class HandSource: AudioSource, @unchecked Sendable {
    var onPCM: (@Sendable (PCMChunk) -> Void)?
    var onStopped: (@Sendable (String) -> Void)?
    func start() async throws {}
    func stop() async {}
}

/// What a pipeline made and when: the Host time the chunk that made it was whole.
private final class Emitted: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [(message: AudioStreamMessage, at: Double)] = []
    private var now = 0.0
    func chunk(endsAt t: Double) { lock.withLock { now = t } }
    func add(_ m: AudioStreamMessage) { lock.withLock { all.append((m, now)) } }
    var messages: [(message: AudioStreamMessage, at: Double)] { lock.withLock { all } }
}

private typealias Stream = [(message: AudioStreamMessage, at: Double)]

/// `chunks` through a pipeline on their own Host time, silence suppressed or (`suppress` false) every block a
/// packet as before: every message it made and when, the frames its sink got, and its counters.
@MainActor
private func host(_ chunks: [PCMChunk], suppress: Bool = true) async -> (stream: Stream, frames: [Data], counters: AudioPipeline.Counters) {
    let pipeline = AudioPipeline(suppressesSilence: suppress)
    let sink = CollectingSink()
    pipeline.sink = sink
    let made = Emitted()
    pipeline.onFormat = { made.add(.format($0)) }
    pipeline.onPackets = { made.add(.packets($0)) }
    let source = HandSource()
    let make: @MainActor (AudioKey) async -> AudioPipeline.Made = { _ in .source(source, line: "Audio: by hand.") }
    pipeline.follow(.test, make: make)
    await pipeline.settle()
    // On the pipeline's queue, without holding the main actor meanwhile (other tests need it on time).
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        pipeline.queue.async {
            for c in chunks {
                made.chunk(endsAt: c.hostTime + Double(c.frames) / c.sampleRate)
                source.onPCM?(c)
            }
            done.resume()
        }
    }
    pipeline.follow(.none, reason: "the test ended", make: make)
    await pipeline.settle()
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in pipeline.queue.async { c.resume() } }
    return (made.messages, sink.frames, pipeline.counters)
}

private func packets(_ s: Stream) -> [(p: AudioPacketsMessage, at: Double)] {
    s.compactMap { if case .packets(let p) = $0.message { (p, $0.at) } else { nil } }
}

/// The pipeline's loop by hand (packetizer, gate, encoder), as `AudioPipeline.took` runs it; `preRoll` false
/// leaves a resume's pre-roll out, so the sound's first block starts its own segment.
private func byHand(_ chunks: [PCMChunk], preRoll: Bool) throws -> Stream {
    let F = AudioPacketizer.packetSize(firstChunkFrames: chunks[0].frames)
    let enc = try AudioEncoder(framesPerPacket: F)
    var p = AudioPacketizer(framesPerPacket: F, priming: enc.priming, channels: 2, sampleRate: rate)
    var g = AudioSilenceGate(framesPerPacket: F, sampleRate: rate)
    var out: Stream = [(.format(AudioFormatMessage(epoch: 1, framesPerPacket: UInt16(F), primingFrames: UInt16(enc.priming),
                                                    source: .test, cookie: enc.cookie)), chunks[0].hostTime)]
    var seq: UInt32 = 0
    for c in chunks {
        let at = c.hostTime + Double(c.frames) / rate
        for b in p.push(c) {
            var blocks = g.admit(b)
            if !preRoll, blocks.count == 2 {
                blocks = [blocks[1]]
                blocks[0].segmentStart = true
            }
            for b in blocks {
                if b.segmentStart { enc.reset() }
                guard let packet = enc.encode(b.samples) else { continue }
                out.append((.packets(AudioPacketsMessage(epoch: 1, seq: seq, segmentStart: b.segmentStart,
                                                         captureUS: HostClock.microseconds(fromSeconds: b.hostTime), packets: [packet])), at))
                seq &+= 1
            }
        }
    }
    return out
}

/// The Viewer's playout without its engine: AudioPlayout's plans, the real decoder, and the player's timeline
/// filled as AudioOutput fills its player (the frame changed, the fades, at its place or after the part before).
/// Viewer time is the Host's (the floor takes any offset); sample s of the timeline goes out at t0 + s ÷ rate.
private final class Playout {
    var model = AudioPlayout()
    var decoder: AudioDecoder?
    var F = 480
    var kept: [Int: (left: [Float], right: [Float])] = [:]
    var timeline: [Float]
    /// What was decoded and kept, each packet at its stamp (as the codec tests place it): the sound itself,
    /// before the playout's fades and frame changes.
    var content: [Float]
    let t0: Double
    var end: Double?
    /// Each part as it went onto the timeline, and where.
    var placed: [(s: AudioPlayout.Schedule, at: Double)] = []
    var jumps = 0
    var second = AudioPlayout.Second()

    init(t0: Double, seconds: Double) {
        self.t0 = t0
        timeline = [Float](repeating: 0, count: Int(seconds * rate))
        content = timeline
        model.latency(output: 0.010, io: 0.005, refresh: 1.0 / 60, streamFPS: 60)
        model.rtt(median: 0.005)
    }

    func run(_ stream: Stream, transit: Double = 0.003) throws {
        for (m, at) in stream {
            let now = at + transit
            tick(until: now)
            switch m {
            case .format(let f):
                guard model.format(epoch: Int(f.epoch), framesPerPacket: Int(f.framesPerPacket),
                                   primingFrames: Int(f.primingFrames), cookie: f.cookie) else { continue }
                F = Int(f.framesPerPacket)
                decoder = try AudioDecoder(framesPerPacket: F, cookie: f.cookie)
            case .packets(let p):
                read(now)
                let plan = model.packet(epoch: Int(p.epoch), seq: p.seq, stamp: Double(p.captureUS) / 1e6,
                                        segmentStart: p.segmentStart, now: now)
                if plan.decode, let decoder {
                    if plan.resetFirst { decoder.reset() }
                    if let id = plan.id, let (l, r) = decoder.decode(p.packets[0]) {
                        kept[id] = (Array(l.suffix(F - plan.dropFront)), Array(r.suffix(F - plan.dropFront)))
                        let i0 = Int(((Double(p.captureUS) / 1e6 - t0) * rate).rounded()) + plan.dropFront
                        for (k, v) in l.suffix(F - plan.dropFront).enumerated() where i0 + k >= 0 && i0 + k < content.count {
                            content[i0 + k] = v
                        }
                    }
                }
                apply(plan.output)
            }
        }
        tick(until: .infinity)
        second = model.takeSecond(now: t0 + Double(timeline.count) / rate)
    }

    private func read(_ now: Double) { apply(model.played(sample: (now - t0) * rate, at: now, now: now)) }

    private func tick(until now: Double) {
        var n = 0
        while let d = model.deadline, d <= now, n < 1_000 {
            read(d)
            apply(model.tick(now: d))
            n += 1
        }
    }

    private func apply(_ out: AudioPlayout.Output) {
        if model.takeJump() != nil { jumps += 1 }
        for id in out.discards { kept[id] = nil }
        for s in out.schedules {
            guard let pcm = kept[s.id] else { continue }
            let to = min(s.offset + s.count, pcm.left.count)
            var l = Array(pcm.left[s.offset..<to]), r = Array(pcm.right[s.offset..<to])
            if s.change != 0 { AudioPlayout.change(&l, &r, by: s.change) }
            if s.fadeIn { AudioPlayout.fade(&l, in: true) }
            if s.fadeOut { AudioPlayout.fade(&l, in: false) }
            let start = s.at ?? end ?? s.start
            let i0 = Int(start.rounded())
            for (k, v) in l.enumerated() where i0 + k >= 0 && i0 + k < timeline.count { timeline[i0 + k] = v }
            end = start + Double(l.count)
            placed.append((s, start))
            if s.part == .tail { kept[s.id] = nil }
        }
    }

    /// The part that played Host time `stamp` (a body, or a tail from its offset in the packet), and where
    /// its first frame went.
    func part(playing stamp: Double) -> (s: AudioPlayout.Schedule, at: Double, from: Double)? {
        placed.lazy.map { (s: $0.s, at: $0.at, from: $0.s.stamp + Double($0.s.offset) / rate) }
            .last { $0.from <= stamp + 1e-9 && stamp < $0.from + Double($0.s.count) / rate }
    }

    /// The timeline's `count` frames from where Host time `stamp` was played.
    func heard(from stamp: Double, count: Int) -> ArraySlice<Float>? {
        guard let p = part(playing: stamp) else { return nil }
        let i = Int((p.at + (stamp - p.from) * rate).rounded())
        guard i >= 0, i + count <= timeline.count else { return nil }
        return timeline[i..<(i + count)]
    }

    /// The decoded sound's `count` frames from Host time `stamp`.
    func decoded(from stamp: Double, count: Int) -> ArraySlice<Float> {
        let i = Int(((stamp - t0) * rate).rounded())
        return content[i..<(i + count)]
    }
}

@Suite("Silence suppression: the Host pipeline")
struct AudioSilencePipelineTests {
    @Test("An idle Mac: 100 packets a second of AAC-ELD silence before, one now, on the same wire", arguments: [960, 1024])
    @MainActor
    func idleMac(chunk: Int) async throws {
        // A second of a tone, then a minute of digital silence, in ScreenCaptureKit's 960-frame buffers (or 1024).
        let input = pcm(seconds: 61, frames: chunk) { $0 < Int(rate) ? tone($0) : 0 }
        let before = await host(input, suppress: false)
        let after = await host(input)
        let start = input[0].hostTime
        func measure(_ s: Stream) -> (pps: Double, aac: Double, stream: Double, packets: Int) {
            // The silence past the hangover: from 2 s to the end.
            let from = start + 2, to = start + 61
            let ps = packets(s).filter { $0.at > from && $0.at <= to }.map(\.p)
            let aac = ps.reduce(0) { $0 + $1.packets.reduce(0) { $0 + $1.count } }
            let framed = ps.reduce(0) { $0 + ((try? AudioStreamMessage.packets($1).framed().count) ?? 0) }
            let seconds = to - from
            return (Double(ps.count) / seconds, Double(aac) / seconds, Double(framed) / seconds, ps.count)
        }
        let b = measure(before.stream), a = measure(after.stream)
        let F = AudioPacketizer.packetSize(firstChunkFrames: chunk)
        let line = "Silence suppression, \(chunk)-frame chunks (\(F)-frame packets), 59 s of digital silence past the hangover: "
            + "before \(String(format: "%.2f", b.pps)) packets/s, \(String(format: "%.0f", b.aac)) B/s of AAC-ELD, \(String(format: "%.0f", b.stream)) B/s of darko-stream TLVs; "
            + "after \(String(format: "%.2f", a.pps)) packets/s, \(String(format: "%.1f", a.aac)) B/s of AAC-ELD, \(String(format: "%.1f", a.stream)) B/s of darko-stream TLVs"
        print(line)
        check(abs(b.pps - rate / Double(F)) < 0.1, "before: every block a packet (\(b.pps) a second)")
        check(a.pps <= 1 && a.packets >= 57, "after: at most one a second (\(a.pps))")

        // The same wire: what the sink got reads back through the Viewer's deframer, format first, one
        // packet a message of the format's epoch, seq from 0 with none missing.
        var d = AudioStreamDeframer()
        var read: [AudioStreamMessage] = []
        for f in after.frames {
            d.append(f)
            while let e = d.next() { if case .message(let m) = e { read.append(m) } }
        }
        check(!d.isMalformed && read == after.stream.map(\.message), "every frame reads back, as made")
        guard case .format(let format)? = read.first else {
            Issue.record("the first message is not AUDIO_FORMAT")
            return
        }
        let ps = packets(after.stream).map(\.p)
        check(ps.allSatisfy { $0.epoch == format.epoch && $0.packets.count == 1 }, "one packet a message, all of the format's epoch")
        check(ps.map(\.seq) == Array(0..<UInt32(ps.count)), "seq from 0 in order, never skipping (\(ps.count) packets)")
        let steps = zip(ps, ps.dropFirst()).filter { !$1.segmentStart }.map { Int64($1.captureUS) - Int64($0.captureUS) }
        let packetUS = Int64((Double(F) / rate * 1e6).rounded())
        check(steps.allSatisfy { abs($0 - packetUS) <= 1 }, "a packet that does not start a segment is the one after the packet before it")
        // Every packet decodes, on a decoder reset at each segment's start as the Viewer resets it.
        let decoder = try AudioDecoder(framesPerPacket: Int(format.framesPerPacket), cookie: format.cookie)
        var decoded = 0
        for p in ps {
            if p.segmentStart { decoder.reset() }
            if let (l, _) = decoder.decode(p.packets[0]), l.count == F { decoded += 1 }
        }
        check(decoded == ps.count, "every packet decodes to \(F) frames (\(decoded) of \(ps.count))")
        let blocks = chunk * input.count / F
        let c = after.counters
        check(c.packetsOut == ps.count && c.epochs == 1 && c.gaps == 0, "counters: \(c)")
        check(c.packetsOut + c.packetsSuppressed + 1 == blocks && c.silences == 1 && c.resumes == 0
              && c.keepalives == ps.dropFirst().filter(\.segmentStart).count,
              "counters: \(c.packetsOut) sent + \(c.packetsSuppressed) suppressed + 1 held = \(blocks) blocks; \(c.keepalives) keepalives")
        check(before.counters.packetsOut == blocks && before.counters.packetsSuppressed == 0 && before.counters.keepalives == 0,
              "before: every block a packet (\(before.counters))")
    }

    @Test("Quiet sound through the pipeline (−60 dBFS noise): never held back")
    @MainActor
    func quietNoise() async {
        var lcg = LCG(seed: 11)
        var noise = [Float](repeating: 0, count: 10 * Int(rate))
        for i in noise.indices { noise[i] = 0.001 * Float(lcg.unit() * 2 - 1) }
        let input = pcm(seconds: 10) { noise[$0] }
        let r = await host(input)
        let c = r.counters
        check(c.packetsOut == 1_000 && c.packetsSuppressed == 0 && c.silences == 0 && c.keepalives == 0, "10 s, 1,000 packets: \(c)")
        check(packets(r.stream).dropFirst().allSatisfy { !$0.p.segmentStart }, "one segment")
    }

    @Test("The first sound after a long silence comes back whole: through the Viewer's playout as the continuous stream's, never faded in")
    @MainActor
    func onsetWhole() async throws {
        // A second of a tone, five of digital silence, then a 1 kHz tone at −12 dBFS that starts at full level
        // (a cosine) mid-block: the hardest start to keep.
        let onset = 6 * Int(rate) + 137
        let signal: (Int) -> Float = { f in
            if f < Int(rate) { return tone(f) }
            return f < onset ? 0 : 0.25 * cos(2 * .pi * 1_000 * Float(f - onset) / Float(rate))
        }
        let input = pcm(seconds: 7.5, signal)
        let start = input[0].hostTime
        let dtx = await host(input), continuous = await host(input, suppress: false)
        let bare = try byHand(input, preRoll: false)
        // The loop by hand is the pipeline's: the same packets, flags, stamps and times. (Not the same bytes:
        // AudioToolbox's AAC-ELD encoder is not byte for byte the same from one converter to the next.)
        let hand = try byHand(input, preRoll: true)
        let shape = { (s: Stream) in packets(s).map { "\($0.p.seq) \($0.p.segmentStart) \($0.p.captureUS) \($0.at)" } }
        check(shape(hand) == shape(dtx.stream), "the loop by hand makes the pipeline's packets (\(shape(hand).count), \(shape(dtx.stream).count))")

        func play(_ s: Stream) throws -> Playout {
            let p = Playout(t0: start - 1, seconds: 10)
            try p.run(s)
            return p
        }
        let pd = try play(dtx.stream), pc = try play(continuous.stream), pb = try play(bare)
        let at = start + Double(onset) / rate
        let want = ArraySlice((0..<960).map { signal(onset + $0) })
        guard let d = pd.heard(from: at, count: 960), let b = pb.heard(from: at, count: 960) else {
            Issue.record("the onset was not played: \(pd.heard(from: at, count: 960) == nil), \(pb.heard(from: at, count: 960) == nil)")
            return
        }
        // The continuous stream's reference is its decoded sound, by stamp: its timeline is still closing the
        // session's first error by frames (rule 11: a frame dropped a packet), which a 1 kHz tone shows as -18 dB.
        let c = pc.decoded(from: at, count: 960)
        let first5 = 240
        let e = (dtx: (errorDB(d.prefix(first5), want.prefix(first5)), errorDB(d, want)),
                 continuous: (errorDB(c.prefix(first5), want.prefix(first5)), errorDB(c, want)),
                 bare: (errorDB(b.prefix(first5), want.prefix(first5)), errorDB(b, want)),
                 dtxAgainstContinuous: errorDB(d, c))
        print("Silence suppression, the onset against the source (dB, first 5 ms / first 20 ms): suppressed, as played \(Int(e.dtx.0)) / \(Int(e.dtx.1)); "
              + "continuous encoder, as decoded \(Int(e.continuous.0)) / \(Int(e.continuous.1)); without the pre-roll, as played \(Int(e.bare.0)) / \(Int(e.bare.1)); "
              + "suppressed against continuous \(Int(e.dtxAgainstContinuous)) dB")
        check(e.dtx.0 < -20 && e.dtx.1 < -20, "suppressed: the onset's first 5 and 20 ms, as played, within −20 dB of the source (\(Int(e.dtx.0)), \(Int(e.dtx.1)))")
        check(e.dtx.0 <= e.continuous.0 + 3 && e.dtx.1 <= e.continuous.1 + 3,
              "…as close as a continuous encoder's (\(Int(e.continuous.0)), \(Int(e.continuous.1)))")
        check(e.bare.0 > e.dtx.0 + 6, "…and the pre-roll is why: without it the first 5 ms are faded in (\(Int(e.bare.0)) dB)")
        // The sound's first packet: both its parts after the pre-roll's on the timeline, unfaded; the pre-roll
        // (the packet before it, a segment's start) placed by its stamp and faded in.
        let onsetSeq = pd.part(playing: at)?.s.seq ?? 0
        let onsetParts = pd.placed.filter { $0.s.seq == onsetSeq }.map(\.s)
        let preParts = pd.placed.filter { $0.s.seq == onsetSeq &- 1 }.map(\.s)
        check(onsetParts.count == 2 && onsetParts.allSatisfy { !$0.fadeIn && !$0.fadeOut && $0.at == nil && $0.change == 0 },
              "the sound's first packet follows the pre-roll whole, unfaded (\(onsetParts.map { ($0.part, $0.fadeIn, $0.at as Double?) }))")
        check(preParts.first.map { $0.fadeIn && $0.at != nil } == true && preParts.allSatisfy { !$0.fadeOut },
              "the pre-roll placed by its stamp, faded in, not out")
        check(pd.second.late == 0 && pd.jumps == 0 && pd.second.joins == 0, "nothing late, no jump, no join (\(pd.second.late), \(pd.jumps), \(pd.second.joins))")
        let c2 = dtx.counters
        check(c2.silences == 1 && c2.resumes == 1 && c2.keepalives >= 3, "counters: \(c2)")
    }
}

// MARK: - The Viewer's output

@Suite("Silence suppression: the Viewer's output")
struct AudioSilenceOutputTests {
    @Test("Through 11.5 s of silence the output keeps its engine on the keepalives; a stream that stops loses it after 10 s")
    @MainActor
    func engineKept() async throws {
        let input = pcm(seconds: 12) { $0 < Int(rate) / 2 ? tone($0) : 0 }
        let made = await host(input)
        guard case .format(let format)? = made.stream.first?.message else {
            Issue.record("no format")
            return
        }
        let start = input[0].hostTime
        let soundEnds = start + 0.5 + AudioSilenceGate.hangover + 0.03
        let keepalives = packets(made.stream).filter { $0.at > soundEnds }
        check(keepalives.count >= 10 && keepalives.allSatisfy(\.p.segmentStart), "\(keepalives.count) keepalives, each a segment's start")
        let r = try await Self.play(packets(made.stream), format: format, start: start, soundEnds: soundEnds)
        check(r.keptRan && r.keptRuns, "on the keepalives: the engine ran through the silence and runs now (longest wait between packets \(String(format: "%.2f", r.longestWait)) s)")
        check(!r.stoppedRuns, "with no packet for \(String(format: "%.1f", r.stoppedIdle)) s: the engine stopped (AudioOutput.idleAfter \(AudioOutput.idleAfter) s)")
    }

    /// The packets in real time (off the main actor, so other tests cannot hold them back) to two outputs: one
    /// gets them all, one only the sound and its hangover. Then, once the second has had nothing for 11.5 s,
    /// whether each one's engine runs.
    @concurrent private static func play(_ ps: [(p: AudioPacketsMessage, at: Double)], format: AudioFormatMessage, start: Double,
                                         soundEnds: Double) async throws
        -> (keptRan: Bool, keptRuns: Bool, stoppedRuns: Bool, stoppedIdle: Double, longestWait: Double) {
        let kept = AudioOutput(), stopped = AudioOutput()
        for o in [kept, stopped] {
            o.setForTesting(sink: .manual, refuseStarts: 0)
            o.sessionStarted(away: false)
            o.format(format)
        }
        defer { for o in [kept, stopped] { o.sessionEnded() } }
        let t0 = ViewerClock.now()
        let shift = Int64((t0 - start) * 1e6)
        var keptRan = true, stoppedLast = t0, keptLast = t0, longestWait = 0.0
        for (p, at) in ps {
            let wait = t0 + (at - start) - ViewerClock.now()
            if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
            var q = p
            q.captureUS = UInt64(Int64(p.captureUS) + shift)
            let now = ViewerClock.now()
            kept.packets(q, arrivalUS: UInt64(now * 1e6))
            longestWait = max(longestWait, now - keptLast)
            keptLast = now
            if at <= soundEnds {
                stopped.packets(q, arrivalUS: UInt64(now * 1e6))
                stoppedLast = now
            }
            if at - start > 1 { keptRan = keptRan && kept.engineRunsForTesting }
        }
        // The kept output's last packet came about 11 s after the other's last: under a second before this.
        let wait = stoppedLast + AudioOutput.idleAfter + 1.5 - ViewerClock.now()
        if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
        return (keptRan, kept.engineRunsForTesting, stopped.engineRunsForTesting, ViewerClock.now() - stoppedLast, longestWait)
    }
}
