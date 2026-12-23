// DarkoAudio — the Host's sound from its source to the darko stream: source, packetizer, AAC-ELD, epochs.
//
// Derived from Sill (https://github.com/Saffsanity/sill @16a7d44): Sources/SillHost/AudioPipeline.swift.
// Copyright 2026 Noah Saffer. Licensed under the Apache License, Version 2.0 (see LICENSE and NOTICE).
// Modified by darko-display contributors. Modifications Copyright 2026 darko-display contributors, under
// the same license.

public import Foundation
public import DarkoAudioWire
import DarkoAudioCodec
import os

/// A source of the Mac's sound: ScreenCaptureKit's audio-only stream (`AudioCapture`, macOS). It delivers on
/// the pipeline's queue.
public protocol AudioSource: AnyObject, Sendable {
    /// On the pipeline's queue: PCM as delivered, its format, and the host time of its first frame.
    var onPCM: (@Sendable (PCMChunk) -> Void)? { get set }
    /// It ended by itself; why, for the log and the Host's status. Not called by `stop()`.
    var onStopped: (@Sendable (String) -> Void)? { get set }
    func start() async throws
    /// Returns once no chunk is in flight.
    func stop() async
}

/// A source's own failure, in its own words (AudioCapture's timeouts); any other error is the system's
/// and is shown with its domain and code.
public struct AudioSourceFailure: Error, CustomStringConvertible {
    public let description: String
}

let hostLog = Logger(subsystem: "darko.audio", category: "host")

/// One line to os.Logger (subsystem "darko.audio", category "host").
func hostSay(_ line: String) { hostLog.info("\(line, privacy: .public)") }

/// The Mac's sound, from its source to the darko stream: the source, the packetizer and the AAC-ELD
/// encoder on `queue`, the epochs, and what the Host's UI sees of them. It never imports
/// ScreenCaptureKit: the caller's `make` builds the source.
///
/// Main actor: which source is wanted and which runs (`follow`, one transition at a time in a Task, a
/// newer request replacing one not yet begun), and the status. The pipeline's queue: the chunks, the
/// blocks, the encoder, the stamps and the messages, handed to the sink the moment they exist. A failure of
/// the sound never touches the picture: it sets `status.problem`, logs one line and waits for the next
/// `follow`, or for its own retry (`onRetry`).
///
/// Epochs: a new encoder is a new epoch (UInt16, wrapping): another source, a source started again, a new
/// PCM format. Its format message goes out before the epoch's first packet, and the packets' seq counts
/// from 0 in each.
///
/// Silence: while the Mac makes no sound (digital silence, past 0.4 s of it), no packet goes but one a second
/// (`AudioSilenceGate`); each block sent after one held back starts a segment, and sound after a silence
/// starts it a block early. `seq` counts the packets sent, so it never skips.
///
/// Stamps: each packet's `captureUS` is the Host's mach µs of its first decoded sample (the block's host
/// time, which the source took from ScreenCaptureKit's presentation time stamp, or from its arrival on
/// the same clock when that stamp is off by more than a second). The same clock as Glass Act's video.
public final class AudioPipeline: @unchecked Sendable {   // main-actor state, and state confined to `queue`, as marked
    /// Where the sound is made: the source's buffers, the packetizer, the encoder.
    public let queue = DispatchQueue(label: "darko.audio.host", qos: .userInteractive)

    // MARK: Outputs (set from any thread; read on `queue`)

    private struct Outputs {
        var sink: (any AudioPacketSink)?
        var onFormat: (@Sendable (AudioFormatMessage) -> Void)?
        var onLog: (@Sendable (String) -> Void)?
    }
    private let outputs = OSAllocatedUnfairLock(uncheckedState: Outputs())

