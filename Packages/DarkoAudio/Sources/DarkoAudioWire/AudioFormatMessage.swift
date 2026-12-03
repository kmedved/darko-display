// DarkoAudio — AUDIO_FORMAT (darko stream type 0x01): how to decode the packets of one epoch.
//
// Derived from Sill (https://github.com/Saffsanity/sill @16a7d44): Sources/StreamProtocol/Audio.swift
// (`AudioFormat`). Copyright 2026 Noah Saffer. Licensed under the Apache License, Version 2.0 (see
// LICENSE and NOTICE). Modifications Copyright 2026 darko-display contributors, under the same license.
//
// Changes from Sill (Apache-2.0 §4(b)):
// - Binary little-endian layout (blueprint §3) instead of JSON with optional fields; every field is
//   required, and a reader ignores bytes after the label (fields a later Host appends).
// - `codec` and `source` are bytes (`AudioCodecID`, `AudioSourceKind`) instead of strings; the app
//   name is the `label` (≤ 64 UTF-8 bytes, cleaned with `AudioLabel`).
// - Strict structural validation (INV-6 style): truncated fields, an overlong or oversized cookie
//   length, a label over 64 bytes or not UTF-8, and a zero rate, channel count or packet size are
//   malformed. Never traps.

public import Foundation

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
    /// `.aacELD` in M1. A Viewer that does not play it ignores the sound.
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
        let label = Array(AudioLabel.clean(self.label).utf8)
        var w = WireWriter(reserving: Self.fixedLength + 2 + cookie.count + 1 + label.count)
        w.u16(epoch)
        w.u8(codec.rawValue)
        w.u32(sampleRate)
        w.u8(channels)
        w.u16(framesPerPacket)
        w.u16(primingFrames)
        w.u32(bitrate)
        w.u8(source.rawValue)
        w.varint(UInt32(cookie.count))
        w.append(cookie)
        w.u8(UInt8(label.count))
        w.append(label)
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
    public static func parse(body: UnsafeRawBufferPointer) -> AudioFormatMessage? {
        guard body.count <= Int(AudioStreamMessage.maxBodyLength) else { return nil }
        var r = WireReader(body)
        guard let epoch = r.u16(), let codec = r.u8(), let sampleRate = r.u32(), let channels = r.u8(),
              let framesPerPacket = r.u16(), let primingFrames = r.u16(), let bitrate = r.u32(),
              let source = r.u8() else { return nil }
        guard sampleRate > 0, channels > 0, (1...maxFramesPerPacket).contains(framesPerPacket) else { return nil }
        guard let cookieLength = r.varint(), cookieLength <= UInt32(maxCookieLength),
              let cookie = r.bytes(Int(cookieLength)) else { return nil }
        guard let labelLength = r.u8(), Int(labelLength) <= maxLabelLength,
              let labelBytes = r.bytes(Int(labelLength)) else { return nil }
        let label = String(decoding: labelBytes, as: UTF8.self)
        guard Array(label.utf8) == labelBytes else { return nil }   // not UTF-8 (a replacement was made)
        // Bytes after the label are a later Host's fields: ignored.
        return AudioFormatMessage(epoch: epoch, codec: AudioCodecID(rawValue: codec), sampleRate: sampleRate, channels: channels,
                                  framesPerPacket: framesPerPacket, primingFrames: primingFrames, bitrate: bitrate,
                                  source: AudioSourceKind(rawValue: source), cookie: Data(cookie), label: label)
    }

    /// `parse(body:)` over `Data`.
    public static func parse(body: Data) -> AudioFormatMessage? {
        body.withUnsafeBytes { parse(body: $0) }
    }
}
