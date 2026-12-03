// DarkoAudio — PCM chunks to packet-sized blocks stamped in host time; the source rule; PCM layouts.
//
// Derived from Sill (https://github.com/Saffsanity/sill @16a7d44): Sources/SillHost/AudioPacketizer.swift.
// Copyright 2026 Noah Saffer. Licensed under the Apache License, Version 2.0 (see LICENSE and NOTICE).
// Modifications Copyright 2026 darko-display contributors, under the same license.
//
// Changes from Sill (Apache-2.0 §4(b)):
// - Public, Sendable API for the DarkoAudioHost module.
// - `AudioKey.desktop` carries the ID of the (physical) display its filter is built on, as `.app` already
//   did (Sill #365): a desktop capture rebuilt on another display is a new source and a new epoch.
// - Comments: the pipeline sends a block's host time as `captureUS` (Host mach µs); it is never turned
//   into the wall clock.
// - The packetizer, the tolerance, the anchors, AudioSourceRule's table and PCMLayout are unchanged.

/// PCM from a source: interleaved Float32 frames, and the host time of the first.
public struct PCMChunk: Sendable {
    /// `frames × channels` samples, interleaved.
    public var samples: [Float]
    public var channels: Int
    public var sampleRate: Double
    /// Seconds of the host clock (mach uptime, `HostClock`) of its first frame.
    public var hostTime: Double

    public init(samples: [Float], channels: Int, sampleRate: Double, hostTime: Double) {
        self.samples = samples
        self.channels = channels
        self.sampleRate = sampleRate
        self.hostTime = hostTime
    }

    public var frames: Int { channels > 0 ? samples.count / channels : 0 }
}

/// Exactly one packet's frames, for the encoder.
public struct AudioBlock: Sendable {
    /// `framesPerPacket × channels` samples, interleaved.
    public var samples: [Float]
    /// Its number in its segment, from 0.
    public var index: Int
    /// The first block of a segment: the encoder starts clean (AudioConverterReset) before it, and its
    /// packet carries the segment flag, so the Viewer drops the codec's priming.
    public var segmentStart: Bool
    /// The host time of segment frame `index × framesPerPacket − priming`: the input frame the packet's
    /// first decoded sample is (the codec delays its output by `priming` frames), from the anchor of the
    /// chunk it falls in. The pipeline sends it as `captureUS`.
    public var hostTime: Double

    public init(samples: [Float], index: Int, segmentStart: Bool, hostTime: Double) {
        self.samples = samples
        self.index = index
        self.segmentStart = segmentStart
        self.hostTime = hostTime
    }
}

/// Chunks in, blocks out, for one epoch (one encoder: one packet size, one priming, one format).
///
/// Continuity: a chunk is expected where the one before it ended (its time + its frames ÷ the rate).
/// Within a quarter of a chunk of that (2.5 ms for 480 frames, 5.3 ms for 1024), it is appended as it is:
/// that is time stamp jitter, so the stamps follow each chunk's own anchor and the samples never move. A
/// lost buffer is a whole chunk late, so none hides in the tolerance. Anything else, later or earlier,
/// ends the segment where it is, and a new one starts at this chunk: what was still short of a block is
/// dropped, never flushed, padded or filled with zeros (a packet made now for frames of a gap ago would
/// reach the Viewer late by the gap, and raise its jitter cover for 10 s as if the link had jittered),
/// and the encoder is reset before the new segment's first block, which drops what it held too (its
/// lookahead). The Viewer fades the old segment out and places the new one by its stamp.
///
/// Each block goes out with the chunk that completes it; a gap emits nothing.
public struct AudioPacketizer: Sendable {
    public let framesPerPacket: Int
    public let priming: Int
    public let channels: Int
    public let sampleRate: Double

    /// Segments begun after a gap (a chunk late or early).
    public private(set) var gaps = 0

    /// What is not yet a whole block, interleaved.
    private var fifo: [Float] = []
    /// Each chunk's first frame (its number in the segment) and its host time, oldest first; only those
    /// the next stamps can still need are kept.
    private var anchors: [(frame: Int, time: Double)] = []
    /// Frames of this segment appended so far, and blocks made of them.
    private var segmentFrames = 0
    private var blocksMade = 0
    /// Where the next chunk is expected; nil before the first.
    private var expected: Double?