    /// Where the framed messages go (the darko stream), on `queue`, in order.
    public var sink: (any AudioPacketSink)? {
        get { outputs.withLockUnchecked { $0.sink } }
        set { outputs.withLockUnchecked { $0.sink = newValue } }
    }
    /// The format of an epoch, on `queue`, before that epoch's first packet.
    public var onFormat: (@Sendable (AudioFormatMessage) -> Void)? {
        get { outputs.withLockUnchecked { $0.onFormat } }
        set { outputs.withLockUnchecked { $0.onFormat = newValue } }
    }
    /// Every line the pipeline logs (also sent to os.Logger, subsystem "darko.audio"). Any thread.
    public var onLog: (@Sendable (String) -> Void)? {
        get { outputs.withLockUnchecked { $0.onLog } }
        set { outputs.withLockUnchecked { $0.onLog = newValue } }
    }

    /// What the Host shows of the sound while it is wanted.
    public struct Status: Equatable, Sendable {
        /// "Safari", "Whole Mac".
        public var source: String
        public var kind: AudioSourceKind
        public var capturing: Bool
        /// "couldn’t capture the sound of Safari: …"; nil while all is well.
        public var problem: String?
    }
    /// Nil while no sound is wanted. Main actor.
    @MainActor public private(set) var status: Status? {
        didSet { if status != oldValue { onStatus?(status) } }
    }
    /// Main actor: every change of `status`.
    @MainActor public var onStatus: (@MainActor (Status?) -> Void)?
    /// Main actor: a source that failed to start or ended by itself, while one is still wanted, is due to
    /// be tried again (`AudioSourceRule.retryIn`: 10 s after its start, longer while it keeps failing). The
    /// caller asks for what the sound should be of by then (`follow`). Unset: no retry.
    @MainActor public var onRetry: (@MainActor () -> Void)?

    /// The status of the source there is (running, starting, failed or ended), whatever is wanted:
    /// `status` shows it while a source is wanted. Main actor.
    private var sourceStatus: Status?
    /// The newest source asked for. Main actor.
    private var wanted = AudioKey.none

    /// What `make` gives: a source, and the line that says what it captures, logged as it starts; or why
    /// there is none.
    public enum Made: Sendable {
        case source(any AudioSource, line: String)
        case failed(String)
    }

    // Main actor.
    private var current: AudioKey = .none
    private var phase = AudioSourceRule.Phase.idle
    private var lastStartAt: Double = -.infinity
    private var source: (any AudioSource)?
    private var generation = 0
    private struct Request {
        let key: AudioKey
        let reason: String
        let make: @MainActor (AudioKey) async -> Made
    }
    private var requested: Request?
    private var worker: Task<Void, Never>?
    /// The retry that is due (`scheduleRetry`); every `follow` cancels it.
    private var retryTask: Task<Void, Never>?
    /// The tries in a row of the current source that failed to start or ended by itself.
    private var failures = 0
    /// AAC-ELD could not be made: no sound this run, and every source shows why.
    private var encoderGone: String?

    /// What one encoder makes its packets with (on `queue`).
    private final class Epoch {
        let number: UInt16
        let encoder: AudioEncoder
        var packetizer: AudioPacketizer
        var gate: AudioSilenceGate
        /// The next packet's number.
        var seq: UInt32 = 0
        /// A block failed to encode: what the converter holds is unknown, so the next packet starts clean.
        var encoderStale = false

        /// For `chunk`'s format; the packet size from this first chunk.
        init(number: UInt16, for chunk: PCMChunk) throws {
            self.number = number
            encoder = try AudioEncoder(framesPerPacket: AudioPacketizer.packetSize(firstChunkFrames: chunk.frames))
            packetizer = AudioPacketizer(framesPerPacket: encoder.framesPerPacket, priming: encoder.priming,
                                         channels: chunk.channels, sampleRate: chunk.sampleRate)
            gate = AudioSilenceGate(framesPerPacket: encoder.framesPerPacket, sampleRate: chunk.sampleRate)
        }
    }

    // On `queue`.
    private var live = 0                 // the generation whose chunks count
    private var info = (kind: AudioSourceKind.desktop, label: "")
    private var epoch: Epoch?
    private var lastEpoch: UInt16 = 0
    private var encoderUnavailable = false
    private var formatRefused = false
    private var sinkFailed = false

