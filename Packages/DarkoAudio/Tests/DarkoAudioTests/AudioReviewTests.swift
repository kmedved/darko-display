// DarkoAudio tests — a still screen's picture lag, pictures whose stamps are off from the sound's, and a start
// the system refused.
// Copyright 2026 darko-display contributors. Licensed under the Apache License, Version 2.0 (see LICENSE).

import DarkoAudioCodec
@testable import DarkoAudioPlayout
import DarkoAudioWire
import Foundation
import Testing

private func ms(_ s: Double) -> String { String(format: "%.1f ms", s * 1000) }

/// A model at home as a Viewer has it 10 s in: 480-frame packets, a 5 ms IO buffer, no output
/// latency, and a floor of 20 ms. Its need is the cover's start 40 + a packet 10 + IO 5 + 2 = 57 ms.
private func homeModel() -> AudioPlayout {
    var m = AudioPlayout()
    _ = m.format(epoch: 1, framesPerPacket: 480, primingFrames: 240, cookie: Data())
    m.latency(output: 0, io: 0.005, refresh: 1.0 / 60)
    _ = m.packet(epoch: 1, seq: 0, stamp: 9.980, segmentStart: true, now: 10)
    return m
}

/// What `AudioOutput.picturePresented` does with Glass Act's report of one flip.
private func present(_ m: inout AudioPlayout, captureTimestampsUS: [UInt64], presentedUS: UInt64) {
    guard let f = AudioPlayout.presentedFrame(captureTimestampsUS: captureTimestampsUS, presentedUS: presentedUS) else { return }
    m.frame(stamp: f.stamp, arrival: f.arrival)
}

/// 60 ordinary pictures at 60 fps from 10.0 (30 ms after their capture), then one slow repaint at 11.0: `tiles`
/// captured at `stamp` (180 ms before it), and one captured at each of `others`.
private func slowRepaint(_ m: inout AudioPlayout, tiles: Int = 240, stamp: UInt64 = 10_820_000, others: [UInt64] = []) {
    for k in 0..<60 {
        let presented = UInt64(10_000_000 + k * 16_667)
        present(&m, captureTimestampsUS: [presented - 30_000], presentedUS: presented)
    }
    present(&m, captureTimestampsUS: others + [UInt64](repeating: stamp, count: tiles), presentedUS: 11_000_000)
}

/// A 10 ms packet stream on an ideal clock (floor 20 ms) from 5 s to `until`, with `pictures` (when shown, and how
/// long after its capture), played on a timeline that starts at 5 s. What the listener gets.
private struct Played {
    var jumps: [String] = []
    var discarded = 0
    var late = 0
    var delays: [(t: Double, delay: Double)] = []
}

private func play(pictures: [(at: Double, raw: Double)], until end: Double) -> Played {
    var m = AudioPlayout()
    _ = m.format(epoch: 1, framesPerPacket: 480, primingFrames: 240, cookie: Data())
    m.latency(output: 0, io: 0.005, refresh: 1.0 / 60)
    _ = m.played(sample: 0, at: 5.0, now: 5.0)
    var r = Played()
    var seq: UInt32 = 0
    var next = 0
    var nextSecond = 6.0
    var t = 5.0
    while t < end {
        while next < pictures.count, pictures[next].at <= t {
            m.frame(stamp: pictures[next].at - pictures[next].raw, arrival: pictures[next].at)
            next += 1
        }
        var out = m.tick(now: t)
        out.add(m.packet(epoch: 1, seq: seq, stamp: t - 0.020, segmentStart: seq == 0, now: t).output)
        r.discarded += out.discards.count
        if let j = m.takeJump() { r.jumps.append(String(format: "t=%.2f: jump %+.1f ms (%@)", t, j.by * 1000, j.cause.rawValue)) }
        seq += 1
        if t >= nextSecond {
            let s = m.takeSecond(now: t)
            if t > 7 { r.late += s.late }
            r.delays.append((t, s.delay))
            nextSecond += 1
        }
        t = (t * 100).rounded() / 100 + 0.01
    }
    return r
}