    /// 512 when the first chunk's frames are a whole number of 512-frame packets, else 480: the packet
    /// that divides the capture's chunks is 9–10 ms faster end to end.
    public static func packetSize(firstChunkFrames frames: Int) -> Int {
        frames > 0 && frames % 512 == 0 ? 512 : 480
    }

    public init(framesPerPacket: Int, priming: Int, channels: Int, sampleRate: Double) {
        self.framesPerPacket = framesPerPacket
        self.priming = priming
        self.channels = channels
        self.sampleRate = sampleRate
    }

    /// The chunk is of this epoch's format (its rate and channels); another format is a new epoch (a new
    /// encoder), which the pipeline starts.
    public func takes(_ chunk: PCMChunk) -> Bool {
        chunk.channels == channels && chunk.sampleRate == sampleRate
    }

    /// The blocks this chunk completes, in order. A chunk of another format, or of no frames, is ignored.
    public mutating func push(_ chunk: PCMChunk) -> [AudioBlock] {
        let frames = chunk.frames
        guard frames > 0, takes(chunk) else { return [] }
        let tolerance = 0.25 * Double(frames) / sampleRate
        if let expected, abs(chunk.hostTime - expected) <= tolerance {
            // Contiguous: appended as it is.
        } else {
            if expected != nil { gaps += 1 }
            fifo.removeAll(keepingCapacity: true)
            anchors.removeAll(keepingCapacity: true)
            segmentFrames = 0
            blocksMade = 0
        }
        anchors.append((segmentFrames, chunk.hostTime))
        fifo.append(contentsOf: chunk.samples.prefix(frames * channels))
        segmentFrames += frames
        expected = chunk.hostTime + Double(frames) / sampleRate

        var blocks: [AudioBlock] = []
        let blockSamples = framesPerPacket * channels
        while fifo.count >= blockSamples {
            let index = blocksMade
            blocks.append(AudioBlock(samples: Array(fifo[0..<blockSamples]), index: index, segmentStart: index == 0,
                                     hostTime: time(ofFrame: index * framesPerPacket - priming)))
            fifo.removeFirst(blockSamples)
            blocksMade += 1
        }
        // The next stamp is of frame `blocksMade × F − P`: every anchor before the one it falls in goes.
        let next = blocksMade * framesPerPacket - priming
        while anchors.count >= 2, anchors[1].frame <= next { anchors.removeFirst() }
        return blocks
    }

    /// The host time of segment frame `frame`, from the anchor of the chunk it falls in, or from the
    /// first chunk's before it (a segment's first packets start `priming` frames before its first
    /// captured frame).
    private func time(ofFrame frame: Int) -> Double {
        var anchor = anchors[0]
        for a in anchors.dropFirst() where a.frame <= frame { anchor = a }
        return anchor.time + Double(frame - anchor.frame) / sampleRate
    }
}

/// What the sound should be of, as `AudioPipeline.follow` is asked for it: one app's (by pid, and the
/// ID of the display its capture is built on, 0 for none; the name is for the log and the format), the
/// whole Mac's (on the ID of the physical display its filter is built on, 0 for none), the test tone, or
/// none.
public enum AudioKey: Equatable, Sendable, CustomStringConvertible {
    case none
    case desktop(display: UInt32 = 0)
    case test
    case app(pid: Int32, display: UInt32 = 0, name: String)

    /// The same source: an app by its pid and its display, the desktop by its display (the name is only
    /// shown). An app's window moving to another display, or the display a capture is built on being
    /// remade under a new ID (Sill #365; Glass Act's virtual display), is a new capture.
    public static func == (a: AudioKey, b: AudioKey) -> Bool {
        switch (a, b) {
        case (.none, .none), (.test, .test): return true
        case (.desktop(let d1), .desktop(let d2)): return d1 == d2
        case (.app(let p, let d1, _), .app(let q, let d2, _)): return p == q && d1 == d2
        default: return false
        }
    }

    public var description: String {
        switch self {
        case .none: return "none"
        case .desktop(let display): return display == 0 ? "desktop" : "desktop (display \(display))"
        case .test: return "test"
        case .app(let pid, _, let name): return "\(name) (pid \(pid))"
        }
    }
}