    public init() {}

    // MARK: The encoder, ready before the first chunk

    /// Call at Host launch (and when audio is turned on): AudioToolbox's AAC-ELD codec is loaded now, in
    /// the background, off `queue`. The first encoder of a process pays for the load (13 to 53 ms; 1.9 to
    /// 3.3 s on a loaded Mac, the chunks waiting behind it, so the session's first second came as a burst
    /// of late packets); every later one takes about a millisecond. Any thread; runs once a process.
    public func prepare() {
        DispatchQueue.global(qos: .userInitiated).async { _ = Self.codecLoaded }
    }
    private static let codecLoaded: Bool = (try? AudioEncoder(framesPerPacket: 480)) != nil

    // MARK: The source (main actor)

    /// The sound should be of `key` (`.none`: no sound, `reason` saying why for the log's "Audio stopped"
    /// line: "the session ended", "the screen is locked", "audio is off"). Returns at once; the work runs
    /// in a Task, and a newer call replaces one not yet begun. The same source running is kept; one that
    /// ended by itself or failed is started again at most every 10 s (`AudioSourceRule`), and if no call
    /// comes, `onRetry` asks for it again; anything else stops what runs and starts the wanted one, with a
    /// new epoch. `make` builds the source when one is to start.
    @MainActor
    public func follow(_ key: AudioKey, reason: String = "", make: @escaping @MainActor (AudioKey) async -> Made) {
        retryTask?.cancel()   // armed again once this call is decided (`run`), if the source is still down
        retryTask = nil
        requested = Request(key: key, reason: reason, make: make)
        wanted = key
        if key == .none { status = nil }
        if worker == nil { worker = Task { @MainActor in await self.run() } }
    }

    /// Waits until every request made so far has been carried out (for tests).
    @MainActor
    public func settle() async {
        while let w = worker { await w.value }
    }

    @MainActor
    private func run() async {
        while let r = requested {
            requested = nil
            switch AudioSourceRule.decide(current: current, phase: phase, lastStartAt: lastStartAt, wanted: r.key,
                                          now: HostClock.now()) {
            case .keep:
                if r.key != .none { status = sourceStatus }
                continue
            case .stop:
                if phase == .starting || phase == .running { log("Audio stopped: \(r.reason).") }
                await stopSource()
                current = .none
                phase = .idle
                setSourceStatus(nil)
            case .start:
                await stopSource()
                await startSource(r.key, make: r.make)
            }
        }
        worker = nil
        scheduleRetry()
    }

    @MainActor
    private func setSourceStatus(_ s: Status?) {
        sourceStatus = s
        if wanted != .none { status = s }
    }

    private static func status(_ key: AudioKey, capturing: Bool = false, problem: String?) -> Status {
        Status(source: shown(key), kind: kind(key), capturing: capturing, problem: problem)
    }

    /// The epoch ends, and a late chunk of the source there was no longer counts.
    @MainActor
    private func startGeneration() {
        generation += 1
        queue.async { [generation] in
            self.live = generation
            self.epoch = nil
        }
    }

    /// The source goes, and its chunks with it.
    @MainActor
    private func stopSource() async {
        startGeneration()
        guard let s = source else { return }
        source = nil
        await s.stop()
    }