@Suite("Playout: a still screen's picture lag")
struct AudioReviewStillScreenTests {
    @Test("After one slow repaint and a still screen, the delay stays at the need (57 ms)")
    func stillAfterSlowRepaint() {
        var m = homeModel()
        slowRepaint(&m)
        var once = homeModel()
        slowRepaint(&once, tiles: 1)
        #expect(m.delay(now: 11, lag: m.pictureLag(now: 11)) == once.delay(now: 11, lag: once.pictureLag(now: 11)),
                "240 tiles are one picture")
        for now in [11.0, 12.0, 12.9, 12.99, 13.5, 20.0, 70.0, 600.0] {
            let lag = m.pictureLag(now: now)
            let d = m.delay(now: now, lag: lag)
            #expect(abs(d - 0.057) < 1e-9, "at \(now) s the delay is \(ms(d)) (lag \(lag.map(ms) ?? "none"))")
            #expect(lag.map { abs($0 - (0.030 - 0.020 + 0.5 / 60)) < 1e-9 } == true, "at \(now) s the lag is the ordinary pictures'")
        }
    }

    @Test("A picture's stamp: the newest of its tiles, none for no stamp")
    func pictureStamp() {
        let f = AudioPlayout.presentedFrame(captureTimestampsUS: [10_900_000, 10_970_000, 0, 10_950_000],
                                            presentedUS: 11_000_000)
        #expect(f.map { abs($0.stamp - 10.970) < 1e-12 && abs($0.arrival - 11.0) < 1e-12 } == true,
                "the newest capture (a late repair tile in the same flip adds nothing)")
        #expect(AudioPlayout.presentedFrame(captureTimestampsUS: [], presentedUS: 11_000_000) == nil, "no tiles: no frame")
        #expect(AudioPlayout.presentedFrame(captureTimestampsUS: [0, 0], presentedUS: 11_000_000) == nil, "no stamps: no frame")

        // A flip of mixed captures is one frame at the newest: the window holds one more frame, at 30 ms.
        var m = homeModel()
        slowRepaint(&m, tiles: 200, stamp: 10_600_000, others: [10_970_000])
        let lag = m.pictureLag(now: 11.0) ?? .nan
        #expect(abs(lag - (0.030 - 0.020 + 0.5 / 60)) < 1e-9, "late tiles in the flip leave the lag alone (\(ms(lag)))")
    }

    @Test("The window drained to the slow repaint alone (takeSecond at 12.99) leaves the lag where it was")
    func drainedToTheSlowOne() {
        var m = homeModel()
        slowRepaint(&m, tiles: 1)
        _ = m.takeSecond(now: 12.99)      // AudioOutput.closeSecond; each packet's place() expires the same way
        let later = m.delay(now: 13.5, lag: m.pictureLag(now: 13.5))
        #expect(abs(later - 0.057) < 1e-9, "the delay 2.5 s after the one slow repaint: \(ms(later))")
        _ = m.takeSecond(now: 14.0)       // the window empty
        #expect(abs(m.delay(now: 60, lag: m.pictureLag(now: 60)) - 0.057) < 1e-9)
    }

    @Test("A session that opens on a still screen with one slow first picture has no guard from it")
    func slowFirstPicture() {
        var m = AudioPlayout()
        _ = m.format(epoch: 1, framesPerPacket: 480, primingFrames: 240, cookie: Data())
        m.latency(output: 0, io: 0.005, refresh: 1.0 / 60)
        m.frame(stamp: 9.750, arrival: 10.0)   // the first paint: 250 ms after its capture
        _ = m.packet(epoch: 1, seq: 0, stamp: 10.48, segmentStart: true, now: 10.5)
        for now in [10.5, 11.0, 13.0, 60.0] {
            let lag = m.pictureLag(now: now)
            #expect(lag == nil, "one picture is no window (\(lag.map(ms) ?? "none"))")
            #expect(abs(m.delay(now: now, lag: lag) - 0.057) < 1e-9, "the need decides at \(now) s")
        }
    }

    @Test("Fewer than 5 frames are no window; the 5th makes one")
    func fewestFrames() {
        var m = homeModel()
        for k in 0..<(AudioPlayout.pictureMinFrames - 1) {
            let a = 10.0 + Double(k) * 0.1
            m.frame(stamp: a - 0.300, arrival: a)
            #expect(m.pictureLag(now: a) == nil, "\(k + 1) frames")
        }
        m.frame(stamp: 10.5 - 0.300, arrival: 10.5)
        let lag = m.pictureLag(now: 10.5) ?? .nan
        #expect(abs(lag - (0.300 - 0.020 + 0.5 / 60)) < 1e-9, "the first window it trusts is taken at once: \(ms(lag))")
    }

    @Test("Played: one slow repaint, a still screen for 20 s, pictures again: no jump, nothing dropped")
    func playedThrough() {
        var pictures: [(at: Double, raw: Double)] = []
        for k in 0..<60 { pictures.append((10.0 + Double(k) * 0.016667, 0.030)) }
        pictures.append((11.0, 0.180))
        for k in 0..<120 { pictures.append((31.0 + Double(k) * 0.016667, 0.030)) }
        let r = play(pictures: pictures, until: 34)
        #expect(r.jumps.isEmpty, "\(r.jumps)")
        #expect(r.discarded == 0 && r.late == 0, "discarded \(r.discarded), late \(r.late)")
        // The need once the cover counts (home's 20 ms floor + a packet 10 + IO 5 + 2 ms), and never moved.
        let delays = Set(r.delays.filter { $0.t > 8 }.map { Int(($0.delay * 1e6).rounded()) })
        #expect(delays == [37_000], "the delay stays at the need: \(delays.sorted())")
    }

    @Test("The first picture after a still screen is a slow one: no jump, nothing dropped", arguments: [0.180, 0.100, 0.080])
    func wakeWithSlowPicture(slow: Double) {
        var pictures: [(at: Double, raw: Double)] = []
        for k in 0..<60 { pictures.append((10.0 + Double(k) * 0.016667, 0.030)) }
        pictures.append((31.0, slow))
        for k in 1..<120 { pictures.append((31.0 + Double(k) * 0.016667, 0.030)) }
        let r = play(pictures: pictures, until: 34)
        #expect(r.jumps.isEmpty && r.discarded == 0 && r.late == 0, "\(r.jumps), discarded \(r.discarded), late \(r.late)")
    }

    @Test("A still screen's few late pictures move the lag at most 20 ms a second, no further than the window lasts; a full window sets it at once")
    func sparseWindowSlews() {
        var m = homeModel()
        slowRepaint(&m, tiles: 1)
        let ordinary = 0.030 - 0.020 + 0.5 / 60
        // Still until 31.0, then five pictures 180 ms late (a menu's first repaints) and still again.
        for k in 0..<5 { let a = 31.0 + Double(k) * 0.1; m.frame(stamp: a - 0.180, arrival: a) }
        let at = { (now: Double) in m.pictureLag(now: now) ?? .nan }
        #expect(abs(at(31.4) - ordinary) < 1e-9, "where it was as the window forms")
        #expect(abs(at(32.4) - (ordinary + AudioPlayout.pictureSlew)) < 1e-9, "a second on: 20 ms more (\(ms(at(32.4))))")
        // The window lasts until its oldest of five leaves it (31.0 + 2 s): 1.6 s of 20 ms a second, read or played.
        let held = ordinary + AudioPlayout.pictureSlew * 1.6
        #expect(abs(at(40) - held) < 1e-9, "read later: no further than the window lasted (\(ms(at(40))))")
        _ = m.takeSecond(now: 40)
        #expect(abs(at(40) - held) < 1e-9 && abs(at(600) - held) < 1e-9, "drained: it stays (\(ms(at(600))))")
        #expect(held - ordinary <= AudioPlayout.jumpOver + 1e-12, "at most rule 12's 40 ms over the window")
        let d = m.delay(now: 600, lag: m.pictureLag(now: 600))
        #expect(abs(d - max(0.057, held + 1.0 / 60)) < 1e-9 && d < 0.057 + 0.015, "the delay moved \(ms(d - 0.057)), not 128 ms")
        // Pictures again, a full window of ordinary ones: the lag is theirs at once.
        for k in 0..<AudioPlayout.pictureDense { let a = 700.0 + Double(k) * 0.016667; m.frame(stamp: a - 0.030, arrival: a) }
        #expect(abs(at(700.5) - ordinary) < 1e-9, "a full window: at once (\(ms(at(700.5))))")
        // And down: a full window 180 ms late, then a few ordinary pictures move it down at the same rate.
        for k in 0..<AudioPlayout.pictureDense { let a = 800.0 + Double(k) * 0.016667; m.frame(stamp: a - 0.180, arrival: a) }
        let high = 0.180 - 0.020 + 0.5 / 60
        #expect(abs(at(800.5) - high) < 1e-9)
        for k in 0..<5 { let a = 810.0 + Double(k) * 0.1; m.frame(stamp: a - 0.030, arrival: a) }
        #expect(abs(at(811.4) - (high - AudioPlayout.pictureSlew)) < 1e-9, "down 20 ms a second (\(ms(at(811.4))))")
    }
}

