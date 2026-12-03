// DarkoAudio — the Mac's sound, decoded: AAC-ELD packets in, 48 kHz stereo Float32 out (AudioToolbox).
//
// Derived from Sill (https://github.com/Saffsanity/sill @16a7d44): iOSClient/AudioDecoder.swift.
// Copyright 2026 Noah Saffer. Licensed under the Apache License, Version 2.0 (see LICENSE and NOTICE).
// Modifications Copyright 2026 darko-display contributors, under the same license.
//
// Changes from Sill (Apache-2.0 §4(b)):
// - Public API for the DarkoAudioCodec module, built for macOS and iOS (CoreAudio imported on both).
// - The codec-name list (`codecs = ["aac-eld"]`) moved to DarkoAudioWire (`AudioCodecID.supported`), so
//   this module stays independent of the wire.
// - The input proc is a module-level constant; `Failure` is Sendable for Swift 6.

public import Foundation
import AudioToolbox
import CoreAudio   // UnsafeMutableAudioBufferListPointer

/// The Mac's sound, decoded: AAC-ELD packets in, 48 kHz stereo Float32 out, a buffer per channel (the
/// format AVAudioPlayerNode plays), one packet at a time. Knows nothing of the wire (the caller reads
/// the format message's codec, packet size and cookie).
///
/// A fresh or reset decoder decodes packet n of a segment to its frames n·F to (n+1)·F − 1, the first
/// `primingFrames` of a segment being the codec's own. One that starts in the middle of a segment (a
/// Viewer joining, the packet after a gap) decodes its first packet to noise, its second within −41 dB
/// and its fourth exactly: the caller drops the first and fades in the next.
///
/// Threads: every call on one queue; nothing here locks. Not Sendable.
public final class AudioDecoder {
    public struct Failure: Error, CustomStringConvertible, Sendable {
        public let status: OSStatus
        public let step: String
        public var description: String { "\(step) failed (\(status))" }
    }

    public static let sampleRate = 48_000.0
    public static let channels = 2
    /// The largest packet size a decoder is made for.
    public static let maxFramesPerPacket = 8192

    public let framesPerPacket: Int

    private let converter: AudioConverterRef
    private let feed = DecoderFeed()
    private let list: UnsafeMutableAudioBufferListPointer
    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>

    /// A decoder for AAC-ELD at 48 kHz stereo, `framesPerPacket` frames a packet, with the encoder's
    /// magic cookie (its AudioSpecificConfig).
    public init(framesPerPacket: Int, cookie: Data) throws {
        guard (1...Self.maxFramesPerPacket).contains(framesPerPacket) else { throw Failure(status: -50, step: "the packet size") }
        var input = AudioStreamBasicDescription()
        input.mFormatID = kAudioFormatMPEG4AAC_ELD
        input.mSampleRate = Self.sampleRate
        input.mChannelsPerFrame = UInt32(Self.channels)
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var status = AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nil, &size, &input)
        guard status == noErr else { throw Failure(status: status, step: "AAC-ELD's format") }
        input.mFramesPerPacket = UInt32(framesPerPacket)
        var output = AudioStreamBasicDescription(mSampleRate: Self.sampleRate, mFormatID: kAudioFormatLinearPCM,
                                                 mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
                                                 mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                                                 mChannelsPerFrame: UInt32(Self.channels), mBitsPerChannel: 32, mReserved: 0)
        var made: AudioConverterRef?
        status = AudioConverterNew(&input, &output, &made)
        guard status == noErr, let converter = made else { throw Failure(status: status, step: "AudioConverterNew") }
        if !cookie.isEmpty {
            status = cookie.withUnsafeBytes {
                AudioConverterSetProperty(converter, kAudioConverterDecompressionMagicCookie, UInt32(cookie.count), $0.baseAddress!)
            }
            guard status == noErr else { AudioConverterDispose(converter); throw Failure(status: status, step: "the magic cookie") }
        }
        self.converter = converter
        self.framesPerPacket = framesPerPacket
        left = .allocate(capacity: framesPerPacket)
        right = .allocate(capacity: framesPerPacket)
        list = AudioBufferList.allocate(maximumBuffers: Self.channels)
    }

    deinit {
        AudioConverterDispose(converter)
        left.deallocate()
        right.deallocate()
        free(list.unsafeMutablePointer)
    }

    /// One packet's frames, a buffer per channel: `framesPerPacket` of them from a packet the decoder can
    /// use. Nil when the converter made nothing (a packet it refused) or for an empty packet.
    public func decode(_ packet: Data) -> (left: [Float], right: [Float])? {
        guard !packet.isEmpty else { return nil }
        return packet.withUnsafeBytes { raw -> (left: [Float], right: [Float])? in
            feed.packet = raw.baseAddress
            feed.bytes = raw.count
            defer { feed.packet = nil; feed.bytes = 0 }
            let byteCount = UInt32(framesPerPacket * MemoryLayout<Float>.size)
            list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: byteCount, mData: left)
            list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: byteCount, mData: right)
            var frames = UInt32(framesPerPacket)
            let status = AudioConverterFillComplexBuffer(converter, decoderSupply, Unmanaged.passUnretained(feed).toOpaque(),
                                                         &frames, list.unsafeMutablePointer, nil)
            guard status == noErr || status == decoderNoMoreInput, frames > 0 else { return nil }
            let n = Int(frames)
            return (Array(UnsafeBufferPointer(start: left, count: n)), Array(UnsafeBufferPointer(start: right, count: n)))
        }
    }

    /// The next packet decodes as on a fresh decoder (a new segment, the packet after a gap).
    public func reset() {
        AudioConverterReset(converter)
    }
}

/// 'nomo': the input proc has handed its packet over (never a real AudioToolbox error).
private let decoderNoMoreInput: OSStatus = 0x6E6F_6D6F

/// The packet the input proc hands the converter, once, with its description: memory of its own, since
/// the converter reads the description after the proc returns.
private final class DecoderFeed {
    var packet: UnsafeRawPointer?
    var bytes = 0
    let description = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)
    deinit { description.deallocate() }
}

private let decoderSupply: AudioConverterComplexInputDataProc = { _, count, data, descriptions, context in
    let feed = Unmanaged<DecoderFeed>.fromOpaque(context!).takeUnretainedValue()
    guard let packet = feed.packet, feed.bytes > 0 else {
        count.pointee = 0
        return decoderNoMoreInput
    }
    count.pointee = 1
    data.pointee.mNumberBuffers = 1
    data.pointee.mBuffers.mNumberChannels = UInt32(AudioDecoder.channels)
    data.pointee.mBuffers.mDataByteSize = UInt32(feed.bytes)
    data.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: packet)
    feed.description.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(feed.bytes))
    descriptions?.pointee = feed.description
    feed.packet = nil
    feed.bytes = 0
    return noErr
}
