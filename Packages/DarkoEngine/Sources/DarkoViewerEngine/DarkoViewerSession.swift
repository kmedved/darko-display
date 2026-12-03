// DarkoEngine — the Viewer side of darko-display's extensions (engine blueprint §3, §4, §6): the fidelity mode and
// the Mac's sound for DarkoViewer (Mac) and DarkoDisplay (iOS), attached to a Glass Act ViewerController before
// it starts.

public import Foundation
public import Observation
public import GlassActCore
public import GlassActSession
public import DarkoCore
import DarkoAudioWire
import DarkoAudioPlayout
import os

/// One Viewer's darko-display controls and state, across its connections (attach per dial, detach at its end).
///
/// **Negotiation.** On every HELLO (`ViewerEngine.onHello`, on the apply queue, before the engine answers) the
/// session reads the Host's caps. A darko Host (`DarkoWire.capsBit`) gets `EXT_HELLO`, the current `FIDELITY_SET`
/// and `AUDIO_SET` right there, so they reach it ahead of `HELLO_OK` on the ordered control stream and the mode is
/// in force before the first encode tick. A stock Glass Act Host gets nothing of ours: the session applies
/// `StockHostFallbackPolicy` instead (QUALITY prefs at the handshake, the picture hidden until the first lossless
/// keyframe in Strict Lossless, and `needsReconnectForStockFallback` when a switch needs other video decoders).
///
/// **Sound.** The darko stream's bytes leave the apply queue at once for the session's audio queue, where an
/// `AudioStreamDeframer` turns them into `AUDIO_FORMAT` / `AUDIO_PACKETS` for the output (`AudioOutput`); presented
/// pictures go to it for lip sync.
///
/// Main actor; observable for SwiftUI. The engine hooks run on the controller's queue and hop here.
@MainActor
@Observable
public final class DarkoViewerSession {
    // MARK: Settings

    /// The fidelity mode. Changed live: `FIDELITY_SET` at once on a darko Host; on a stock Host, the fallback
    /// (and `needsReconnectForStockFallback` when it needs another dial).
    public var fidelityMode: FidelityMode {
        get { mode }
        set {
            guard newValue != mode else { return }
            mode = newValue
            fidelityChanged()
        }
    }

    /// Compressed mode's parameters (sent with `.compressed` only).
    public var compressedParams: CompressedParams {
        get { params }
        set {
            guard newValue != params else { return }
            params = newValue
            fidelityChanged()
        }
    }

    /// Hear the Mac (`AUDIO_SET` to the Host).
    public var audioEnabled: Bool {
        get { audioOn }
        set {
            guard newValue != audioOn else { return }
            audioOn = newValue
            audioChanged()
        }
    }

    /// What to hear: what's shared, or the whole Mac.
    public var audioSource: AudioRequestSource {
        get { source }
        set {
            guard newValue != source else { return }
            source = newValue
            audioChanged()
        }
    }

    /// Mute here only, at once (the Host keeps sending, so unmuting is quick).
    public var audioMuted: Bool {
        get { muted }
        set {
            guard newValue != muted else { return }
            muted = newValue
            playback?.setMuted(newValue)
        }
    }

    /// This device decodes AV1 (Compressed's stock fallback prefers it).
    public var av1Available: Bool

    private var mode: FidelityMode
    private var params: CompressedParams
    private var audioOn: Bool
    private var source: AudioRequestSource
    private var muted = false

    // MARK: State