@Suite("Playout: pictures whose stamps are off from the sound's")
struct AudioReviewBoundsTests {
    @Test("The lag is held within 0–600 ms: pictures stamped an hour early or an hour late")
    func bounds() {
        for (offset, expected) in [(3600.0, AudioPlayout.pictureBounds.upperBound), (-3600.0, AudioPlayout.pictureBounds.lowerBound)] {
            var m = homeModel()
            for k in 0..<60 { let a = 10.0 + Double(k) * 0.016667; m.frame(stamp: a - 0.030 - offset, arrival: a) }
            let lag = m.pictureLag(now: 11) ?? .nan
            #expect(lag == expected, "stamps \(offset) s off: lag \(ms(lag))")
            let d = m.delay(now: 11, lag: lag)
            #expect(abs(d - max(0.057, expected + 1.0 / 60)) < 1e-9, "the delay \(ms(d))")
        }
    }

    @Test("Played: pictures an hour off the sound's clock keep under a second of sound scheduled")
    func playedAnHourOff() {
        var m = AudioPlayout()
        _ = m.format(epoch: 1, framesPerPacket: 480, primingFrames: 240, cookie: Data())
        m.latency(output: 0, io: 0.005, refresh: 1.0 / 60)
        _ = m.played(sample: 0, at: 5.0, now: 5.0)
        var furthest = 0.0, scheduled = 0
        var nextPicture = 5.0
        var seq: UInt32 = 0
        var t = 5.0
        while t < 20 {
            while nextPicture <= t { m.frame(stamp: nextPicture - 3600.03, arrival: nextPicture); nextPicture += 1.0 / 60 }
            var out = m.tick(now: t)
            out.add(m.packet(epoch: 1, seq: seq, stamp: t - 0.020, segmentStart: seq == 0, now: t).output)
            for s in out.schedules { scheduled += 1; furthest = max(furthest, s.goesOut - t) }
            seq += 1
            t = (t * 100).rounded() / 100 + 0.01
        }
        let bound = AudioPlayout.pictureBounds.upperBound + 1.0 / 60
        #expect(scheduled > 1000 && furthest <= bound + 0.001, "the furthest ahead \(ms(furthest)) (bound \(ms(bound)))")
    }