    @MainActor
    private func startSource(_ key: AudioKey, make: @MainActor (AudioKey) async -> Made) async {
        if key == current, phase == .ended {
            log("Audio: trying \(Self.soundOf(key)) again.")
        } else {
            failures = 0   // another source, or one that was stopped: a run of failures of its own
        }
        current = key
        phase = .starting
        lastStartAt = HostClock.now()
        setSourceStatus(Self.status(key, problem: encoderGone))
        startGeneration()
        let g = generation
        let made = await make(key)
        guard case .source(let s, let line) = made else {
            if case .failed(let why) = made { failed(key, why) }
            return
        }
        queue.async {
            self.info = (Self.kind(key), Self.label(key))
            self.formatRefused = false
        }
        s.onPCM = { [weak self] chunk in self?.took(chunk, generation: g) }
        s.onStopped = { [weak self] why in Task { @MainActor in self?.ended(generation: g, why: why) } }
        source = s
        log(line)
        do {
            try await s.start()
        } catch {
            guard g == generation else { return }
            failed(key, Self.describe(error))
            await stopSource()
            return
        }
        guard g == generation else { return }   // it ended by itself meanwhile (`ended` has said so)
        phase = .running
        guard encoderGone == nil else { return }
        setSourceStatus(Self.status(key, capturing: true, problem: nil))
    }

    /// A source that could not start: one line, the problem shown, and the key kept (`.ended`).
    @MainActor
    private func failed(_ key: AudioKey, _ why: String) {
        phase = .ended
        failures = AudioSourceRule.failures(after: failures, ranFor: nil)
        log("Audio: could not capture \(Self.soundOf(key)): \(why). The picture is unaffected.")
        setSourceStatus(Self.status(key, problem: "couldn’t capture \(Self.soundOf(key)): \(why)"))
    }

    /// The source ended by itself (the permission revoked, the system stopping the stream, the display its
    /// filter is built on gone: -3815).
    @MainActor
    private func ended(generation g: Int, why: String) {
        guard g == generation, phase == .running || phase == .starting else { return }
        phase = .ended
        failures = AudioSourceRule.failures(after: failures, ranFor: HostClock.now() - lastStartAt)
        source = nil
        log("Audio capture ended: \(why). The picture is unaffected.")
        setSourceStatus(Self.status(current, problem: "couldn’t capture \(Self.soundOf(current)): \(why)"))
        startGeneration()
        if worker == nil { scheduleRetry() }
    }

    @MainActor
    private func scheduleRetry() {
        retryTask?.cancel()
        retryTask = nil
        guard onRetry != nil,
              let delay = AudioSourceRule.retryIn(phase: phase, wanted: wanted, lastStartAt: lastStartAt, failures: failures,
                                                  now: HostClock.now()) else { return }
        let key = wanted
        retryTask = Task { @MainActor [weak self] in
            // A little past the wait, so the rule's `retryInterval` has passed when it is decided (`run`).
            if delay > 0 { try? await Task.sleep(for: .seconds(delay + 0.05)) }
            guard !Task.isCancelled, let self, self.phase == .ended, self.wanted == key else { return }
            self.retryTask = nil
            self.onRetry?()
        }
    }

    /// An error in one line: its own words for a source's failures, else the system's with its domain and
    /// code (ScreenCaptureKit's −3801 for a missing permission, −3818 for sound that failed to start).
    public static func describe(_ error: any Error) -> String {
        if let e = error as? AudioSourceFailure { return e.description }
        let e = error as NSError
        return "\(e.localizedDescription) (\(e.domain) \(e.code))"
    }

    /// The Host's status: "Safari", "Whole Mac".
    public static func shown(_ key: AudioKey) -> String {
        switch key {
        case .app(_, _, let name): return name
        case .desktop: return "Whole Mac"
        case .none: return ""
        }
    }

    /// In a sentence: "the sound of Safari", "the sound of the whole Mac".
    private static func soundOf(_ key: AudioKey) -> String {
        switch key {
        case .app(_, _, let name): return "the sound of \(name)"
        case .desktop: return "the sound of the whole Mac"
        case .none: return "no sound"
        }
    }

    private static func kind(_ key: AudioKey) -> AudioSourceKind {
        if case .app = key { return .app }
        return .desktop
    }

    private static func label(_ key: AudioKey) -> String {
        if case .app(_, _, let name) = key { return name }
        return ""
    }

    private func log(_ line: String) {
        hostSay(line)
        onLog?(line)
    }

    // MARK: The sound (on `queue`)

