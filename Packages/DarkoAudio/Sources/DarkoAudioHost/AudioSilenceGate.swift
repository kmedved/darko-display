// DarkoAudio — silence suppression (DTX): no packets while the Mac makes no sound but one a second, and a
// resume that starts clean a block early. Nothing new on the wire: what goes out is what a capture gap makes.
// Copyright 2026 darko-display contributors. Licensed under the Apache License, Version 2.0 (see LICENSE).

/// Silence suppression (DTX) for one epoch's blocks, between the packetizer and the encoder.
///
/// Why: with nothing playing, ScreenCaptureKit still delivers buffers, all zeros, and each block of them was a
/// packet: 100 a second of AAC-ELD silence (a session on a phone hotspot: 3,001 of 3,001 buffers silent, about
/// 19 % on top of the picture's UDP), on the darko stream at control priority beside the input and the pings.
///
/// Silence is digital silence: a block none of whose samples reaches `threshold` (−100 dBFS, under 16-bit's
/// last bit). Quiet sound (a fade's tail, a room tone, dither at −90 dBFS) is never held back.
///
/// The rule, block by block:
/// - Sound, and the first `hangover` (0.4 s) of silence after it, go out as before: the codec's delayed
///   output and its tail go with them, and a pause within the sound (between words, between notes) never
///   stops the stream.
/// - Past that, a silent block is held back, but one goes out every `keepaliveInterval` (1 s): the Viewer's
///   output keeps running (AudioOutput stops its engine after 10 s without a packet, and its start would
///   cost the next sound its first packets), and its floor (rule 1: the least delay, 1 s buckets over 10 s)
///   keeps a packet in every bucket, so the sound after a silence is placed where it belongs, with no step.
///   Its cover (rule 2: the largest delay over the same window) is only what the keepalives saw, though:
///   after a silence longer than the window, a link's rare delay peaks (a keyframe's burst) are learnt
///   again at the first of them, as one gap. Any rate a Viewer would not notice leaves that (2 s, 1 s and
///   0.25 s alike; it takes 10 a second); 1 s keeps every bucket fed, and halves the wait after the
///   Viewer's own engine stopped (a mute, a route) before a packet starts it again.
/// - A block whose block before it did not go out starts a segment: the packet carries the segment flag and
///   the encoder is reset before it (the pipeline does both for a block marked `segmentStart`). That is what
///   the packetizer makes after a capture gap, and what every Viewer does with it: a fresh decoder, the
///   priming dropped, the packet placed by its stamp, faded in, and the packet before it faded out. `seq`
///   counts packets sent, so it never skips (a skip without the flag would be a join: the packet dropped).
/// - Sound after a silence: the block before it, held back and silent, goes out first, as the segment's
///   first block (its pre-roll), and the sound follows it in the same segment. The Viewer drops the codec's
///   priming and fades in the pre-roll's frames, which are silence; the sound's first block is decoded on a
///   running decoder, whole, and follows on the timeline unfaded. Without it, the first 5 ms of the sound
///   would be under the fade-in and decoded cold. The pre-roll goes out a block later than its frames (with
///   the sound's block), which the Viewer's cover takes as a block (10 ms) of jitter: under its least (20 ms
///   at home, 60 ms away) unless the link already jitters near it.
///
/// Every block keeps its own stamp: a reset encoder's first packet decodes, after its priming, to the
/// block's first frame, which is what the packetizer's stamp (frame `index × F − P`) already says.
///
/// A value, kept on the pipeline's queue beside the packetizer; one per epoch.
public struct AudioSilenceGate: Sendable {
    /// No sample's magnitude reaches it: digital silence (−100 dBFS).
    public static let threshold: Float = 1e-5
    /// Seconds of silence sent as usual before the packets stop.
    public static let hangover = 0.4
    /// While silent, one packet this often, in seconds of the blocks' host time.
    public static let keepaliveInterval = 1.0

    public let framesPerPacket: Int
    public let sampleRate: Double
    public let hangover: Double
    public let keepaliveInterval: Double

    /// Silent blocks never sent. The block held back last counts once it is let go (another replaces it, or
    /// a segment starts); one that goes out as a pre-roll never counts.
    public private(set) var suppressed = 0
    /// Silent blocks sent while silent (`keepaliveInterval`).
    public private(set) var keepalives = 0
    /// The times the packets stopped (silence past the hangover), and the times sound came back after.
    public private(set) var silences = 0
    public private(set) var resumes = 0
    /// Silent blocks are being held back now.
    public private(set) var quiet = false

    /// Silent frames in a row, up to the last block.
    private var silentFrames = 0
    /// The host time of the last block sent.
    private var lastSent: Double?
    /// The block before the next one was sent.
    private var previousSent = false
    /// The last block, held back: the pre-roll if sound follows it.
    private var held: AudioBlock?

    public init(framesPerPacket: Int, sampleRate: Double, hangover: Double = AudioSilenceGate.hangover,
                keepaliveInterval: Double = AudioSilenceGate.keepaliveInterval) {
        self.framesPerPacket = framesPerPacket
        self.sampleRate = sampleRate
        self.hangover = hangover
        self.keepaliveInterval = keepaliveInterval
    }

    /// No sample reaches `threshold` (a NaN is not silence).
    public static func isSilent(_ samples: [Float]) -> Bool {
        for s in samples where !(abs(s) < threshold) { return false }
        return true
    }

    /// The blocks to encode and send for `block`, in order: none (held back), the block (its `segmentStart`
    /// set when the block before it did not go out), or, for sound after a silence, the block before it as
    /// the pre-roll (`segmentStart`) and then the block.
    public mutating func admit(_ block: AudioBlock) -> [AudioBlock] {
        if block.segmentStart {
            // A new segment (a gap in the capture): nothing before it to follow, or to start a block early.
            letGo()
            previousSent = false
        }
        let silent = Self.isSilent(block.samples)
        silentFrames = silent ? silentFrames + framesPerPacket : 0
        if silent, Double(silentFrames) > hangover * sampleRate {
            if !quiet {
                quiet = true
                silences += 1
            }
            let halfBlock = 0.5 * Double(framesPerPacket) / sampleRate
            guard let last = lastSent, block.hostTime - last < keepaliveInterval - halfBlock else {
                keepalives += 1
                return send(block, preRoll: false)
            }
            letGo()
            held = block
            previousSent = false
            return []
        }
        if quiet {
            // Sound again (silence under the hangover never comes while quiet: the count goes on).
            quiet = false
            resumes += 1
        }
        return send(block, preRoll: !silent)
    }

    /// `block` goes out: as it is when the block before it went out; else as a segment's first block, or
    /// after the block before it (held back) as the segment's first when `preRoll`.
    private mutating func send(_ block: AudioBlock, preRoll: Bool) -> [AudioBlock] {
        var out: [AudioBlock] = []
        var b = block
        if !b.segmentStart, !previousSent {
            if preRoll, var pre = held, pre.index + 1 == b.index {
                pre.segmentStart = true
                out.append(pre)
                held = nil
            } else {
                b.segmentStart = true
            }
        }
        letGo()
        out.append(b)
        previousSent = true
        lastSent = b.hostTime
        return out
    }

    /// The block held back goes for good.
    private mutating func letGo() {
        guard held != nil else { return }
        held = nil
        suppressed += 1
    }
}
