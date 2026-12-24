// DarkoAudio — what the encoder and the decoder share: AAC-ELD's format, an owned AudioConverter, a failure.
//
// Derived from Sill (https://github.com/Saffsanity/sill @16a7d44): Sources/SillHost/AudioEncoder.swift and
// iOSClient/AudioDecoder.swift. Copyright 2026 Noah Saffer. Licensed under the Apache License, Version 2.0
// (see LICENSE and NOTICE). Modified by darko-display contributors. Modifications Copyright 2026
// darko-display contributors, under the same license.

import AudioToolbox

/// An AudioToolbox call that failed.
struct AudioCodecFailure: Error, CustomStringConvertible {
    let status: OSStatus
    let step: String
    var description: String { "\(step) failed (\(status)\(fourCC))" }

    /// OSStatus values that are four printable characters ('fmt?') read better that way.
    private var fourCC: String {
        let bytes = withUnsafeBytes(of: status.bigEndian, Array.init)
        guard bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return "" }
        return ", '" + String(decoding: bytes, as: UTF8.self) + "'"
    }
}

/// Throws unless `status` is noErr; `step` names the call.
func check(_ status: OSStatus, _ step: String) throws {
    guard status == noErr else { throw AudioCodecFailure(status: status, step: step) }
}

/// An input proc's status once its input has been handed over: the converter returns what it made and keeps
/// its state for the next call ('nomo', never a real AudioToolbox error).
let converterNoMoreInput: OSStatus = 0x6E6F_6D6F

/// AAC-ELD at 48 kHz in `channels` channels, `framesPerPacket` frames a packet, as AudioToolbox fills it in.
func eldFormat(framesPerPacket: Int, channels: Int) throws -> AudioStreamBasicDescription {
    var format = AudioStreamBasicDescription()
    format.mFormatID = kAudioFormatMPEG4AAC_ELD
    format.mSampleRate = 48_000
    format.mChannelsPerFrame = UInt32(channels)
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    try check(AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nil, &size, &format), "AAC-ELD's format")
    format.mFramesPerPacket = UInt32(framesPerPacket)
    return format
}

/// An AudioConverter, disposed with its owner.
final class Converter {
    let ref: AudioConverterRef

    init(from input: AudioStreamBasicDescription, to output: AudioStreamBasicDescription) throws {
        var input = input, output = output
        var made: AudioConverterRef?
        try check(AudioConverterNew(&input, &output, &made), "AudioConverterNew")
        guard let made else { throw AudioCodecFailure(status: noErr, step: "AudioConverterNew") }
        ref = made
    }

    deinit {
        AudioConverterDispose(ref)
    }

    /// Property `id`, read over `value` (which gives its type).
    func property<T: BitwiseCopyable>(_ id: AudioConverterPropertyID, _ step: String, into value: T) throws -> T {
        var value = value
        var size = UInt32(MemoryLayout<T>.size)
        try check(AudioConverterGetProperty(ref, id, &size, &value), step)
        return value
    }

    /// A new segment: what the converter holds is dropped, and the next packet starts as on a fresh one.
    func reset() {
        AudioConverterReset(ref)
    }
}
