// DarkoAudio — a voice on its way back to the Mac (Use as Mac Mic): AAC-ELD at 48 kHz mono, 32 kbps, 10 ms a packet
// (about 40 bytes). The Mac's own sound's codec (`AudioEncoder`, `AudioDecoder`) in one channel.
//
// Copyright 2026 darko-display contributors. Licensed under the Apache License, Version 2.0 (see LICENSE).

public import Foundation

/// 48 kHz mono Float32 in, one AAC-ELD packet out per block of `framesPerPacket`.
///
/// Threads: every call on one queue; nothing here locks. Not Sendable.
public final class MonoAudioEncoder {
    public static let sampleRate = AudioEncoder.sampleRate
    public static let bitrate = 32_000
    /// 10 ms.
    public static let framesPerPacket = 480

    private let encoder: AudioEncoder

    public init() throws {
        encoder = try AudioEncoder(framesPerPacket: Self.framesPerPacket, channels: 1, bitrate: Self.bitrate)
    }

    /// The magic cookie the decoder needs, and the codec's delay in frames.
    public var cookie: Data { encoder.cookie }
    public var priming: Int { encoder.priming }

    /// One packet for exactly `framesPerPacket` frames (nil for another count).
    public func encode(_ block: [Float]) -> Data? { encoder.encode(block) }
    /// A new segment: what the encoder holds is dropped.
    public func reset() { encoder.reset() }
}

/// `MonoAudioEncoder`'s packets in, 48 kHz mono Float32 out. The first packet after a gap decodes to noise
/// (`AudioDecoder`): the caller drops it.
///
/// Threads: every call on one queue; nothing here locks. Not Sendable.
public final class MonoAudioDecoder {
    private let decoder: AudioDecoder

    public init(framesPerPacket: Int = MonoAudioEncoder.framesPerPacket, cookie: Data) throws {
        decoder = try AudioDecoder(framesPerPacket: framesPerPacket, cookie: cookie, channels: 1)
    }

    /// One packet's frames; nil for one the decoder can't use.
    public func decode(_ packet: Data) -> [Float]? { decoder.decodeChannels(packet)?.first }
    /// The next packet decodes as on a fresh decoder.
    public func reset() { decoder.reset() }
}