    /// A connection is attached.
    public private(set) var isAttached = false
    /// The Host's HELLO came this connection.
    public private(set) var hostCapsKnown = false
    /// The Host advertises `DarkoWire.capsBit` (false until its HELLO, and for a stock Glass Act Host).
    public private(set) var hostSupportsDarko = false
    /// What the last connection's Host was (nil before any): for the next dial's decoders.
    public private(set) var lastHostSupportsDarko: Bool?
    /// The Host's `EXT_HELLO`.
    public private(set) var hostExtHello: DarkoExtHello?
    /// The Host's last `FIDELITY_STATE`.
    public private(set) var fidelityState: FidelityState?
    /// The Host's last `AUDIO_STATE`.
    public private(set) var audioState: DarkoAudioState?
    /// The stock-host fallback for the current mode (nil on a darko Host, or before the HELLO).
    public private(set) var stockFallback: StockHostFallback?
    /// On a stock Host, the current mode needs other video decoders than this dial's: reconnect to apply it.
    public private(set) var needsReconnectForStockFallback = false
    /// A lossless keyframe applied since the last HELLO.
    public private(set) var keyframeAppliedSinceHello = false

    /// Strict Lossless the Host doesn't enforce (a stock Glass Act Host): the badge says "best effort".
    public var isBestEffortStrictLossless: Bool {
        mode == .strictLossless && hostCapsKnown && !hostSupportsDarko
    }

    /// Hide the picture: a stock Host dialed in Strict Lossless may paint its q90 first paint, so nothing shows
    /// until the first lossless keyframe has applied. Not after a live switch to Strict: that picture is already
    /// on screen (and the switch needs a reconnect, `needsReconnectForStockFallback`).
    public var shouldHidePictureUntilExactKeyframe: Bool {
        isBestEffortStrictLossless && dialedMode == .strictLossless && !keyframeAppliedSinceHello
    }

    /// Main actor: every `FIDELITY_STATE` / `AUDIO_STATE` from the Host, as it arrives.
    @ObservationIgnored public var onFidelityStateChange: ((FidelityState) -> Void)?
    @ObservationIgnored public var onAudioStateChange: ((DarkoAudioState) -> Void)?
    /// Every line the session logs (also to os.Logger, subsystem "darko.engine"). Main actor.
    @ObservationIgnored public var onLog: ((String) -> Void)?

    // MARK: Wiring

    /// What the controller's queue reads (in `onHello`) and the main actor writes.
    private struct Shared: Sendable {
        var generation: UInt64 = 0
        var set = DarkoFidelitySet(mode: .hybridAuto)
        var mode = FidelityMode.hybridAuto
        var audio = DarkoAudioSet(enabled: false)
        var av1Available = false
        var hostCapsKnown = false
        var darko = false
        var keyframesAtHello = 0
        var keyframePollArmed = false
        var sentSet: DarkoFidelitySet?
        var sentAudio: DarkoAudioSet?
        var extensionsSent = 0
    }
    private nonisolated let shared = OSAllocatedUnfairLock(initialState: Shared())

    /// The darko stream's bytes, deframed on `audioQueue`.
    private nonisolated let audioQueue = DispatchQueue(label: "darko.viewer.audio-stream", qos: .userInteractive)
    private nonisolated let pump = StreamPump()

    @ObservationIgnored private var engine: ViewerEngine?
    @ObservationIgnored private var engineQueue: DispatchQueue?
    @ObservationIgnored private weak var controller: ViewerController?
    @ObservationIgnored private var playback: (any DarkoAudioPlayback)?
    @ObservationIgnored private let makePlayback: @MainActor () -> any DarkoAudioPlayback
    /// The mode and video offer the attached connection was dialed with.
    private var dialedMode = FidelityMode.hybridAuto
    @ObservationIgnored private var dialedOffersVideo = true
    @ObservationIgnored private var nextDialOffersVideo: Bool?
    private static let log = Logger(subsystem: "darko.engine", category: "viewer")

    /// `playback`: the sound's output (default: a new `AudioOutput` at the first attach).
    public init(fidelityMode: FidelityMode = .default, compressedParams: CompressedParams = .automatic,
                audioEnabled: Bool = true, audioSource: AudioRequestSource = .followSharedContent,
                av1Available: Bool = false, playback: (any DarkoAudioPlayback)? = nil) {
        mode = fidelityMode
        params = compressedParams
        audioOn = audioEnabled
        source = audioSource
        self.av1Available = av1Available
        self.playback = playback
        makePlayback = { AudioOutput() }
        let set = Self.fidelitySet(mode: fidelityMode, params: compressedParams)
        let audio = DarkoAudioSet(enabled: audioEnabled, source: audioSource)
        shared.withLock { s in
            s.set = set
            s.mode = fidelityMode
            s.audio = audio
            s.av1Available = av1Available
        }
    }