    @Test("Peer-reachable stamps on packets and pictures: nothing traps, nothing goes out more than a second ahead",
          arguments: [10.0, 86_400.0, 3.0e7])
    func fuzzedStamps(base: Double) {
        var g = LCG(seed: 0xBEEF)
        let top = Double(UInt64.max) / 1_000_000
        let choices: [Double] = [0, 1e-6, 1, base - 0.02, base + 5, base - 3600, base + 3600, 1e9, top, top - 1, top / 2]
        func us(_ seconds: Double) -> UInt64 {
            let v = (seconds * 1_000_000).rounded()
            return v <= 0 ? 0 : (v >= 18_446_744_073_709_549_568 ? UInt64.max : UInt64(v))
        }
        var furthest = 0.0
        for _ in 0..<100 {
            var m = AudioPlayout()
            _ = m.format(epoch: 1, framesPerPacket: g.next() % 2 == 0 ? 480 : 512, primingFrames: 240, cookie: Data())
            m.latency(output: 0, io: 0.005, refresh: 1.0 / 60)
            var now = base
            _ = m.played(sample: 0, at: now, now: now)
            var seq = UInt32(truncatingIfNeeded: g.next())
            var normal = g.next() % 2 == 0
            for step in 0..<400 {
                now += 0.01
                if g.next() % 50 == 0 { normal.toggle() }
                let stamp = normal ? now - 0.02 : choices[Int(g.next() % UInt64(choices.count))] + Double(step) * 0.01
                if g.next() % 3 == 0 {
                    let fs = g.next() % 4 == 0 ? choices[Int(g.next() % UInt64(choices.count))] : now - 0.03
                    present(&m, captureTimestampsUS: [us(fs)], presentedUS: us(now))
                }
                var out = m.tick(now: now)
                out.add(m.packet(epoch: 1, seq: seq, stamp: stamp, segmentStart: g.next() % 40 == 0, now: now).output)
                seq &+= g.next() % 30 == 0 ? 3 : 1
                for s in out.schedules {
                    if let at = s.at { _ = Int64(at.rounded()) }   // AudioOutput's AVAudioFramePosition
                    furthest = max(furthest, s.goesOut - now)
                }
                if step % 100 == 99 { _ = m.takeSecond(now: now) }
            }
        }
        #expect(furthest < 1.0, "the furthest ahead: \(ms(furthest))")
    }
}

