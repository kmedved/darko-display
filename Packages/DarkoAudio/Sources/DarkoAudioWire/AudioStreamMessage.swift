// DarkoAudio — the audio messages of the darko stream (DarkoCore's `DarkoStream` framing) and the sink.
//
// Derived in part from Sill (https://github.com/Saffsanity/sill @16a7d44): Sources/StreamProtocol/
// Audio.swift (`AudioMessage`). Copyright 2026 Noah Saffer. Licensed under the Apache License, Version
// 2.0 (see LICENSE and NOTICE). Modified by darko-display contributors. Modifications Copyright 2026
// darko-display contributors, same license.

public import Foundation
import DarkoCore

/// One audio message of the darko stream.
public enum AudioStreamMessage: Hashable, Sendable {
    case format(AudioFormatMessage)
    case packets(AudioPacketsMessage)

    /// `0x01 AUDIO_FORMAT`.
    public static let typeFormat: UInt8 = 0x01
    /// `0x02 AUDIO_PACKETS`.
    public static let typePackets: UInt8 = 0x02

    /// The types this build parses. Another type with a valid length is skipped (forward
    /// compatibility); a known type with an invalid body is malformed.
    public static func isKnownType(_ t: UInt8) -> Bool { t == typeFormat || t == typePackets }

    public var type: UInt8 {
        switch self {
        case .format: return Self.typeFormat
        case .packets: return Self.typePackets
        }
    }

    public func encodedBody() throws(AudioWireError) -> Data {
        switch self {
        case .format(let f): return try f.encodedBody()
        case .packets(let p): return try p.encodedBody()
        }
    }

    /// The whole TLV: `type u8 | len varint | body`, ready for the darko stream.
    public func framed() throws(AudioWireError) -> Data {
        let body = try encodedBody()
        guard let tlv = DarkoStream.encodeTLV(type: type, body: body) else { throw .bodyTooLong(body.count) }
        return tlv
    }

    /// The message for a known type and a valid body; nil otherwise (an unknown type included, which the
    /// caller tells apart with `isKnownType`). Never traps.
    public static func parseBody(type: UInt8, _ body: Data) -> AudioStreamMessage? {
        switch type {
        case typeFormat: return AudioFormatMessage.parse(body: body).map(AudioStreamMessage.format)
        case typePackets: return AudioPacketsMessage.parse(body: body).map(AudioStreamMessage.packets)
        default: return nil
        }
    }
}

/// Where the Host's audio messages go: the darko stream (DarkoEngine's `AudioStreamSender`). Called on the
/// audio pipeline's queue, in order, one whole TLV per call.
public protocol AudioPacketSink: AnyObject {
    /// One whole TLV (`type u8 | len varint | body`), to be written to the darko stream as it is.
    func send(_ bytes: Data)
}

extension AudioPacketSink {
    /// Frames and sends one message.
    public func send(_ message: AudioStreamMessage) throws(AudioWireError) {
        send(try message.framed())
    }
}
