// DarkoAudio — the iPhone's voice from its packets to the Mac's virtual microphone: decoded, and handed to the driver
// (Drivers/DarkoMicrophone) as its feed.
//
// Copyright 2026 darko-display contributors. Licensed under the Apache License, Version 2.0 (see LICENSE).

import DarkoAudioCodec
import DarkoMicRingBuffer
public import Foundation

/// A driver feed's bytes (`darko_mic_feed_parse` reads them).
public enum DarkoMicFeed {
    public static let maxFrames = Int(DARKO_MIC_FEED_MAX_FRAMES)

    /// `frames` (at most `maxFrames`) for `sessionID`, heard only within `leaseMS` of now.
    public static func data(sessionID: UInt32, leaseMS: UInt32, frames: [Float]) -> Data {
        let header = DarkoMicFeedHeader(magic: DARKO_MIC_FEED_MAGIC, version: UInt16(DARKO_MIC_FEED_VERSION), flags: 0,
                                        sessionID: sessionID, leaseMS: leaseMS)
        return withUnsafeBytes(of: header) { Data($0) } + frames.withUnsafeBytes { Data($0) }
    }
}

/// Where the feed goes: the driver's device (`DarkoMicDevice`).
public protocol DarkoMicSink: Sendable {
    /// `noErr`, or why the driver took nothing.
    func feed(_ data: Data) -> OSStatus
    func stop() -> OSStatus
}

/// One remote mic session at a time. Any thread; decoding and the driver's calls are on `queue`.
public final class RemoteMicFeeder: @unchecked Sendable {   // `live` is confined to `queue`
    /// The driver goes silent this long after the last feed, whatever became of Darko Host.
    public static let leaseMS: UInt32 = 1000

    private struct Live {
        var sessionID: UInt32
        var decoder: MonoAudioDecoder
        var framesPerPacket: Int
        var sink: any DarkoMicSink
        /// The packet expected next (nil before the first).
        var nextSeq: UInt32?
        var onRefused: @Sendable (OSStatus) -> Void
    }

    private let queue = DispatchQueue(label: "darko.audio.remote-mic", qos: .userInteractive)
    private var live: Live?

    public init() {}

    /// Ready for `sessionID`'s packets. Throws when the driver refuses Darko Host, or the codec can't be used.
    /// `onRefused`: the driver stopped taking the feed (once, any thread).
    public func begin(sessionID: UInt32, framesPerPacket: Int, cookie: Data, sink: any DarkoMicSink,
                      onRefused: @escaping @Sendable (OSStatus) -> Void) throws {
        let decoder = try MonoAudioDecoder(framesPerPacket: framesPerPacket, cookie: cookie)
        let new = Live(sessionID: sessionID, decoder: decoder, framesPerPacket: framesPerPacket, sink: sink,
                       onRefused: onRefused)
        let status = queue.sync { () -> OSStatus in
            endOnQueue()
            // Whatever a feed before this left goes, and the driver says now whether it takes this Host's.
            let status = sink.stop()
            if status == noErr { live = new }
            return status
        }
        guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    /// Consecutive packets, the first numbered `seq`. The first of all, or after a gap, decodes to noise: silence in
    /// its place.
    public func push(sessionID: UInt32, seq: UInt32, packets: [Data]) {
        queue.async { [self] in
            guard var now = live, now.sessionID == sessionID else { return }
            let joins = now.nextSeq != seq
            if joins { now.decoder.reset() }
            now.nextSeq = seq &+ UInt32(packets.count)
            live = now
            var frames: [Float] = []
            for (i, packet) in packets.enumerated() {
                let decoded = now.decoder.decode(packet)
                if let decoded, decoded.count == now.framesPerPacket, i > 0 || !joins {
                    frames += decoded
                } else {
                    frames += [Float](repeating: 0, count: now.framesPerPacket)
                }
            }
            let status = now.sink.feed(DarkoMicFeed.data(sessionID: sessionID, leaseMS: Self.leaseMS, frames: frames))
            if status != noErr {
                live = nil
                now.onRefused(status)
            }
        }
    }

    /// Silence at once, and nothing more of the session (synchronous: Quit waits for it).
    public func end() { queue.sync { endOnQueue() } }

    private func endOnQueue() {
        guard let ended = live else { return }
        live = nil
        _ = ended.sink.stop()
    }
}
