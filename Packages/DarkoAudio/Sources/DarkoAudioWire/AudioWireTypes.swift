// DarkoAudio — the small value types of the audio wire: codec ids, source kinds, stream status, errors.
// Copyright 2026 darko-display contributors. Licensed under the Apache License, Version 2.0 (see LICENSE).
//
// The codec and source values follow Sill's AudioCodec / AudioFormat.source vocabulary
// (Sources/StreamProtocol/Audio.swift @16a7d44), carried as bytes instead of JSON strings.

/// A codec on the wire (`AUDIO_FORMAT.codec`, and `EXT_HELLO`'s codec list). A struct, not an enum: a
/// reader keeps a value it does not know (a later Host's codec) and simply does not play it.
public struct AudioCodecID: RawRepresentable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    /// AAC-ELD (AudioToolbox's kAudioFormatMPEG4AAC_ELD): 48 kHz stereo, 480 or 512 frames a packet, 128 kbps.
    public static let aacELD = AudioCodecID(rawValue: 1)

    /// What this package's Host makes and its Viewer plays, best first.
    public static let supported: [AudioCodecID] = [.aacELD]

    /// The codec a Host sends a Viewer: the first of the Viewer's list (best first) that the Host makes.
    /// Nil for no list or nothing in common: that Viewer gets no audio. (Sill's `AudioCodec.choose`.)
    public static func choose(offered: [AudioCodecID]?, makes: [AudioCodecID] = supported) -> AudioCodecID? {
        guard let offered else { return nil }
        return offered.first { makes.contains($0) }
    }

    public var description: String { self == .aacELD ? "aac-eld" : "codec(\(rawValue))" }
}

/// What the sound is of (`AUDIO_FORMAT.source`, `AUDIO_STATE.source`). Display only.
public struct AudioSourceKind: RawRepresentable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    /// The whole Mac (every app but the Host, and any excluded bundle).
    public static let desktop = AudioSourceKind(rawValue: 0)
    /// One app (the label names it).
    public static let app = AudioSourceKind(rawValue: 1)
    /// The test tone of a synthetic Host.
    public static let test = AudioSourceKind(rawValue: 2)

    public var isKnown: Bool { rawValue <= 2 }

    public var description: String {
        switch self {
        case .desktop: return "desktop"
        case .app: return "app"
        case .test: return "test"
        default: return "source(\(rawValue))"
        }
    }
}

/// The Host's audio state (`AUDIO_STATE.status`, DARKO_EXT sub 0x11): what the Viewer shows next to its
/// audio switch. The control-plane codec lives in DarkoCore; the values live here so the Host pipeline
/// and the Viewer agree on them.
public struct AudioStreamStatus: RawRepresentable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let off = AudioStreamStatus(rawValue: 0)
    public static let starting = AudioStreamStatus(rawValue: 1)
    public static let capturing = AudioStreamStatus(rawValue: 2)
    public static let failed = AudioStreamStatus(rawValue: 3)
    /// The Mac's screen is locked: capture stopped on purpose (Sill parity).
    public static let locked = AudioStreamStatus(rawValue: 4)

    public var isKnown: Bool { rawValue <= 4 }

    public var description: String {
        switch self {
        case .off: return "off"
        case .starting: return "starting"
        case .capturing: return "capturing"
        case .failed: return "failed"
        case .locked: return "locked"
        default: return "status(\(rawValue))"
        }
    }
}

/// Why a message could not be encoded. Decoding never throws: a malformed body is `nil`.
public enum AudioWireError: Error, Hashable, Sendable {
    /// `AUDIO_FORMAT.cookie` longer than `AudioFormatMessage.maxCookieLength`.
    case cookieTooLong(Int)
    /// `AUDIO_PACKETS` with a count outside `1...AudioPacketsMessage.maxCount`.
    case packetCount(Int)
    /// An empty codec packet (no encoder makes one).
    case emptyPacket(index: Int)
    /// A codec packet longer than `AudioPacketsMessage.maxPacketLength`.
    case packetTooLong(index: Int, length: Int)
    /// A body over `AudioStreamMessage.maxBodyLength`.
    case bodyTooLong(Int)
    /// A field whose value the format forbids (a sample rate, channel count or packet size of 0).
    case invalidField(String)
}