    /// The `FIDELITY_SET` for a mode: the Compressed parameters travel with `.compressed` only.
    public nonisolated static func fidelitySet(mode: FidelityMode, params: CompressedParams) -> DarkoFidelitySet {
        DarkoFidelitySet(mode: mode, params: mode == .compressed ? params : .automatic)
    }

    /// Decoders that offer no video: the Host then sends lossless tiles only.
    public nonisolated static let noVideoDecoders = ViewerVideoDecoders(caps: 0) { _ in nil }

    /// The decoders for the next dial: `base`, except Strict Lossless against a known stock Host, which gets none
    /// (a stock Host can't be told not to send video). `knownStockHost`: nil = what the last connection found.
    public func videoDecoders(base: ViewerVideoDecoders, knownStockHost: Bool? = nil) -> ViewerVideoDecoders {
        let stock = knownStockHost ?? (lastHostSupportsDarko == false)
        let offersVideo = !stock || StockHostFallbackPolicy.fallback(for: mode, av1Available: av1Available).offersVideo
        nextDialOffersVideo = offersVideo && base.caps != 0
        return offersVideo ? base : Self.noVideoDecoders
    }

    // MARK: - Attach

    /// Attaches to a dial's controller, before `controller.start()`: the engine's `onHello` / `onDarkoExtension`
    /// (installed on `controller.queue`), the session's darko stream, and the presented pictures.
    public func attach(to controller: ViewerController, away: Bool = false) {
        let generation = begin(engine: controller.engine, queue: controller.queue, away: away)
        self.controller = controller
        controller.onPicturePresented = { [weak self] captures, presented in
            self?.picturePresented(captureTimestampsUS: captures, presentedUS: presented)
        }
        let session = controller.session
        controller.queue.async { [weak self] in
            guard let self else { return }
            session.onDarkoStream = { [weak self] data, arrivalUS in
                self?.streamBytes(data, arrivalUS: arrivalUS, generation: generation)
            }
            session.onDarkoStreamReset = { [weak self] in self?.streamReset(generation: generation) }
        }
    }

    /// Attaches to an engine confined to `queue` (headless viewers and tests). The darko stream's bytes then come
    /// through `receiveDarkoStream` and `darkoStreamDidReset`; pictures through `picturePresented`.
    public func attach(engine: ViewerEngine, queue: DispatchQueue, away: Bool = false) {
        _ = begin(engine: engine, queue: queue, away: away)
    }

    private func begin(engine: ViewerEngine, queue: DispatchQueue, away: Bool) -> UInt64 {
        detach()
        let generation = shared.withLock { s -> UInt64 in
            s.generation &+= 1
            s.hostCapsKnown = false
            s.darko = false
            s.keyframesAtHello = 0
            s.keyframePollArmed = false
            s.sentSet = nil
            s.sentAudio = nil
            return s.generation
        }
        self.engine = engine
        engineQueue = queue
        isAttached = true
        dialedMode = mode
        dialedOffersVideo = nextDialOffersVideo ?? true
        nextDialOffersVideo = nil
        resetConnectionState()
        let output = playback ?? makePlayback()
        playback = output
        let pump = pump
        audioQueue.async { pump.begin(generation: generation, playback: output) }
        output.sessionStarted(away: away)
        output.setMuted(muted)
        queue.async { [weak self, weak engine] in
            guard let self, let engine else { return }
            engine.onHello = { [weak self, weak engine] caps in
                guard let self, let engine else { return }
                self.hostSaidHello(caps: caps, engine: engine, queue: queue, generation: generation)
            }
            engine.onDarkoExtension = { [weak self] sub, body in
                self?.hostSent(sub: sub, body: body, generation: generation)
            }
        }
        return generation
    }

