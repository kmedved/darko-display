// DarkoAudio — a synthetic Host's sound: the test tone, paced as a capture would deliver it.
//
// Derived from Sill (https://github.com/Saffsanity/sill @16a7d44): Sources/SillHost/SyntheticAudio.swift.
// Copyright 2026 Noah Saffer. Licensed under the Apache License, Version 2.0 (see LICENSE and NOTICE).
// Modifications Copyright 2026 darko-display contributors, under the same license.
//
// Changes from Sill (Apache-2.0 §4(b)):
// - The tone's clicks are placed on the Host clock (`TestTone.clockAtFrame0` = HostClock at frame 0)
//   instead of a host-time ↔ wall-clock mapping: nothing here reads the wall clock.
// - The TEST ONLY variables are DARKO_TEST_AUDIO_CHUNK / _PAUSE / _END (were SILL_TEST_AUDIO_*), and the
//   environment and the per-process start counter are injectable for tests.
// - Public, Swift 6 (Sendable callbacks, the start counter under a lock); lines go to os.Logger.

public import Foundation

/// A synthetic Host's sound (glassact-testhost): the test tone (`TestTone`), paced as a capture would
/// deliver it, so the whole path from the source to the Viewer runs without ScreenCaptureKit, a
/// permission, or anything a person hears on the Mac.
///
/// A timer on the pipeline's queue makes 480-frame chunks of 48 kHz stereo every 10 ms. A chunk's host
/// time is the first chunk's plus the frames made before it ÷ 48 kHz, never the timer's firing time, and
/// a chunk goes out once the clock has passed its last frame (as a capture delivers a buffer): a late
/// timer makes two chunks at once, never a gap. The samples follow the frame index (`TestTone`), so each
/// click is at a whole second of the Host clock, which is what the packets' `captureUS` carry.
///
/// TEST ONLY, read once: `DARKO_TEST_AUDIO_CHUNK=1024` makes 1024-frame chunks every 21.3 ms (512-frame
/// packets); `DARKO_TEST_AUDIO_PAUSE=S@T[,S@T…]` makes nothing for S seconds from T seconds after the tone
/// starts, then goes on from where the clock is (a gap: a new segment); `DARKO_TEST_AUDIO_END=S[,S…]` ends
/// the n-th start of a tone in this process by itself S seconds after it starts (0: that start fails), as
/// the system stops a capture.
public final class SyntheticAudio: AudioSource, @unchecked Sendable {   // its state is confined to `queue`
    public var onPCM: (@Sendable (PCMChunk) -> Void)?
    public var onStopped: (@Sendable (String) -> Void)?

    public static let sampleRate = 48_000.0

    private let queue: DispatchQueue
    private let pitch: Double
    private let chunkFrames: Int
    private let pauses: [(at: Double, seconds: Double)]
    /// DARKO_TEST_AUDIO_END's seconds, one for each start of a tone, in order.
    private let ends: [Double]
    private let testLines: [String]
    /// The starts of a tone so far, for DARKO_TEST_AUDIO_END (per process unless one is injected).
    private let starts: Locked<Int>
    private static let processStarts = Locked(0)
    // On `queue`.
    private var timer: (any DispatchSourceTimer)?
    private var tone: TestTone?
    private var hostAtFrame0 = 0.0
    private var startHost = 0.0
    private var nextFrame = 0
    private var pausing = false
    private var endAfter: Double?

    /// DARKO_TEST_AUDIO_END's refusal of a start.
    private struct Refused: AudioSourceFailure {
        let description = "the test tone was refused at its start (TEST ONLY: DARKO_TEST_AUDIO_END)"
    }