    /// A chunk from the source of generation `g`: into the packetizer, each block it completes through the
    /// silence gate and the encoder, each packet stamped with `captureUS` and handed on. The first chunk of a
    /// source, or of a new format, makes the epoch's encoder and its format message.
    private func took(_ chunk: PCMChunk, generation g: Int) {
        guard g == live, !encoderUnavailable else { return }
        if epoch?.packetizer.takes(chunk) != true {
            guard newEpoch(for: chunk) else { return }
        }
        guard let epoch else { return }
        for block in epoch.packetizer.push(chunk) {
            // Nothing for a silent block, the block, or a resume's pre-roll and then the block.
            for b in epoch.gate.admit(block) {
                let segmentStart = b.segmentStart || epoch.encoderStale
                if segmentStart { epoch.encoder.reset() }
                guard let packet = epoch.encoder.encode(b.samples) else {
                    epoch.encoderStale = true
                    continue
                }
                epoch.encoderStale = false
                emit(.packets(AudioPacketsMessage(epoch: epoch.number, seq: epoch.seq, segmentStart: segmentStart,
                                                  captureUS: HostClock.microseconds(fromSeconds: b.hostTime), packets: [packet])))
                epoch.seq &+= 1
            }
        }
    }

    /// A new epoch for `chunk`'s format, and its format message. False when there is no sound to make.
    private func newEpoch(for chunk: PCMChunk) -> Bool {
        guard chunk.sampleRate == AudioEncoder.sampleRate, chunk.channels == AudioEncoder.channels else {
            if !formatRefused {
                formatRefused = true
                let why = "the capture delivered \(Int(chunk.sampleRate)) Hz with \(chunk.channels) channel\(chunk.channels == 1 ? "" : "s"), and the Host encodes 48 kHz stereo only"
                log("Audio: \(why).")
                Task { @MainActor in self.showProblem("couldn’t use the sound: \(why)") }
            }
            return false
        }
        let epoch: Epoch
        do {
            epoch = try Epoch(number: lastEpoch &+ 1, for: chunk)
        } catch {
            encoderUnavailable = true
            log("Audio encoder: AAC-ELD unavailable: \(error)")
            let problem = "couldn’t encode the sound: AAC-ELD is unavailable (\(error))"
            Task { @MainActor in
                self.encoderGone = problem
                self.showProblem(problem)
            }
            return false
        }
        self.epoch = epoch
        lastEpoch = epoch.number
        let enc = epoch.encoder
        let format = AudioFormatMessage(epoch: epoch.number, codec: .aacELD, sampleRate: UInt32(AudioEncoder.sampleRate),
                                        channels: UInt8(AudioEncoder.channels), framesPerPacket: UInt16(enc.framesPerPacket),
                                        primingFrames: UInt16(enc.priming), bitrate: UInt32(clamping: enc.bitrate),
                                        source: info.kind, cookie: enc.cookie, label: info.label)
        let ms = (Double(enc.framesPerPacket) / AudioEncoder.sampleRate * 10_000).rounded() / 10
        log("Audio encoder: AAC-ELD 48 kHz stereo, \(enc.framesPerPacket) frames a packet (\(ms) ms), \(enc.bitrate / 1000) kbps, codec delay \(enc.priming) frames, epoch \(epoch.number).")
        emit(.format(format))
        return true
    }

    /// On `queue`: framed to the sink, a format to `onFormat` first.
    private func emit(_ message: AudioStreamMessage) {
        let o = outputs.withLockUnchecked { $0 }
        if case .format(let f) = message { o.onFormat?(f) }
        guard let sink = o.sink else { return }
        do {
            try sink.send(message)
        } catch {
            if !sinkFailed {
                sinkFailed = true
                log("Audio: a message could not be framed (\(error)); it was not sent.")
            }
        }
    }

    @MainActor
    private func showProblem(_ problem: String) {
        guard var s = sourceStatus else { return }
        s.capturing = false
        s.problem = problem
        setSourceStatus(s)
    }
}