    /// Ends the attached connection's hooks and sound. Settings and `lastHostSupportsDarko` are kept.
    public func detach() {
        guard isAttached else { return }
        isAttached = false
        let generation = shared.withLock { s -> UInt64 in
            s.generation &+= 1
            s.hostCapsKnown = false
            s.darko = false
            s.keyframePollArmed = false
            return s.generation
        }
        if let controller {
            controller.onPicturePresented = nil
            let session = controller.session
            controller.queue.async {
                session.onDarkoStream = nil
                session.onDarkoStreamReset = nil
            }
        }
        if let engine, let engineQueue {
            engineQueue.async { [weak engine] in
                engine?.onHello = nil
                engine?.onDarkoExtension = nil
            }
        }
        let pump = pump
        audioQueue.async { pump.end(generation: generation) }
        playback?.sessionEnded()
        engine = nil
        engineQueue = nil
        controller = nil
        resetConnectionState()
    }

    private func resetConnectionState() {
        hostCapsKnown = false
        hostSupportsDarko = false
        hostExtHello = nil
        fidelityState = nil
        audioState = nil
        stockFallback = nil
        needsReconnectForStockFallback = false
        keyframeAppliedSinceHello = false
    }

    /// The scene (iOS) or window went to the background or came back: the sound pauses there (iOS has no
    /// background audio in M1).
    public func setSceneActive(_ active: Bool) {
        playback?.setSceneForeground(active)
    }

    /// The sound's output (for its refresh, round trip and away settings).
    public var audioPlayback: (any DarkoAudioPlayback)? { playback }

    /// `DARKO_EXT` messages this session sent (all connections).
    public var extensionsSent: Int { shared.withLock { $0.extensionsSent } }

    // MARK: - Live changes (main)

    private func fidelityChanged() {
        let set = Self.fidelitySet(mode: mode, params: params)
        let current = mode
        let send = shared.withLock { s -> Bool in
            s.set = set
            s.mode = current
            guard s.darko, s.sentSet != set else { return false }
            s.sentSet = set
            return true
        }
        if send { sendToHost(.fidelitySet(set)) }
        if hostCapsKnown, !hostSupportsDarko { updateStockFallback() }
    }

    private func audioChanged() {
        let audio = DarkoAudioSet(enabled: audioOn, source: source)
        let send = shared.withLock { s -> Bool in
            s.audio = audio
            guard s.darko, s.sentAudio != audio else { return false }
            s.sentAudio = audio
            return true
        }
        if send { sendToHost(.audioSet(audio)) }
    }

    private func sendToHost(_ message: DarkoExtMessage) {
        guard let engine, let engineQueue else { return }
        let generation = shared.withLock { $0.generation }
        let shared = shared
        engineQueue.async { [weak engine] in
            guard let engine, shared.withLock({ $0.generation == generation && $0.darko }) else { return }
            engine.sendDarkoExtension(sub: message.sub, body: message.encodePayload())
            shared.withLock { $0.extensionsSent += 1 }
        }
    }

    private func updateStockFallback() {
        let want = StockHostFallbackPolicy.fallback(for: mode, av1Available: av1Available)
        let dialed = StockHostFallbackPolicy.fallback(for: dialedMode, av1Available: av1Available)
        stockFallback = want
        needsReconnectForStockFallback = want.offersVideo != dialedOffersVideo || want.prefersAV1 != dialed.prefersAV1
    }

    // MARK: - Engine queue

