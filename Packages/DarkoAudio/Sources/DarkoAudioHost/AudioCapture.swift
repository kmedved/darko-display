// DarkoAudio — the Mac's sound from ScreenCaptureKit: a second, audio-only SCStream.
//
// Derived from Sill (https://github.com/Saffsanity/sill @16a7d44): Sources/SillHost/AudioCapture.swift.
// Copyright 2026 Noah Saffer. Licensed under the Apache License, Version 2.0 (see LICENSE and NOTICE).
// Modifications Copyright 2026 darko-display contributors, under the same license.
//
// Changes from Sill (Apache-2.0 §4(b)):
// - macOS only (`#if os(macOS)`), so the DarkoAudioHost module still builds for iOS.
// - Public API; Swift 6 (Sendable callbacks, `any Error`); lines go to os.Logger instead of print.
// - The |now − PTS| > 1 s fallback reads the Host clock (CMClockGetHostTimeClock), as Sill's does; the
//   result is the chunk's host time, which the pipeline sends as `captureUS` (Host mach µs). Comments
//   say so: no wall-clock time is involved.
// - Stream configuration, 2 s bounded start/stop, the thrown-away 2×2 @ 1 fps picture and the
//   per-buffer layout reading are unchanged.

#if os(macOS)
public import ScreenCaptureKit
import CoreAudio
import CoreMedia
import Foundation

/// The Mac's sound from ScreenCaptureKit: a second, audio-only SCStream, so the picture's restarts (a
/// resize, a display switch, a virtual display) never touch the sound, and a failure of the sound ends
/// only the sound. ScreenCaptureKit filters sound per application: the filter is the shared window's app,
/// or every app but the Host's (and any excluded bundle, such as a loopback Viewer) for the desktop,
/// made by the caller (`AudioCaptureFilter`) and never changed on a running stream (another app is
/// another stream). No permission beyond Screen Recording.
///
/// The stream's picture, which ScreenCaptureKit always makes, is 2×2 at one frame a second and thrown away
/// as it comes. The Host's own sound never goes out (`excludesCurrentProcessAudio`). Each buffer's layout
/// is read from its own description, never assumed (`PCMLayout`), and becomes interleaved stereo; its time
/// stamp is on the Host clock, as the picture's frames are. Starting and stopping are bounded (2 s each).
public final class AudioCapture: NSObject, AudioSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public var onPCM: (@Sendable (PCMChunk) -> Void)?
    public var onStopped: (@Sendable (String) -> Void)?

    public struct Failure: AudioSourceFailure {
        public let description: String
    }

    private let filter: SCContentFilter
    /// The pipeline's queue: the buffers, and the thrown-away picture.
    private let queue: DispatchQueue
    /// The running stream: set and taken by start and stop, and taken by the delegate on ScreenCaptureKit's
    /// queue when the system stops it, so always under `streamLock` (`take`).
    private let streamLock = NSLock()
    private var current: SCStream?
    // On `queue`.
    private var firstLogged = false
    private var tally = AudioBufferTally()
    private var tallyStart: Double?
    private var tallyDone = false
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
        let once = Locked(false)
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
                if first() { c.resume(throwing: Failure(description: "the stream did not \(what) within \(Int(seconds)) s")) }
            }
        }
    }

    // MARK: SCStreamOutput, SCStreamDelegate (on `queue`, and ScreenCaptureKit's own queue)

    public func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }   // the 2×2 picture
        guard CMSampleBufferIsValid(buffer), CMSampleBufferDataIsReady(buffer),
              let description = CMSampleBufferGetFormatDescription(buffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else { return }
        let frames = CMSampleBufferGetNumSamples(buffer)
        guard frames > 0 else { return }
        guard let layout = PCMLayout.from(formatID: asbd.mFormatID, flags: asbd.mFormatFlags,
                                          bitsPerChannel: asbd.mBitsPerChannel, channels: asbd.mChannelsPerFrame) else {
            if !layoutWarned {
                layoutWarned = true
                Self.say("Audio: a buffer in a layout the Host does not read (format \(asbd.mFormatID), flags \(asbd.mFormatFlags), \(asbd.mBitsPerChannel) bits, \(asbd.mChannelsPerFrame) channels); it is skipped.")
            }
            return
        }
        guard let samples = Self.stereo(buffer, frames: frames, layout: layout) else { return }
        let rate = asbd.mSampleRate
        // Both on the Host clock (mach uptime): ScreenCaptureKit's stamps and CMClockGetHostTimeClock.
        let now = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
        var time = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(buffer))
        if !time.isFinite || abs(now - time) > 1 {
            // Not on the Host clock: taken as having just arrived, still on the Host clock.
            if !clockWarned {
                clockWarned = true
                Self.say("Audio: a buffer's time stamp is not on the Host clock (\(Self.fixed3(time)) against \(Self.fixed3(now))); arrival times are used instead.")
            }
            time = now - Double(frames) / rate
        }
        if !firstLogged {
            firstLogged = true
            Self.say("Audio: first buffer \(frames) frames, \(Int(rate)) Hz, \(asbd.mChannelsPerFrame) channels, \(layout), "
                     + "\(Int(((now - time) * 1000).rounded())) ms after its time stamp.")
            tallyStart = time
        }
        if !tallyDone, let start = tallyStart {
            tally.add(frames: frames, sampleRate: rate, hostTime: time, silent: !samples.contains { $0 != 0 })
            if time - start >= 60 {
                tallyDone = true
                Self.say(tally.line)
            }
        }
        onPCM?(PCMChunk(samples: samples, channels: 2, sampleRate: rate, hostTime: time))
    }

    /// The buffer's samples as interleaved stereo Float32, read in place (the block buffer kept alive
    /// while they are read).
    private static func stereo(_ buffer: CMSampleBuffer, frames: Int, layout: PCMLayout) -> [Float]? {
        var needed = 0
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(buffer, bufferListSizeNeededOut: &needed, bufferListOut: nil,
                                                                      bufferListSize: 0, blockBufferAllocator: nil,
                                                                      blockBufferMemoryAllocator: nil, flags: 0,
                                                                      blockBufferOut: nil) == noErr, needed > 0 else { return nil }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: needed, alignment: 16)
        defer { raw.deallocate() }
        let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        var block: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(buffer, bufferListSizeNeededOut: nil, bufferListOut: list,
                                                                      bufferListSize: needed, blockBufferAllocator: nil,
                                                                      blockBufferMemoryAllocator: nil,
                                                                      flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
                                                                      blockBufferOut: &block) == noErr else { return nil }
        return withExtendedLifetime(block) {
            let buffers = UnsafeMutableAudioBufferListPointer(list).map {
                UnsafeRawBufferPointer(start: $0.mData, count: $0.mData == nil ? 0 : Int($0.mDataByteSize))
            }
            return layout.stereo(frames: frames, buffers: buffers)
        }
    }

    public func stream(_ stream: SCStream, didStopWithError error: any Error) {
        guard take(stream) != nil else { return }   // a stream already replaced or stopped
        onStopped?(Self.describe(error))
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

    /// The error's words, with ScreenCaptureKit's code (−3815 the display gone, −3818 the sound failing to
    /// start, −3819 to stop, −3821 the system stopping the stream).
    private static func describe(_ error: any Error) -> String {
        let e = error as NSError
        return "\(e.localizedDescription) (\(e.domain) \(e.code))"
    }

    private static func fixed3(_ x: Double) -> String { String(format: "%.3f", x) }

    private static func say(_ line: String) { hostSay(line) }
}
#endif
