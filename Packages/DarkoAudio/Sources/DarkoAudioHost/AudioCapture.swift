// DarkoAudio — the Mac's sound from ScreenCaptureKit: a second, audio-only SCStream.
//
// Derived from Sill (https://github.com/Saffsanity/sill @16a7d44): Sources/SillHost/AudioCapture.swift.
// Copyright 2026 Noah Saffer. Licensed under the Apache License, Version 2.0 (see LICENSE and NOTICE).
// Modified by darko-display contributors. Modifications Copyright 2026 darko-display contributors, under
// the same license.

#if os(macOS)
public import ScreenCaptureKit
import CoreAudio
import CoreMedia
import Foundation
import os

/// The Mac's sound from ScreenCaptureKit: a second, audio-only SCStream, so the picture's restarts (a
/// resize, a display switch, a virtual display) never touch the sound, and a failure of the sound ends
/// only the sound. ScreenCaptureKit filters sound per application: the filter is the shared window's app,
/// or every app but the Host's (and any excluded bundle, such as a loopback Viewer) for the desktop,
/// made by the caller (`AudioCaptureFilter`) and never changed on a running stream (another app is
/// another stream). No permission beyond Screen Recording.
///
/// The stream's picture, which ScreenCaptureKit always makes, is 2×2 at one frame a second and thrown away
/// as it comes. The Host's own sound never goes out (`excludesCurrentProcessAudio`). A buffer's samples are
/// Float32 stereo, planar or interleaved as its description says, and become interleaved; its time stamp is
/// on the Host clock, as the picture's frames are. Starting and stopping are bounded (2 s each).
public final class AudioCapture: NSObject, AudioSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public var onPCM: (@Sendable (PCMChunk) -> Void)?
    public var onStopped: (@Sendable (String) -> Void)?

    private let filter: SCContentFilter
    /// The pipeline's queue: the buffers, and the thrown-away picture.
    private let queue: DispatchQueue
    /// The running stream: set and taken by start and stop, and taken by the delegate on ScreenCaptureKit's
    /// queue when the system stops it, so always under `streamLock` (`take`).
    private let streamLock = NSLock()
    private var current: SCStream?
    // On `queue`.
    private var firstLogged = false
    private var clockWarned = false
    private var layoutWarned = false

    public static let startStopTimeout: TimeInterval = 2

    /// `queue`: the pipeline's (`AudioPipeline.queue`).
    public init(filter: SCContentFilter, queue: DispatchQueue) {
        self.filter = filter
        self.queue = queue
    }

    public func start() async throws {
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        config.excludesCurrentProcessAudio = true
        // The picture ScreenCaptureKit makes anyway: as small and as rare as it takes.
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.queueDepth = 3
        config.showsCursor = false
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        streamLock.withLock { current = stream }
        let box = StreamBox(stream)
        do {
            try await Self.bounded("start", after: Self.startStopTimeout, { done in box.stream.startCapture(completionHandler: done) }) {
                // Started after all, once the start was given up on: stopped again, never left running.
                box.stream.stopCapture { _ in }
            }
        } catch {
            _ = take(stream)
            throw error
        }
    }

    public func stop() async {
        guard let stream = take() else { return }
        let box = StreamBox(stream)
        try? await Self.bounded("stop", after: Self.startStopTimeout, { done in box.stream.stopCapture(completionHandler: done) }) {}
        // stopCapture returning does not mean the handler queue has drained.
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in queue.async { c.resume() } }
    }

    /// An SCStream handed to ScreenCaptureKit's completion-handler calls (any thread).
    private final class StreamBox: @unchecked Sendable {
        let stream: SCStream
        init(_ stream: SCStream) { self.stream = stream }
    }

    /// One of SCStream's completion-handler calls, given up on after `seconds` (a failure then); `late`
    /// runs when it succeeds after that.
    private static func bounded(_ what: String, after seconds: TimeInterval,
                                _ call: @escaping @Sendable (@escaping @Sendable ((any Error)?) -> Void) -> Void,
                                late: @escaping @Sendable () -> Void) async throws {
        let once = OSAllocatedUnfairLock(initialState: false)
        let first: @Sendable () -> Bool = { once.withLock { done in if done { return false }; done = true; return true } }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
            call { error in
                if first() {
                    if let error { c.resume(throwing: error) } else { c.resume() }
                } else if error == nil {
                    late()
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
                if first() { c.resume(throwing: AudioSourceFailure(description: "the stream did not \(what) within \(Int(seconds)) s")) }
            }
        }
    }

    // MARK: SCStreamOutput, SCStreamDelegate (on `queue`, and ScreenCaptureKit's own queue)

    public func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }   // the 2×2 picture
        guard buffer.isValid, buffer.dataReadiness == .ready,
              let format = buffer.formatDescription?.audioStreamBasicDescription else { return }
        let frames = buffer.numSamples
        guard frames > 0 else { return }
        guard Self.isStereoFloat32(format) else {
            if !layoutWarned {
                layoutWarned = true
                hostSay("Audio: a buffer in a layout the Host does not read (format \(format.mFormatID), flags \(format.mFormatFlags), \(format.mBitsPerChannel) bits, \(format.mChannelsPerFrame) channels); it is skipped.")
            }
            return
        }
        guard let samples = try? buffer.withAudioBufferList(flags: .audioBufferListAssure16ByteAlignment, body: { list, _ in
            Self.interleaved(list, frames: frames)
        }) else { return }
        // Both on the Host clock (mach uptime), as ScreenCaptureKit stamps its buffers.
        let now = HostClock.now()
        var time = buffer.presentationTimeStamp.seconds
        if !time.isFinite || abs(now - time) > 1 {
            // Not on the Host clock: taken as having just arrived.
            if !clockWarned {
                clockWarned = true
                hostSay(String(format: "Audio: a buffer's time stamp is not on the Host clock (%.3f against %.3f); arrival times are used instead.", time, now))
            }
            time = now - Double(frames) / format.mSampleRate
        }
        if !firstLogged {
            firstLogged = true
            let layout = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0 ? "interleaved" : "non-interleaved"
            hostSay("Audio: first buffer \(frames) frames, \(Int(format.mSampleRate)) Hz, \(format.mChannelsPerFrame) channels, 32-bit float, \(layout), "
                    + "\(Int(((now - time) * 1000).rounded())) ms after its time stamp.")
        }
        onPCM?(PCMChunk(samples: samples, channels: 2, sampleRate: format.mSampleRate, hostTime: time))
    }

    /// The one layout the Host reads, and the one ScreenCaptureKit is configured to deliver: native-endian
    /// 32-bit float, two channels.
    static func isStereoFloat32(_ format: AudioStreamBasicDescription) -> Bool {
        format.mFormatID == kAudioFormatLinearPCM && format.mBitsPerChannel == 32 && format.mChannelsPerFrame == 2
            && format.mFormatFlags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsBigEndian) == kAudioFormatFlagIsFloat
    }

    /// `frames` frames of `list` (a buffer a channel, or one that holds both) as interleaved stereo. Nil when
    /// a buffer is shorter than that.
    static func interleaved(_ list: UnsafeMutableAudioBufferListPointer, frames: Int) -> [Float]? {
        let buffers = list.map { UnsafeBufferPointer<Float>($0) }
        if buffers.count == 1 {
            return buffers[0].count >= 2 * frames ? Array(buffers[0].prefix(2 * frames)) : nil
        }
        guard buffers.count == 2, buffers.allSatisfy({ $0.count >= frames }) else { return nil }
        let left = buffers[0], right = buffers[1]
        return [Float](unsafeUninitializedCapacity: 2 * frames) { out, count in
            for f in 0..<frames {
                out[2 * f] = left[f]
                out[2 * f + 1] = right[f]
            }
            count = 2 * frames
        }
    }

    public func stream(_ stream: SCStream, didStopWithError error: any Error) {
        guard take(stream) != nil else { return }   // a stream already replaced or stopped
        // −3815 the display gone, −3818 the sound failing to start, −3819 to stop, −3821 the system stopping it.
        onStopped?(AudioPipeline.describe(error))
    }

    /// The running stream, taken (nil from then on) if it is `expected` (any, with nil); nil when it is
    /// not, or none runs. Whoever takes it is the one who stops it or reports its end.
    private func take(_ expected: SCStream? = nil) -> SCStream? {
        streamLock.withLock {
            guard let s = current, expected == nil || s === expected else { return nil }
            current = nil
            return s
        }
    }
}
#endif