    /// Every HELLO, on the engine's queue, before the engine answers it.
    private nonisolated func hostSaidHello(caps: UInt32, engine: ViewerEngine, queue: DispatchQueue,
                                           generation: UInt64) {
        let darko = DarkoWire.hostSupportsExtensions(caps: caps)
        let keyframes = engine.stats.keyframesApplied
        let plan = shared.withLock { s -> (messages: [DarkoExtMessage], mode: FidelityMode, poll: Bool)? in
            guard s.generation == generation else { return nil }
            s.hostCapsKnown = true
            s.darko = darko
            s.keyframesAtHello = keyframes
            let poll = !s.keyframePollArmed
            s.keyframePollArmed = true
            guard darko else {
                s.sentSet = nil
                s.sentAudio = nil
                return ([], s.mode, poll)
            }
            s.sentSet = s.set
            s.sentAudio = s.audio
            s.extensionsSent += 3
            return ([.extHello(DarkoExtHello()), .fidelitySet(s.set), .audioSet(s.audio)], s.mode, poll)
        }
        guard let plan else { return }
        // Ahead of HELLO_OK: the engine sends it right after this returns.
        for message in plan.messages { engine.sendDarkoExtension(sub: message.sub, body: message.encodePayload()) }
        // QUALITY at the handshake (`initialQualityPolicy` goes out with the session's start): Strict on a stock
        // Host asks for sharpness, Compressed anywhere for smooth motion.
        if plan.mode == .compressed || (!darko && plan.mode == .strictLossless) {
            let fb = StockHostFallbackPolicy.fallback(for: plan.mode)
            engine.initialQualityPolicy = (Int(fb.qualityFloor),
                                           fb.motionPreference == StockHostFallback.MotionPreference.preferSharpness,
                                           fb.motionPreference == StockHostFallback.MotionPreference.preferSmoothMotion)
        }
        onMain { $0.hostHello(darko: darko, generation: generation) }
        if plan.poll { pollKeyframes(engine: engine, queue: queue, generation: generation) }
    }

    /// Until a lossless keyframe has applied since the HELLO (engine queue, every 25 ms).
    private nonisolated func pollKeyframes(engine: ViewerEngine, queue: DispatchQueue, generation: UInt64) {
        let applied = engine.stats.keyframesApplied
        let state = shared.withLock { s -> Bool? in
            guard s.generation == generation else { s.keyframePollArmed = false; return nil }
            if applied > s.keyframesAtHello {
                s.keyframePollArmed = false
                return true
            }
            return false
        }
        guard let state else { return }
        if state {
            onMain { $0.keyframeApplied(generation: generation) }
            return
        }
        queue.asyncAfter(deadline: .now() + 0.025) { [weak self, weak engine] in
            guard let self, let engine else { return }
            self.pollKeyframes(engine: engine, queue: queue, generation: generation)
        }
    }

    /// `DARKO_EXT` from the Host (engine queue).
    private nonisolated func hostSent(sub: UInt8, body: [UInt8], generation: UInt64) {
        guard let message = DarkoExtMessage.decode(sub: sub, payload: body[...]) else {
            onMain { $0.say("darko: malformed DARKO_EXT sub \(sub) (\(body.count) B) dropped") }
            return
        }
        onMain { $0.hostMessage(message, generation: generation) }
    }