    /// `queue`: the pipeline's, where the chunks are delivered. `pitch`: 440 Hz, or another for a second
    /// source. `chunkFrames`: 480 (or 1024), overridden by DARKO_TEST_AUDIO_CHUNK. `isolatedStarts`: count
    /// starts for DARKO_TEST_AUDIO_END per instance rather than per process.
    public init(queue: DispatchQueue, pitch: Double = TestTone.pitch, chunkFrames: Int = 480,
                environment env: [String: String] = ProcessInfo.processInfo.environment, isolatedStarts: Bool = false) {
        self.queue = queue
        self.pitch = pitch
        starts = isolatedStarts ? Locked(0) : Self.processStarts
        var lines: [String] = []
        var chunk = chunkFrames > 0 ? chunkFrames : 480
        if let raw = env["DARKO_TEST_AUDIO_CHUNK"], !raw.isEmpty {
            if raw == "1024" {
                chunk = 1024
                lines.append("Test audio: 1024-frame chunks every 21.3 ms (DARKO_TEST_AUDIO_CHUNK).")
            } else {
                lines.append("DARKO_TEST_AUDIO_CHUNK=\(raw) ignored: 1024 is the one other chunk.")
            }
        }
        self.chunkFrames = chunk
        var pauses: [(Double, Double)] = []
        if let raw = env["DARKO_TEST_AUDIO_PAUSE"], !raw.isEmpty {
            let parsed = raw.split(separator: ",").map { part -> (Double, Double)? in
                let p = part.split(separator: "@")
                guard p.count == 2, let s = Double(p[0]), let t = Double(p[1]), s > 0, s.isFinite, t >= 0, t.isFinite else { return nil }
                return (t, s)
            }
            if parsed.contains(where: { $0 == nil }) {
                lines.append("DARKO_TEST_AUDIO_PAUSE=\(raw) ignored: S@T[,S@T…], seconds.")
            } else {
                pauses = parsed.compactMap { $0 }.sorted { $0.0 < $1.0 }
                lines.append("Test audio: the tone pauses " + pauses.map { "\(Self.seconds($0.1)) s at \(Self.seconds($0.0)) s" }.joined(separator: ", ")
                             + " (DARKO_TEST_AUDIO_PAUSE).")
            }
        }
        self.pauses = pauses.map { (at: $0.0, seconds: $0.1) }
        var ends: [Double] = []
        if let raw = env["DARKO_TEST_AUDIO_END"], !raw.isEmpty {
            let parsed = raw.split(separator: ",").map { Double($0).flatMap { $0 >= 0 && $0.isFinite ? $0 : nil } }
            if parsed.isEmpty || parsed.contains(where: { $0 == nil }) {
                lines.append("DARKO_TEST_AUDIO_END=\(raw) ignored: S[,S…], seconds, 0 for a start that fails.")
            } else {
                ends = parsed.compactMap { $0 }
            }
        }
        self.ends = ends
        testLines = lines
    }

    private static func seconds(_ s: Double) -> String { s == s.rounded() ? "\(Int(s))" : "\(s)" }

    private static func say(_ line: String) { hostSay(line) }

    public func start() async throws {
        let n = starts.withLock { $0 += 1; return $0 }
        let end = n <= ends.count ? ends[n - 1] : nil
        if end == 0 {
            for line in testLines { Self.say(line) }
            Self.say("Test audio: start \(n) of the tone fails (DARKO_TEST_AUDIO_END).")
            throw Refused()
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                for line in testLines { Self.say(line) }
                if let end { Self.say("Test audio: start \(n) of the tone ends by itself after \(Self.seconds(end)) s (DARKO_TEST_AUDIO_END).") }
                endAfter = end
                // Frame 0 is now, on the Host clock: every click lands on a whole second of it.
                let host = HostClock.now()
                hostAtFrame0 = host
                startHost = host
                nextFrame = 0
                pausing = false
                tone = TestTone(sampleRate: Self.sampleRate, clockAtFrame0: host, pitch: pitch)
                let t = DispatchSource.makeTimerSource(queue: queue)
                let every = Double(chunkFrames) / Self.sampleRate
                t.schedule(deadline: .now() + every, repeating: every, leeway: .milliseconds(1))
                t.setEventHandler { [weak self] in self?.tick() }
                t.resume()
                timer = t
                c.resume()
            }
        }
    }

    /// Returns once no chunk is being made or delivered.
    public func stop() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                timer?.cancel()
                timer = nil
                tone = nil
                c.resume()
            }
        }
    }

    /// On `queue`: every chunk whose last frame the clock has passed, unless a pause holds them, or the
    /// tone's end (DARKO_TEST_AUDIO_END): no chunk from then on, and the pipeline told once.
    private func tick() {
        guard let tone else { return }
        let now = HostClock.now()
        let since = now - startHost
        if let endAfter, since >= endAfter {
            timer?.cancel()
            timer = nil
            self.tone = nil
            onStopped?("the test tone ended by itself after \(Self.seconds(endAfter)) s (TEST ONLY: DARKO_TEST_AUDIO_END)")
            return
        }
        if pauses.contains(where: { since >= $0.at && since < $0.at + $0.seconds }) {
            pausing = true
            return
        }
        if pausing {
            // From where the clock is: the next chunk starts now.
            pausing = false
            nextFrame = Int(((now - hostAtFrame0) * Self.sampleRate).rounded(.up))
        }
        while hostAtFrame0 + Double(nextFrame + chunkFrames) / Self.sampleRate <= now {
            let chunk = PCMChunk(samples: tone.samples(from: nextFrame, frames: chunkFrames), channels: 2,
                                 sampleRate: Self.sampleRate, hostTime: hostAtFrame0 + Double(nextFrame) / Self.sampleRate)
            nextFrame += chunkFrames
            onPCM?(chunk)
        }
    }
}
