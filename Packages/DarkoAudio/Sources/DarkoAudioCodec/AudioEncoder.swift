// DarkoAudio — the Mac's sound as AAC-ELD (AudioToolbox): 48 kHz stereo Float32 in, one packet per block.
//
// Derived from Sill (https://github.com/Saffsanity/sill @16a7d44): Sources/SillHost/AudioEncoder.swift.
// Copyright 2026 Noah Saffer. Licensed under the Apache License, Version 2.0 (see LICENSE and NOTICE).
// Modified by darko-display contributors. Modifications Copyright 2026 darko-display contributors, under
// the same license.

public import Foundation
import AudioToolbox

/// The Mac's sound as AAC-ELD: 48 kHz stereo Float32 in, one packet of 480 or 512 frames out per block,
/// at 128 kbps. AudioToolbox only (no CoreMedia, no AVFoundation).
///
/// One block in is one packet out: the converter takes exactly a packet's frames of new input for each
/// packet it makes, and delays its output by its priming (`priming`, 240 or 256 frames): packet n of a
/// segment decodes, on a fresh decoder, to input frames n·F − P to (n+1)·F − P − 1, the first P of a
/// segment being the codec's own. `reset()` (AudioConverterReset) drops what the converter holds (at
/// most F − 1 + P frames) and starts the next packet with the same priming.
///
/// Threads: every call on one queue (the pipeline's); nothing here locks. Not Sendable.
public final class AudioEncoder {
    public static let sampleRate = 48_000.0
    public static let channels = 2
    public static let bitrate = 128_000

    /// The frames each packet decodes to (the converter's own figure, read back).
    public let framesPerPacket: Int
    /// The codec's delay: the decoded frames a segment starts with that are not input.
    public let priming: Int
    /// The magic cookie (AAC-ELD's AudioSpecificConfig), which the Viewer's decoder needs.
    public let cookie: Data
    /// The encoder's target, bits per second, as it reads back.
    public let bitrate: Int

    private let converter: Converter
    private let maxPacketBytes: Int
    private let output: UnsafeMutableRawPointer
    private let feed: EncoderFeed

    /// A converter from interleaved stereo Float32 at 48 kHz to AAC-ELD at 48 kHz, `framesPerPacket`
    /// (480 or 512) frames a packet.
    public convenience init(framesPerPacket: Int) throws {
        try self.init(framesPerPacket: framesPerPacket, channels: Self.channels, bitrate: Self.bitrate)
    }

    /// The same in `channels` channels at `bitrate` (`MonoAudioEncoder`).
    init(framesPerPacket: Int, channels: Int, bitrate target: Int) throws {
        feed = EncoderFeed(channels: channels)
        let ch = UInt32(channels)
        let input = AudioStreamBasicDescription(mSampleRate: Self.sampleRate, mFormatID: kAudioFormatLinearPCM,
                                                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                                mBytesPerPacket: 4 * ch, mFramesPerPacket: 1, mBytesPerFrame: 4 * ch,
                                                mChannelsPerFrame: ch, mBitsPerChannel: 32, mReserved: 0)
        converter = try Converter(from: input, to: eldFormat(framesPerPacket: framesPerPacket, channels: channels))
        var rate = UInt32(target)
        try check(AudioConverterSetProperty(converter.ref, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &rate),
                  "the bitrate")

        let format = try converter.property(kAudioConverterCurrentOutputStreamDescription, "the output format",
                                            into: AudioStreamBasicDescription())
        guard format.mFramesPerPacket > 0 else { throw AudioCodecFailure(status: noErr, step: "the output format") }
        self.framesPerPacket = Int(format.mFramesPerPacket)
        priming = Int(try converter.property(kAudioConverterPrimeInfo, "the priming", into: AudioConverterPrimeInfo()).leadingFrames)
        cookie = try Self.cookie(of: converter)
        bitrate = Int((try? converter.property(kAudioConverterEncodeBitRate, "the bitrate", into: rate)) ?? rate)
        let largest = (try? converter.property(kAudioConverterPropertyMaximumOutputPacketSize, "the largest packet", into: UInt32(0))) ?? 0
        maxPacketBytes = largest > 0 ? Int(largest) : 8192
        output = .allocate(byteCount: maxPacketBytes, alignment: 16)
    }

    /// The converter's magic cookie; empty when it has none.
    private static func cookie(of converter: Converter) throws -> Data {
        var size: UInt32 = 0
        guard AudioConverterGetPropertyInfo(converter.ref, kAudioConverterCompressionMagicCookie, &size, nil) == noErr, size > 0 else {
            return Data()
        }
        var cookie = Data(count: Int(size))
        try check(cookie.withUnsafeMutableBytes {
            AudioConverterGetProperty(converter.ref, kAudioConverterCompressionMagicCookie, &size, $0.baseAddress!)
        }, "the magic cookie")
        return cookie.prefix(Int(size))
    }

    deinit {
        output.deallocate()
    }

    /// One packet for exactly one block: `framesPerPacket` frames of interleaved Float32. Nil for
    /// a block of another size, or when the converter makes nothing.
    public func encode(_ block: [Float]) -> Data? {
        guard block.count == framesPerPacket * feed.channels else { return nil }
        return block.withUnsafeBufferPointer { samples -> Data? in
            feed.samples = UnsafeRawPointer(samples.baseAddress)
            feed.frames = framesPerPacket
            defer { feed.samples = nil; feed.frames = 0 }
            var packets: UInt32 = 1
            var description = AudioStreamPacketDescription()
            var list = AudioBufferList(mNumberBuffers: 1,
                                       mBuffers: AudioBuffer(mNumberChannels: UInt32(feed.channels),
                                                             mDataByteSize: UInt32(maxPacketBytes), mData: output))
            let status = AudioConverterFillComplexBuffer(converter.ref, encoderSupply, Unmanaged.passUnretained(feed).toOpaque(),
                                                         &packets, &list, &description)
            guard status == noErr || status == converterNoMoreInput, packets == 1 else { return nil }
            return Data(bytes: output, count: Int(list.mBuffers.mDataByteSize))
        }
    }

    /// A new segment: what the converter holds (a partial packet's input and its lookahead) is dropped,
    /// and the next packet starts with the codec's priming again.
    public func reset() {
        converter.reset()
    }
}

/// The block the input proc hands the converter, once.
private final class EncoderFeed {
    let channels: Int
    var samples: UnsafeRawPointer?
    var frames = 0
    init(channels: Int) { self.channels = channels }
}

private let encoderSupply: AudioConverterComplexInputDataProc = { _, count, data, _, context in
    let feed = Unmanaged<EncoderFeed>.fromOpaque(context!).takeUnretainedValue()
    guard let samples = feed.samples, feed.frames > 0 else {
        count.pointee = 0
        return converterNoMoreInput
    }
    let channels = feed.channels
    let frames = min(Int(count.pointee), feed.frames)
    count.pointee = UInt32(frames)
    data.pointee.mNumberBuffers = 1
    data.pointee.mBuffers.mNumberChannels = UInt32(channels)
    data.pointee.mBuffers.mDataByteSize = UInt32(frames * channels * MemoryLayout<Float>.size)
    data.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: samples)
    feed.samples = samples.advanced(by: frames * channels * MemoryLayout<Float>.size)
    feed.frames -= frames
    return noErr
}