    private nonisolated func onMain(_ body: @escaping @MainActor @Sendable (DarkoViewerSession) -> Void) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                body(self)
            }
        }
    }

    // MARK: - Main

    private var generation: UInt64 { shared.withLock { $0.generation } }

    private func hostHello(darko: Bool, generation: UInt64) {
        guard isAttached, generation == self.generation else { return }
        hostCapsKnown = true
        hostSupportsDarko = darko
        lastHostSupportsDarko = darko
        keyframeAppliedSinceHello = false
        if darko {
            stockFallback = nil
            needsReconnectForStockFallback = false
        } else {
            updateStockFallback()
            say("darko: stock Glass Act Host — \(mode.title) is best effort")
        }
    }

    private func keyframeApplied(generation: UInt64) {
        guard isAttached, generation == self.generation else { return }
        keyframeAppliedSinceHello = true
    }

    private func hostMessage(_ message: DarkoExtMessage, generation: UInt64) {
        guard isAttached, generation == self.generation else { return }
        switch message {
        case .extHello(let hello):
            hostExtHello = hello
        case .fidelityState(let state):
            fidelityState = state
            onFidelityStateChange?(state)
        case .audioState(let state):
            audioState = state
            onAudioStateChange?(state)
        case .fidelitySet, .audioSet, .unknown:
            break   // Viewer → Host messages, or a newer Host's
        }
    }

    private func say(_ line: String) {
        Self.log.info("\(line, privacy: .public)")
        onLog?(line)
    }

    // MARK: - Pictures and sound

    /// A picture flipped (main; `ViewerController.onPicturePresented` when attached to a controller).
    public func picturePresented(captureTimestampsUS: [UInt64], presentedUS: UInt64) {
        playback?.picturePresented(captureTimestampsUS: captureTimestampsUS, presentedUS: presentedUS)
    }

    /// Bytes of the darko stream with their arrival time (Viewer mach µs), for a session attached with
    /// `attach(engine:queue:)`. Any thread; the work moves to the audio queue at once.
    public nonisolated func receiveDarkoStream(_ data: Data, arrivalUS: UInt64) {
        streamBytes(data, arrivalUS: arrivalUS, generation: shared.withLock { $0.generation })
    }

    /// The darko stream ended mid-session (a partial message is garbage). Any thread.
    public nonisolated func darkoStreamDidReset() {
        streamReset(generation: shared.withLock { $0.generation })
    }

    /// What the audio queue made of the darko stream. Blocks briefly on the audio queue; not for a hot path.
    public nonisolated var streamCounters: StreamCounters {
        let pump = pump
        return audioQueue.sync { pump.counters }
    }

    private nonisolated func streamBytes(_ data: Data, arrivalUS: UInt64, generation: UInt64) {
        let pump = pump
        audioQueue.async { pump.feed(data, arrivalUS: arrivalUS, generation: generation) }
    }

    private nonisolated func streamReset(generation: UInt64) {
        let pump = pump
        audioQueue.async { pump.reset(generation: generation) }
    }

    /// The darko stream, as the audio queue saw it.
    public struct StreamCounters: Equatable, Sendable {
        public var bytes = 0
        public var formats = 0
        public var packets = 0
        public var skippedUnknown = 0
        public var resets = 0
        /// Streams that broke the framing (a peer bug); the rest of that stream is dropped until it resets.
        public var malformed = 0
    }
}

/// The darko stream's deframer and the output it feeds. Confined to the session's audio queue.
private final class StreamPump: @unchecked Sendable {
    private var generation: UInt64 = 0
    private var deframer = AudioStreamDeframer()
    private var playback: (any DarkoAudioPlayback)?
    private var malformedSeen = false
    var counters = DarkoViewerSession.StreamCounters()

    func begin(generation: UInt64, playback: any DarkoAudioPlayback) {
        self.generation = generation
        self.playback = playback
        deframer = AudioStreamDeframer()
        malformedSeen = false
    }

    func end(generation: UInt64) {
        self.generation = generation
        playback = nil
        deframer = AudioStreamDeframer()
    }

    func reset(generation: UInt64) {
        guard generation == self.generation else { return }
        deframer = AudioStreamDeframer()
        malformedSeen = false
        counters.resets += 1
    }

    func feed(_ data: Data, arrivalUS: UInt64, generation: UInt64) {
        guard generation == self.generation, let playback else { return }
        counters.bytes += data.count
        deframer.append(data)
        while let event = deframer.next() {
            switch event {
            case .message(let message):
                switch message {
                case .format: counters.formats += 1
                case .packets: counters.packets += 1
                }
                playback.receive(message, arrivalUS: arrivalUS)
            case .skippedUnknown:
                counters.skippedUnknown += 1
            }
        }
        if deframer.isMalformed, !malformedSeen {
            malformedSeen = true
            counters.malformed += 1
        }
    }
}