@Suite("Output: a start the system refused")
struct AudioReviewActivationTests {
    @Test("The rule: tried again after 1 s, doubling to 30 s; an event or a start clears it; an interruption waits for its events")
    func rule() {
        var a = OutputActivation()
        var retried = a.retry(at: 0)
        #expect(!a.blocked && a.retryAt == nil && !retried)
        a.refused(at: 100)
        #expect(a.blocked && a.retryAt == 101)
        retried = a.retry(at: 100.99)
        #expect(!retried && a.blocked)
        retried = a.retry(at: 101)
        #expect(retried && !a.blocked && a.retryAt == nil, "the wait is over: tried again")
        var waits: [Double] = []
        var now = 200.0
        for _ in 0..<7 {
            a.refused(at: now)
            waits.append((a.retryAt ?? now) - now)
            now += 100
            retried = a.retry(at: now)
            #expect(retried)
        }
        #expect(waits == [2, 4, 8, 16, 30, 30, 30], "refused again and again: \(waits)")
        a.refused(at: now)
        a.clear()                                       // the default output device changed, a session, unmuting
        retried = a.retry(at: now + 1000)
        #expect(!a.blocked && a.retryAt == nil && !retried)
        a.started()
        a.refused(at: 0)
        #expect(a.retryAt == 1, "a start that worked puts the wait back to 1 s")
        a.interrupted()
        retried = a.retry(at: 1e9)
        #expect(a.blocked && a.retryAt == nil && !retried, "an interruption: only an event clears it")
    }

    #if os(macOS)
    /// An output with offline rendering (no device) whose first `refusals` starts are refused, in a session
    /// with a format; `packet()` sends one packet of silence and waits for the output's queue.
    private final class Rig {
        let output = AudioOutput()
        let encoder: AudioEncoder
        var seq: UInt32 = 0
        init(refusals: Int) throws {
            encoder = try AudioEncoder(framesPerPacket: 480)
            output.setForTesting(sink: .manual, refuseStarts: refusals)
            output.sessionStarted(away: false)
            output.receive(.format(AudioFormatMessage(epoch: 1, framesPerPacket: 480, primingFrames: UInt16(encoder.priming),
                                                      source: .test, cookie: encoder.cookie, label: "test")))
        }

        func packet() throws {
            let data = try #require(encoder.encode([Float](repeating: 0, count: 960)))
            let now = UInt64(ViewerClock.now() * 1_000_000)
            output.receive(.packets(AudioPacketsMessage(epoch: 1, seq: seq, segmentStart: seq == 0, captureUS: now - 20_000,
                                                        packets: [data])), arrivalUS: now)
            seq += 1
            _ = output.activationForTesting      // waits for the queue
        }

        deinit { output.sessionEnded() }
    }

    @Test("macOS: a refused start blocks; the default output device changing, unmuting and a new session clear it, and the next packet starts")
    func refusedThenCleared() throws {
        let rig = try Rig(refusals: 2)
        try rig.packet()
        var a = rig.output.activationForTesting
        #expect(a.blocked && a.retryAt != nil && !rig.output.engineRunsForTesting, "refused: blocked, tried again later by itself")
        try rig.packet()
        #expect(rig.output.activationForTesting == a, "the next packets do not try before the wait is over")
        rig.output.defaultOutputDeviceChangedForTesting()
        #expect(!rig.output.activationForTesting.blocked, "another default output device: tried again at once")
        try rig.packet()                                         // refused a second time
        a = rig.output.activationForTesting
        #expect(a.blocked && a.wait == 4, "refused again: the wait doubles (next \(a.wait) s)")
        rig.output.setMuted(true)
        rig.output.setMuted(false)
        #expect(!rig.output.activationForTesting.blocked, "unmuting clears it")
        try rig.packet()
        #expect(rig.output.engineRunsForTesting && !rig.output.activationForTesting.blocked, "the next packet starts the engine")
        #expect(rig.output.activationForTesting.wait == OutputActivation.retryAfter, "and the wait is back to 1 s")

        let next = try Rig(refusals: 1)
        try next.packet()
        #expect(next.output.activationForTesting.blocked)
        next.output.sessionStarted(away: false)
        #expect(!next.output.activationForTesting.blocked, "a new session tries again")
    }
    #endif
}
