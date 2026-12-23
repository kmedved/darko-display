// DarkoAudio — AUDIO_FORMAT (darko stream type 0x01): how to decode the packets of one epoch.
//
// Derived from Sill (https://github.com/Saffsanity/sill @16a7d44): Sources/StreamProtocol/Audio.swift
// (`AudioFormat`). Copyright 2026 Noah Saffer. Licensed under the Apache License, Version 2.0 (see
// LICENSE and NOTICE). Modified by darko-display contributors. Modifications Copyright 2026
// darko-display contributors, under the same license.

public import Foundation
import DarkoCore

/// Host → Viewer: how to decode the packets of one epoch (one encoder). Sent before the epoch's first
/// packet, again for every new epoch (another source, a capture restarted, a new PCM format), and again
/// first thing after the darko stream is reopened.
///
///     epoch u16 · codec u8 · sampleRate u32 · channels u8 · framesPerPacket u16 · primingFrames u16 ·
///     bitrate u32 · source u8 · cookieLen varint · cookie · labelLen u8 · label
///
/// Little-endian. A reader ignores bytes after the label.
public struct AudioFormatMessage: Hashable, Sendable {
    /// The epoch of the packets this format belongs to (`AudioPacketsMessage.epoch`, wrapping).
    public var epoch: UInt16
    /// A Viewer that does not play it ignores the sound.
    public var codec: AudioCodecID
    /// 48000.
    public var sampleRate: UInt32
    /// 2.
    public var channels: UInt8
    /// 480 or 512: the frames each packet decodes to.
    public var framesPerPacket: UInt16
    /// 240 or 256: the decoded frames a new segment starts with that are the codec's own, before its
    /// first captured frame (the Viewer drops them).
    public var primingFrames: UInt16
    /// The encoder's target in bits per second, 128000 (display only).
    public var bitrate: UInt32
    /// What the sound is of (display only).
    public var source: AudioSourceKind
    /// The codec's magic cookie (AAC-ELD: its AudioSpecificConfig), which the Viewer's decoder needs.
    public var cookie: Data
    /// "Safari" for an app's sound; empty otherwise. Written cleaned and at most 64 UTF-8 bytes.
    public var label: String

    /// The bytes before `cookieLen`.
    public static let fixedLength = 17
    /// The longest cookie a reader takes (AAC-ELD's is a few bytes).
    public static let maxCookieLength = 1024
    /// The longest label, in UTF-8 bytes.
    public static let maxLabelLength = AudioLabel.maxBytes
    /// The largest packet size a reader takes (AudioDecoder's own bound).
    public static let maxFramesPerPacket: UInt16 = 8192

    public init(epoch: UInt16, codec: AudioCodecID = .aacELD, sampleRate: UInt32 = 48_000, channels: UInt8 = 2,
                framesPerPacket: UInt16, primingFrames: UInt16, bitrate: UInt32 = 128_000,
                source: AudioSourceKind, cookie: Data, label: String = "") {
        self.epoch = epoch
        self.codec = codec
        self.sampleRate = sampleRate
        self.channels = channels
        self.framesPerPacket = framesPerPacket
        self.primingFrames = primingFrames
        self.bitrate = bitrate
        self.source = source
        self.cookie = cookie
        self.label = AudioLabel.clean(label)
    }

    /// What this package's playout plays: AAC-ELD, 48 kHz stereo, 480 or 512 frames a packet.
    public var isPlayable: Bool {
        codec == .aacELD && sampleRate == 48_000 && channels == 2 && (framesPerPacket == 480 || framesPerPacket == 512)
    }

    // MARK: Encoding

    /// The body (no type byte, no length). Throws for a message no reader would take.
    public func encodedBody() throws(AudioWireError) -> Data {
        try validate()
        var w = DarkoByteWriter()
        w(epoch, codec.rawValue, sampleRate, channels, framesPerPacket, primingFrames, bitrate, source.rawValue)
        w.varint(UInt32(cookie.count))
        w.bytes(cookie)
        w.string(AudioLabel.clean(label))
        return Data(w.bytes)
    }

    private func validate() throws(AudioWireError) {
        guard sampleRate > 0 else { throw .invalidField("sampleRate 0") }
        guard channels > 0 else { throw .invalidField("channels 0") }
        guard (1...Self.maxFramesPerPacket).contains(framesPerPacket) else {
            throw .invalidField("framesPerPacket \(framesPerPacket)")
        }
        guard cookie.count <= Self.maxCookieLength else { throw .cookieTooLong(cookie.count) }
    }

    // MARK: Decoding

    /// The message, or nil for a malformed body. Never traps, whatever the input.
    public static func parse(body: Data) -> AudioFormatMessage? {
        guard body.count <= DarkoStream.maxBodyLength else { return nil }
        var r = DarkoByteReader([UInt8](body)[...])
        guard var message = try? AudioFormatMessage(epoch: r(), codec: AudioCodecID(rawValue: r()),
                                                    sampleRate: r(in: 1 ... .max), channels: r(in: 1 ... .max),
                                                    framesPerPacket: r(in: 1 ... maxFramesPerPacket),
                                                    primingFrames: r(), bitrate: r(),
                                                    source: AudioSourceKind(rawValue: r()), cookie: Data()),
              let cookieLength = try? r.varint(), cookieLength <= maxCookieLength,
              let cookie = try? r.take(Int(cookieLength)),
              let label = try? r.string(maxBytes: maxLabelLength) else { return nil }
        // Bytes after the label are a later Host's fields: ignored.
        message.cookie = Data(cookie)
        message.label = AudioLabel.clean(label)
        return message
    }
}