/// What `AudioPipeline.follow` does with the source it has and the one it is asked for.
public enum AudioSourceRule {
    /// Where the pipeline's source is: none (`idle`), on its way up, running, or ended by itself or failed
    /// to start (then `AudioPipeline` keeps its key, so the same source is not tried again at once).
    public enum Phase: Equatable, Sendable { case idle, starting, running, ended }
    public enum Action: Equatable, Sendable {
        /// Nothing to do.
        case keep
        /// Stop whatever runs (or ended) and start the wanted source, with a new epoch.
        case start
        /// Stop whatever runs, and have none.
        case stop
    }
    /// A source that ended by itself or failed to start is tried again at most this often.
    public static let retryInterval: Double = 10
    /// The longest the pipeline waits, after a start, before it tries a source that keeps failing again.
    public static let retryCap: Double = 160

    /// The same source (an app by its pid and its display) running or starting: keep it (a resize, another
    /// window of the same app on the same display). The same one ended by itself or failed: start it
    /// again, at most once every `retryInterval` since its last start. Another app, the same app on
    /// another display, the desktop, the test tone: a new stream and a new epoch. None: stop.
    public static func decide(current: AudioKey, phase: Phase, lastStartAt: Double, wanted: AudioKey,
                              now: Double) -> Action {
        if wanted == .none { return current == .none && phase == .idle ? .keep : .stop }
        guard wanted == current, phase != .idle else { return .start }
        switch phase {
        case .starting, .running: return .keep
        case .ended: return now - lastStartAt >= retryInterval ? .start : .keep
        case .idle: return .start
        }
    }

    /// How long from `now` until the pipeline tries a source that ended by itself or failed to start
    /// again on its own: `retryInterval` after its last start, twice as long for each failure in a row
    /// before the last (`failures`, at least 1), at most `retryCap`: 10, 20, 40, 80, then 160 s. 0 once
    /// that time has passed, never more than the whole wait. Nil unless the source ended and one is
    /// still wanted.
    public static func retryIn(phase: Phase, wanted: AudioKey, lastStartAt: Double, failures: Int,
                               now: Double) -> Double? {
        guard phase == .ended, wanted != .none else { return nil }
        let doublings = min(max(failures, 1), 8) - 1
        let wait = min(retryCap, retryInterval * Double(1 << doublings))
        return max(0, wait - max(0, now - lastStartAt))
    }

    /// The failures in a row once a try of a source has failed to start (`ranFor` nil) or ended by itself
    /// after `ranFor` seconds: one more than `previous`, but an end after `retryInterval` or more of
    /// running is the first of a new run of them.
    public static func failures(after previous: Int, ranFor: Double?) -> Int {
        if let ranFor, ranFor >= retryInterval { return 1 }
        return max(previous, 0) + 1
    }
}

/// How a delivered buffer's samples are laid out, from its AudioStreamBasicDescription, and the one
/// conversion the encoder needs: interleaved stereo Float32. ScreenCaptureKit documents 48 kHz stereo,
/// but the layout is not documented, so it is read from each buffer's description and never assumed.
public struct PCMLayout: Equatable, Sendable, CustomStringConvertible {
    public enum Sample: Equatable, Sendable { case float32, int16, int32 }
    public var sample: Sample
    public var channels: Int
    public var interleaved: Bool

    public init(sample: Sample, channels: Int, interleaved: Bool) {
        self.sample = sample
        self.channels = channels
        self.interleaved = interleaved
    }

    /// CoreAudioTypes' constants (this file is Foundation-free): kAudioFormatLinearPCM ('lpcm'),
    /// kAudioFormatFlagIsFloat, kAudioFormatFlagIsBigEndian, kAudioFormatFlagIsSignedInteger,
    /// kAudioFormatFlagIsNonInterleaved.
    public static let linearPCM: UInt32 = 0x6C70_636D
    public static let flagIsFloat: UInt32 = 1 << 0
    public static let flagIsBigEndian: UInt32 = 1 << 1
    public static let flagIsSignedInteger: UInt32 = 1 << 2
    public static let flagIsNonInterleaved: UInt32 = 1 << 5

    /// The layout of linear PCM of 32-bit float, or 16- or 32-bit signed integers, native endian, one
    /// channel or more; nil for anything else (the pipeline then says it cannot use the sound).
    public static func from(formatID: UInt32, flags: UInt32, bitsPerChannel: UInt32, channels: UInt32) -> PCMLayout? {
        guard formatID == linearPCM, channels >= 1, flags & flagIsBigEndian == 0 else { return nil }
        let sample: Sample
        if flags & flagIsFloat != 0 {
            guard bitsPerChannel == 32 else { return nil }
            sample = .float32
        } else if flags & flagIsSignedInteger != 0 {
            switch bitsPerChannel {
            case 16: sample = .int16
            case 32: sample = .int32
            default: return nil
            }
        } else {
            return nil
        }
        return PCMLayout(sample: sample, channels: Int(channels), interleaved: flags & flagIsNonInterleaved == 0)
    }

    /// "32-bit float, non-interleaved", for the first buffer's line.
    public var description: String {
        let kind: String
        switch sample {
        case .float32: kind = "32-bit float"
        case .int16: kind = "16-bit integer"
        case .int32: kind = "32-bit integer"
        }
        return "\(kind), \(interleaved ? "interleaved" : "non-interleaved")"
    }

    private var bytesPerSample: Int { sample == .int16 ? 2 : 4 }

    /// `frames` frames from `buffers` (one per channel when non-interleaved, else one holding every
    /// channel) as interleaved stereo Float32: one channel doubled, the first two of more. Nil when the
    /// buffers are fewer or shorter than the layout says.
    public func stereo(frames: Int, buffers: [UnsafeRawBufferPointer]) -> [Float]? {
        guard frames >= 0 else { return nil }
        let stride = bytesPerSample
        if interleaved {
            guard let b = buffers.first, b.count >= frames * channels * stride else { return nil }
        } else {
            guard buffers.count >= channels, buffers.prefix(channels).allSatisfy({ $0.count >= frames * stride }) else { return nil }
        }
        func value(channel c: Int, frame f: Int) -> Float {
            let (buffer, offset) = interleaved ? (buffers[0], (f * channels + c) * stride) : (buffers[c], f * stride)
            switch sample {
            case .float32: return buffer.loadUnaligned(fromByteOffset: offset, as: Float.self)
            case .int16: return Float(buffer.loadUnaligned(fromByteOffset: offset, as: Int16.self)) / 32_768
            case .int32: return Float(Double(buffer.loadUnaligned(fromByteOffset: offset, as: Int32.self)) / 2_147_483_648)
            }
        }
        let right = channels >= 2 ? 1 : 0
        var out = [Float](repeating: 0, count: frames * 2)
        for f in 0..<frames {
            out[2 * f] = value(channel: 0, frame: f)
            out[2 * f + 1] = value(channel: right, frame: f)
        }
        return out
    }
}

/// The first minute of a capture's buffers, for one log line: how many, how close their time stamps
/// kept to contiguous, how many were further off than the packetizer's tolerance (each such one starts
/// a new segment), and how many were silent.
public struct AudioBufferTally: Equatable, Sendable {
    public private(set) var buffers = 0
    public private(set) var gaps = 0
    public private(set) var silent = 0
    /// The largest distance from contiguous among the buffers within the tolerance, in seconds.
    public private(set) var worstJitter = 0.0
    private var expected: Double?

    public init() {}

    public mutating func add(frames: Int, sampleRate: Double, hostTime: Double, silent isSilent: Bool) {
        buffers += 1
        if isSilent { silent += 1 }
        if let expected {
            let off = abs(hostTime - expected)
            if off <= 0.25 * Double(frames) / sampleRate { worstJitter = max(worstJitter, off) } else { gaps += 1 }
        }
        expected = hostTime + Double(frames) / sampleRate
    }

    /// "Audio: first minute: 2812 buffers, time stamps at most 0.3 ms from contiguous, 0 gaps, 1406 silent."
    public var line: String {
        let jitter = (worstJitter * 10_000).rounded() / 10   // ms, one decimal
        return "Audio: first minute: \(buffers) buffers, time stamps at most \(jitter) ms from contiguous, "
            + "\(gaps) gap\(gaps == 1 ? "" : "s"), \(silent) silent."
    }
}
