// DarkoEngine — one Host session's darko-display half: 3-mode fidelity on the engine queue, and the Mac's sound on
// the darko stream (engine blueprint §3–§6). The Host app's bridge forwards Glass Act's `HostSessionExtension`
// seam here (Apps/Host/HostExtensionPoint.swift); the in-memory tests drive the same entry points.

#if os(macOS)
public import Foundation
public import CoreGraphics
public import GlassActCore
public import GlassActTransport
public import DarkoCore
import DarkoAudioWire
public import DarkoAudioHost
import os

/// The Host side of one session at a time, across every engine the Host builds for it.
///
/// **Engine queue** (the Host's `encodeQueue`, given at init): `configure` runs for each engine before its
/// `start()` — the session's first and every in-session rebuild — and sets `DarkoWire.capsBit` in its HELLO,
/// installs `onDarkoExtension`, and re-applies the fidelity knobs (a rebuilt engine starts with upstream's
/// defaults). `DARKO_EXT` from the Viewer arrives there too: `EXT_HELLO` is answered with the Host's
/// (`[.fidelity, .audio]`, AAC-ELD); `FIDELITY_SET` applies `HostFidelityKnobs` at once (`lossyFirstPaintEnabled`
/// before `videoSuppressed`, whose setter dissolves a live region); `AUDIO_SET` goes to the main actor. A timer
/// samples the engine and sends `FIDELITY_STATE` on change, debounced (250 ms).
///
/// **Main actor**: session start and end, the auto-scale veto, capture-target changes, the screen lock, and the
/// audio pipeline (`AudioPipeline.follow`), whose status goes to the Viewer as `AUDIO_STATE`.
///
/// The Host app's bridge passes in its engine queue (`HostControls.encodeQueue`), since every engine call must run
/// there, and its bandwidth setting: `HostControls.baseRateLimit` at each `configure`, and `baseRateLimitChanged`
/// when Options › Bandwidth changes in session. It also passes `HostControls.captureIsReduced` (`captureIsReduced`
/// at init), read at each session's start and after each engine's `configure`: a capture the Host's own scaling
/// left below full size — a rung or scale a reconnect within the Host's disconnect grace inherits — is never exact.
public final class DarkoHostSession: @unchecked Sendable {   // state under `shared`'s lock, or confined as marked
    public struct Options: Sendable {
        /// `FIDELITY_STATE` is sent once a changed state has held this long (exact↔inexact flapping is filtered).
        public var stateDebounceSeconds: Double
        /// How often the engine is sampled for `FIDELITY_STATE`.
        public var statePollSeconds: Double
        /// A capture-target change is acted on once it has held this long (the Host sets the window, display and
        /// filter in either order; a display switch settles in a few hundred ms).
        public var captureTargetDebounceSeconds: Double
        /// `regionQuietFloorTicks` for Compressed with `holdVideo` (~30 s of video ticks at 20 fps).
        public var holdVideoQuietFloorTicks: Int
        /// A synthetic Host (glassact-testhost, tests): the test tone instead of ScreenCaptureKit.
        public var testTone: Bool
        public var loopbackRule: AudioSourcePolicy.LoopbackRule
        public var viewerBundleIDs: Set<String>
        /// Watch the screen lock with `ScreenLockMonitor`. Off: the caller reports it (`screenLockChanged`).
        public var watchesScreenLock: Bool

        public init(stateDebounceSeconds: Double = 0.25, statePollSeconds: Double = 0.05,
                    captureTargetDebounceSeconds: Double = 0.4, holdVideoQuietFloorTicks: Int = 600,
                    testTone: Bool = false, loopbackRule: AudioSourcePolicy.LoopbackRule = .excludeViewer,
                    viewerBundleIDs: Set<String> = AudioSourcePolicy.defaultViewerBundleIDs(),
                    watchesScreenLock: Bool = true) {
            self.stateDebounceSeconds = stateDebounceSeconds
            self.statePollSeconds = statePollSeconds
            self.captureTargetDebounceSeconds = captureTargetDebounceSeconds
            self.holdVideoQuietFloorTicks = holdVideoQuietFloorTicks
            self.testTone = testTone
            self.loopbackRule = loopbackRule
            self.viewerBundleIDs = viewerBundleIDs
            self.watchesScreenLock = watchesScreenLock
        }
    }

    /// Builds the audio source for a key (default: ScreenCaptureKit, or the test tone for `.test`). Tests inject
    /// their own. `queue` is the pipeline's, where the source must deliver.
    public typealias AudioSourceMaker = @MainActor @Sendable (_ key: AudioKey, _ decision: AudioSourceDecision,
                                                              _ queue: DispatchQueue) async -> AudioPipeline.Made
    /// The app owning a window (default: CGWindowList).
    public typealias WindowOwnerLookup = @Sendable (_ windowID: UInt32) -> (pid: pid_t, name: String)?
    /// Whether the Host's own scaling has the capture below its full size (`HostControls.captureIsReduced`).
    public typealias CaptureReductionLookup = @MainActor @Sendable () -> Bool

    public struct Counters: Equatable, Sendable {
        public var extensionsReceived = 0
        public var malformedExtensions = 0
        public var fidelitySetsApplied = 0
        public var fidelityStatesSent = 0
        public var audioStatesSent = 0
        public var captureScaleRequests = 0
        public var enginesConfigured = 0
    }

    public let encodeQueue: DispatchQueue
    public let options: Options
    private let makeAudioSource: AudioSourceMaker?
    private let windowOwner: WindowOwnerLookup
    private let captureIsReduced: CaptureReductionLookup?
    private static let log = Logger(subsystem: "darko.engine", category: "host")

    // MARK: Shared state (any thread, under the lock)

    private struct Shared {
        /// Bumped at every session start and end: work queued for an older session is dropped.
        var connection: UInt64 = 0
        var stream: (any DarkoStreamTransport)?
        var sender: AudioStreamSender?
        var viewerSpeaksDarko = false
        var viewerHello: DarkoExtHello?
        var fidelity = DarkoFidelitySet(mode: .hybridAuto)
        var knobs = HostFidelityKnobs.knobs(for: DarkoFidelitySet(mode: .hybridAuto))
        var audioRequest: DarkoAudioSet?
        /// A capture scale this session asked for (Compressed) is in force.
        var captureScaled = false
        /// The Host's auto-scale rung halved the capture.
        var rungHalved = false
        /// `allowsAutoScale` let the rung come down; the next engine at half size confirms it.
        var rungArmed = false
        /// The capture size before the rung halved it.
        var rungFull: (width: Int, height: Int)?
        /// The Host's own scaling has the capture below its full size (`captureIsReduced`), as last read on main:
        /// at each session's start and after each engine's `configure`. The Host's, so it outlives a connection.
        var hostCaptureReduced = false
        var engineWidth = 0
        var engineHeight = 0
        var lastFidelityState: FidelityState?
        var lastAudioState: DarkoAudioState?
        var requestScaleChange: (@MainActor @Sendable (Int?) -> Void)?
        var onLog: (@Sendable (String) -> Void)?
        var counters = Counters()

        mutating func resetConnection() {
            stream = nil
            sender = nil
            viewerSpeaksDarko = false
            viewerHello = nil
            fidelity = DarkoFidelitySet(mode: .hybridAuto)
            knobs = HostFidelityKnobs.knobs(for: fidelity)
            audioRequest = nil
            captureScaled = false
            rungHalved = false
            rungArmed = false
            rungFull = nil
            lastFidelityState = nil
            lastAudioState = nil
        }
    }
    private let shared = OSAllocatedUnfairLock(uncheckedState: Shared())

    // MARK: Engine queue

    private weak var engine: HostEngine?
    private var engineConnection: UInt64 = 0
    private var baseRateLimit: RateLimit = .auto
    private var ceilingEncoders: [WeakCeilingEncoder] = []
    private var stateTimer: (any DispatchSourceTimer)?
    private var pendingState: (state: FidelityState, sinceNS: UInt64)?

    // MARK: Main actor

    private var pipelineStorage: AudioPipeline?
    private var lockMonitor: ScreenLockMonitor?
    private var screenLocked = false
    private var target = CaptureTarget()
    private var peer = DarkoPeer()
    private var sessionActive = false
    private var appliedCaptureScale: Int?
    /// Strict asked the Host for its native capture this session (once per session, whatever this session saw).
    private var nativeScaleRequestedForSession = false
    private var decision: AudioSourceDecision?
    private var targetDebounce: Task<Void, Never>?
    private var epoch: UInt16 = 0
    private var audioStateStorage: DarkoAudioState?

    private struct CaptureTarget: Equatable {
        var windowID: UInt32 = 0
        var sharedDisplayID: CGDirectDisplayID?
        var virtualDisplayID: CGDirectDisplayID?
    }

    /// `captureIsReduced`: the Host's `HostControls.captureIsReduced` (nil: the Host never scales the capture).
    public init(encodeQueue: DispatchQueue, options: Options = Options(), makeAudioSource: AudioSourceMaker? = nil,
                windowOwner: WindowOwnerLookup? = nil, captureIsReduced: CaptureReductionLookup? = nil) {
        self.encodeQueue = encodeQueue
        self.options = options
        self.makeAudioSource = makeAudioSource
        self.windowOwner = windowOwner ?? Self.cgWindowOwner
        self.captureIsReduced = captureIsReduced
    }

    deinit {
        stateTimer?.cancel()
    }

    /// Loads AAC-ELD in the background now (`AudioPipeline.prepare`): the first encoder of a process pays for the
    /// codec's load, up to seconds on a loaded Mac. `DarkoHost` calls this at launch. Any thread.
    public static func warmUpAudio() {
        AudioPipeline().prepare()
    }

    // MARK: - Readings (any thread)

    /// The fidelity the Viewer asked for (hybrid until it says otherwise).
    public var fidelity: DarkoFidelitySet { shared.withLockUnchecked { $0.fidelity } }
    /// The knobs in force.
    public var knobs: HostFidelityKnobs { shared.withLockUnchecked { $0.knobs } }
    /// The Viewer spoke darko-display's extension this session (`EXT_HELLO` or any valid sub-op).
    public var viewerSpeaksDarko: Bool { shared.withLockUnchecked { $0.viewerSpeaksDarko } }
    public var viewerHello: DarkoExtHello? { shared.withLockUnchecked { $0.viewerHello } }
    /// The last `FIDELITY_STATE` sent.
    public var lastSentFidelityState: FidelityState? { shared.withLockUnchecked { $0.lastFidelityState } }
    /// The video encoder ceiling in force, bits per second.
    public var encoderCeilingBitsPerSecond: Int? {
        shared.withLockUnchecked { $0.knobs.encoderCeilingKbps.map { Int($0) * 1000 } }
    }
    /// A halved or scaled capture is in force, this session's or one the Host reports (so the picture is not
    /// exact).
    public var isCaptureScaled: Bool {
        shared.withLockUnchecked { $0.captureScaled || $0.rungHalved || $0.hostCaptureReduced }
    }
    public var counters: Counters { shared.withLockUnchecked { $0.counters } }
    /// The session's audio sender (nil between sessions).
    public var audioSender: AudioStreamSender? { shared.withLockUnchecked { $0.sender } }
    /// Every line this session logs (also to os.Logger, subsystem "darko.engine"). Any thread.
    public var onLog: (@Sendable (String) -> Void)? {
        get { shared.withLockUnchecked { $0.onLog } }
        set { shared.withLockUnchecked { $0.onLog = newValue } }
    }

    private func say(_ line: String) {
        Self.log.info("\(line, privacy: .public)")
        shared.withLockUnchecked { $0.onLog }?(line)
    }

    // MARK: - Engine queue

    /// For each engine the Host builds, on the engine queue before its `start()`. `baseRateLimit`: the Host's own
    /// bandwidth setting (nil: the engine's `rateLimit` as the Host set it). `requestScaleChange`: the Host's
    /// `HostControls.setCaptureScale` (main actor; nil = native).
    public func configure(engine: HostEngine, transport: QUICTransport, baseRateLimit: RateLimit? = nil,
                          requestScaleChange: @escaping @MainActor @Sendable (Int?) -> Void) {
        configure(engine: engine, darkoStream: transport, peer: DarkoPeer(transport: transport),
                  baseRateLimit: baseRateLimit, requestScaleChange: requestScaleChange)
    }

    /// `configure` with any darko stream (tests use a stand-in). `peer` is used only when no `sessionBegan` came
    /// for this stream.
    public func configure(engine: HostEngine, darkoStream: any DarkoStreamTransport, peer: DarkoPeer = DarkoPeer(),
                          baseRateLimit: RateLimit? = nil,
                          requestScaleChange: @escaping @MainActor @Sendable (Int?) -> Void) {
        dispatchPrecondition(condition: .onQueue(encodeQueue))
        let width = engine.grid.width, height = engine.grid.height
        let (connection, adopted, knobs) = shared.withLockUnchecked { s -> (UInt64, Bool, HostFidelityKnobs) in
            var adopted = false
            if s.stream !== darkoStream {
                // No `sessionBegan` for this stream: adopt it here (its audio sink is set on main).
                s.connection &+= 1
                s.resetConnection()
                s.stream = darkoStream
                s.sender = AudioStreamSender(stream: darkoStream)
                adopted = true
            }
            s.requestScaleChange = requestScaleChange
            // The auto-scale rung: an engine at half the last size after `allowsAutoScale` let it come down.
            if s.rungArmed, s.engineWidth > 0, width == (s.engineWidth / 2) & ~1, height == (s.engineHeight / 2) & ~1 {
                s.rungArmed = false
                s.rungHalved = true
                s.rungFull = (s.engineWidth, s.engineHeight)
            } else if s.rungHalved, let full = s.rungFull, width >= full.width, height >= full.height {
                s.rungHalved = false   // recovered (`onLinkRoomForFullResolution`, or a scale back to native)
                s.rungFull = nil
            }
            s.engineWidth = width
            s.engineHeight = height
            s.counters.enginesConfigured += 1
            return (s.connection, adopted, s.knobs)
        }
        if adopted {
            installStreamReset(darkoStream)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.adoptedOnMain(connection: connection, peer: peer) }
            }
        }
        if engineConnection != connection {
            pendingState = nil
            ceilingEncoders.removeAll()
        }
        self.engine = engine
        engineConnection = connection
        self.baseRateLimit = baseRateLimit ?? engine.rateLimit
        engine.extraHelloCaps |= DarkoWire.capsBit
        engine.onDarkoExtension = { [weak self, weak engine] sub, body in
            guard let self, let engine else { return }
            self.received(sub: sub, body: body, engine: engine)
        }
        let recovery = engine.onLinkRoomForFullResolution
        engine.onLinkRoomForFullResolution = { [weak self] in
            recovery?()
            self?.shared.withLockUnchecked { $0.rungArmed = false }
        }
        apply(knobs, to: engine)
        startStateTimer()
        // Every change to the Host's own scaling rebuilds the engine: read it again once this one is configured.
        if captureIsReduced != nil {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.refreshHostCaptureReduced() }
            }
        }
    }

    /// Each video encoder the engine makes, on the engine queue: wrapped in a `BitrateCeilingEncoder` carrying the
    /// ceiling in force (none outside Compressed), so a later `FIDELITY_SET` reaches it live.
    public func wrapEncoder(_ encoder: any VideoRegionEncoder) -> any VideoRegionEncoder {
        let wrapped = BitrateCeilingEncoder(wrapping: encoder, ceilingBitsPerSecond: encoderCeilingBitsPerSecond)
        ceilingEncoders.removeAll { $0.encoder == nil }
        ceilingEncoders.append(WeakCeilingEncoder(encoder: wrapped))
        return wrapped
    }

    /// The encoders made this session that are still alive (engine queue).
    public var liveCeilingEncoders: [BitrateCeilingEncoder] { ceilingEncoders.compactMap(\.encoder) }

    /// The Host's own bandwidth setting changed in session (Options › Bandwidth), in bytes per second (0 or less:
    /// Auto). Any thread; the work runs on the engine queue. The Host sets the live engine's `rateLimit` to its new
    /// setting itself, which drops Compressed's tile cap: this puts back the stricter of the two, and keeps the new
    /// base for the knobs applied after. Call it once the Host's own engine update is queued, so it lands after.
    public func baseRateLimitChanged(_ bytesPerSecond: Int) {
        let base: RateLimit = bytesPerSecond > 0 ? .capped(bytesPerSecond: bytesPerSecond) : .auto
        encodeQueue.async { [weak self] in
            guard let self else { return }
            self.baseRateLimit = base
            guard let engine = self.engine else { return }
            let tileCapKbps = self.shared.withLockUnchecked { $0.knobs.tileCapKbps }
            engine.rateLimit = Self.rateLimit(base: base, tileCapKbps: tileCapKbps)
        }
    }

    /// `base` combined with a tile cap: the stricter of the two (kbit/s → bytes/s).
    public static func rateLimit(base: RateLimit, tileCapKbps: UInt32?) -> RateLimit {
        guard let cap = tileCapKbps, cap > 0 else { return base }
        let capBytes = Int(cap) * 125
        switch base {
        case .auto: return .capped(bytesPerSecond: capBytes)
        case .capped(let bytes): return .capped(bytesPerSecond: min(bytes, capBytes))
        }
    }

    /// One `DARKO_EXT` from the Viewer (engine queue).
    private func received(sub: UInt8, body: [UInt8], engine: HostEngine) {
        guard let message = DarkoExtMessage.decode(sub: sub, payload: body[...]) else {
            shared.withLockUnchecked { $0.counters.malformedExtensions += 1 }
            say("darko: malformed DARKO_EXT sub \(sub) (\(body.count) B) dropped")
            return
        }
        shared.withLockUnchecked { $0.counters.extensionsReceived += 1 }
        switch message {
        case .extHello(let hello):
            let connection = shared.withLockUnchecked { s -> UInt64 in
                s.viewerSpeaksDarko = true
                s.viewerHello = hello
                // Every (re-)HELLO's answer: the state goes again, whatever was sent to the last engine.
                s.lastFidelityState = nil
                s.lastAudioState = nil
                return s.connection
            }
            let reply = DarkoExtMessage.extHello(DarkoExtHello(features: [.fidelity, .audio],
                                                               codecs: [DarkoWire.Codec.aacELD]))
            engine.sendDarkoExtension(sub: reply.sub, body: reply.encodePayload())
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.viewerSaidHello(connection: connection) }
            }
        case .fidelitySet(let set):
            applyFidelity(set, engine: engine)
        case .audioSet(let request):
            let connection = shared.withLockUnchecked { s -> UInt64 in
                s.viewerSpeaksDarko = true
                s.audioRequest = request
                return s.connection
            }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.audioRequested(connection: connection) }
            }
        case .fidelityState, .audioState, .unknown:
            break   // Host → Viewer messages, or a newer Viewer's: ignored
        }
    }

    /// `FIDELITY_SET` (engine queue): the knobs at once, the state at once, the capture scale on main.
    private func applyFidelity(_ request: DarkoFidelitySet, engine: HostEngine) {
        let set = request.mode == .compressed ? request : DarkoFidelitySet(mode: request.mode)
        let knobs = HostFidelityKnobs.knobs(for: set)
        let connection = shared.withLockUnchecked { s -> UInt64 in
            s.viewerSpeaksDarko = true
            s.fidelity = set
            s.knobs = knobs
            s.counters.fidelitySetsApplied += 1
            return s.connection
        }
        apply(knobs, to: engine)
        say("darko: fidelity \(set.mode.title)")
        pendingState = nil
        sendFidelityState(currentFidelityState(engine), engine: engine)
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.reconcileCaptureScale(knobs, connection: connection) }
        }
    }

    /// The mode's knobs onto `engine` (engine queue). `lossyFirstPaintEnabled` goes first: `videoSuppressed`'s
    /// setter dissolves a live region at once, and nothing may paint lossy after it.
    private func apply(_ knobs: HostFidelityKnobs, to engine: HostEngine) {
        engine.lossyFirstPaintEnabled = knobs.lossyFirstPaintEnabled
        if engine.videoSuppressed != knobs.videoSuppressed { engine.videoSuppressed = knobs.videoSuppressed }
        engine.overlayHandoff = knobs.overlayHandoff
        engine.regionQuietFloorTicks = knobs.holdVideo ? options.holdVideoQuietFloorTicks : nil
        engine.rateLimit = Self.rateLimit(base: baseRateLimit, tileCapKbps: knobs.tileCapKbps)
        let ceiling = knobs.encoderCeilingKbps.map { Int($0) * 1000 }
        ceilingEncoders.removeAll { $0.encoder == nil }
        for entry in ceilingEncoders { entry.encoder?.ceilingBitsPerSecond = ceiling }
    }

    /// The engine's fidelity now (engine queue). Exact: no video region, no pending repaint, no open batch, no
    /// keyframe in flight, something painted, and the capture neither halved nor scaled — by this session or, as
    /// the Host reports it, by an earlier one.
    private func currentFidelityState(_ engine: HostEngine) -> FidelityState {
        let (mode, scaled, rung, reduced) = shared.withLockUnchecked {
            ($0.fidelity.mode, $0.captureScaled, $0.rungHalved, $0.hostCaptureReduced)
        }
        let smaller = scaled || rung || reduced
        let stats = engine.stats
        let video = engine.activeVideoRegionCount > 0
        let painted = stats.keyframesSent > 0 || stats.batchesSent > 0
        let exact = engine.state == .running && painted && !video && engine.pendingRepaintTiles == 0
            && engine.openBatchCount == 0 && !engine.keyframeInFlight && !smaller
        // Strict waiting for its native capture to come back is only partly applied.
        let status: FidelityStatus = mode == .strictLossless && smaller ? .partial : .applied
        return FidelityState(mode: mode, status: status, exact: exact,
                             captureWidth: UInt16(clamping: engine.grid.width),
                             captureHeight: UInt16(clamping: engine.grid.height), rungHalved: rung, videoActive: video)
    }

    /// Sends `state` unless it was the last one sent, or the Viewer doesn't speak darko (engine queue).
    private func sendFidelityState(_ state: FidelityState, engine: HostEngine) {
        let send = shared.withLockUnchecked { s -> Bool in
            guard s.viewerSpeaksDarko, s.lastFidelityState != state else { return false }
            s.lastFidelityState = state
            s.counters.fidelityStatesSent += 1
            return true
        }
        guard send else { return }
        let message = DarkoExtMessage.fidelityState(state)
        engine.sendDarkoExtension(sub: message.sub, body: message.encodePayload())
    }

    private func startStateTimer() {
        guard stateTimer == nil else { return }
        let every = max(options.statePollSeconds, 0.005)
        let timer = DispatchSource.makeTimerSource(queue: encodeQueue)
        timer.schedule(deadline: .now() + every, repeating: every, leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in self?.pollFidelityState() }
        timer.resume()
        stateTimer = timer
    }

    /// The debounce (engine queue): a state that differs from the last sent goes once it has held for
    /// `stateDebounceSeconds`.
    private func pollFidelityState() {
        guard let engine, engine.state == .running || engine.state == .helloSent,
              shared.withLockUnchecked({ $0.viewerSpeaksDarko && $0.connection == engineConnection }) else {
            pendingState = nil
            return
        }
        let state = currentFidelityState(engine)
        guard state != shared.withLockUnchecked({ $0.lastFidelityState }) else {
            pendingState = nil
            return
        }
        let now = DispatchTime.now().uptimeNanoseconds
        if let pending = pendingState, pending.state == state {
            if now &- pending.sinceNS >= UInt64(max(options.stateDebounceSeconds, 0) * 1_000_000_000) {
                pendingState = nil
                sendFidelityState(state, engine: engine)
            }
        } else {
            pendingState = (state, now)
        }
    }

    private func endOnEncodeQueue() {
        stateTimer?.cancel()
        stateTimer = nil
        pendingState = nil
        engine = nil
        ceilingEncoders.removeAll()
    }

    private func installStreamReset(_ stream: any DarkoStreamTransport) {
        guard let sender = shared.withLockUnchecked({ $0.sender }) else { return }
        // On the transport's own queue: the transport is running by now (`sessionBegan` comes at `.ready`).
        stream.setOnDarkoStreamReset { [weak sender] in sender?.streamDidReset() }
    }

    // MARK: - Main actor

    /// A Viewer's transport was adopted, before it starts (main).
    @MainActor
    public func sessionBegan(transport: QUICTransport) {
        sessionBegan(darkoStream: transport, peer: DarkoPeer(transport: transport))
    }

    /// `sessionBegan` with any darko stream.
    @MainActor
    public func sessionBegan(darkoStream: any DarkoStreamTransport, peer: DarkoPeer) {
        if sessionActive { sessionEnded() }
        let connection = shared.withLockUnchecked { s -> UInt64 in
            s.connection &+= 1
            s.resetConnection()
            s.stream = darkoStream
            s.sender = AudioStreamSender(stream: darkoStream)
            return s.connection
        }
        installStreamReset(darkoStream)
        adoptedOnMain(connection: connection, peer: peer)
    }

    @MainActor
    private func adoptedOnMain(connection: UInt64, peer: DarkoPeer) {
        guard shared.withLockUnchecked({ $0.connection }) == connection else { return }
        self.peer = peer
        sessionActive = true
        appliedCaptureScale = nil
        nativeScaleRequestedForSession = false
        refreshHostCaptureReduced()
        decision = nil
        epoch = 0
        audioStateStorage = nil
        pipeline.sink = shared.withLockUnchecked { $0.sender }
        startLockMonitorIfNeeded()
        say("darko: session began (\(peer.isAgent ? "agent" : "viewer")\(peer.isLoopback ? ", this Mac" : ""))")
    }

    /// That session ended (main): no more sound, nothing more sent, the engine released.
    @MainActor
    public func sessionEnded() {
        guard sessionActive else { return }
        sessionActive = false
        let sender = shared.withLockUnchecked { s -> AudioStreamSender? in
            let sender = s.sender
            s.connection &+= 1
            s.resetConnection()
            return sender
        }
        sender?.close()
        targetDebounce?.cancel()
        targetDebounce = nil
        appliedCaptureScale = nil
        nativeScaleRequestedForSession = false
        decision = nil
        if let pipeline = pipelineStorage {
            pipeline.sink = nil
            pipeline.follow(.none, reason: "the session ended", make: { _ in .failed("the session ended") })
        }
        encodeQueue.async { [weak self] in self?.endOnEncodeQueue() }
        say("darko: session ended")
    }

    /// May link pressure halve the capture now (§4.9)? Never in Strict Lossless. The Host asks right before it
    /// halves, so a yes arms the rung's detection (the next engine at half size).
    @MainActor
    public func allowsAutoScale() -> Bool {
        shared.withLockUnchecked { s in
            guard s.knobs.allowsAutoScale else { return false }
            if s.engineWidth >= 1920 { s.rungArmed = true }
            return true
        }
    }

    /// What capture shows changed (main; the bridge forwards `HostCaptureTarget`). The sound follows once the
    /// change has held for `captureTargetDebounceSeconds`.
    @MainActor
    public func captureTargetChanged(windowID: UInt32, sharedDisplayID: CGDirectDisplayID?,
                                     virtualDisplayID: CGDirectDisplayID?) {
        let new = CaptureTarget(windowID: windowID, sharedDisplayID: sharedDisplayID, virtualDisplayID: virtualDisplayID)
        guard new != target else { return }
        target = new
        targetDebounce?.cancel()
        let delay = options.captureTargetDebounceSeconds
        targetDebounce = Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            self?.reevaluateAudio()
        }
    }

    /// The screen locked or unlocked (main). `ScreenLockMonitor` reports it unless `watchesScreenLock` is off.
    @MainActor
    public func screenLockChanged(_ locked: Bool) {
        guard locked != screenLocked else { return }
        screenLocked = locked
        reevaluateAudio()
    }

    /// The `AUDIO_STATE` last sent to the Viewer (main).
    @MainActor
    public var audioState: DarkoAudioState? { audioStateStorage }

    /// The pipeline, made on first use (main).
    @MainActor
    public var pipeline: AudioPipeline {
        if let p = pipelineStorage { return p }
        let p = AudioPipeline()
        p.onStatus = { [weak self] _ in self?.publishAudioState() }
        p.onRetry = { [weak self] in self?.reevaluateAudio() }
        p.onFormat = { @Sendable [weak self] format in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.formatStarted(epoch: format.epoch) } }
        }
        p.onLog = { @Sendable [weak self] line in self?.shared.withLockUnchecked { $0.onLog }?(line) }
        pipelineStorage = p
        return p
    }

    @MainActor
    private func startLockMonitorIfNeeded() {
        guard options.watchesScreenLock, lockMonitor == nil else { return }
        let monitor = ScreenLockMonitor()
        monitor.onChange = { [weak self] locked in self?.screenLockChanged(locked) }
        monitor.start()
        screenLocked = monitor.isLocked
        lockMonitor = monitor
    }

    @MainActor
    private func viewerSaidHello(connection: UInt64) {
        guard sessionActive, shared.withLockUnchecked({ $0.connection }) == connection else { return }
        publishAudioState()
    }

    @MainActor
    private func audioRequested(connection: UInt64) {
        guard shared.withLockUnchecked({ $0.connection }) == connection else { return }
        reevaluateAudio()
    }

    @MainActor
    private func formatStarted(epoch: UInt16) {
        guard sessionActive else { return }
        self.epoch = epoch
        publishAudioState()
    }

    /// The source the sound should be of now (main): `AudioSourcePolicy` over what the Viewer asked for, the
    /// capture target, the lock and the peer; the pipeline keeps a source that is already right.
    @MainActor
    private func reevaluateAudio() {
        guard sessionActive else { return }
        let (request, darko) = shared.withLockUnchecked { ($0.audioRequest, $0.viewerSpeaksDarko) }
        guard let request, darko else { return }   // no AUDIO_SET yet: nothing asked for
        let owner = target.windowID != 0 ? windowOwner(target.windowID) : nil
        let inputs = AudioSourceInputs(enabled: request.enabled, requestSource: request.source,
                                       windowID: target.windowID, appPID: owner?.pid, appName: owner?.name,
                                       sharedDisplayID: target.sharedDisplayID,
                                       virtualDisplayID: target.virtualDisplayID, isScreenLocked: screenLocked,
                                       isAgentPeer: peer.isAgent, isLoopbackPeer: peer.isLoopback)
        let d = AudioSourcePolicy.decide(inputs, testTone: options.testTone, loopback: options.loopbackRule,
                                         viewerBundleIDs: options.viewerBundleIDs)
        decision = d
        pipeline.follow(d.key ?? .none, reason: d.reason, make: sourceMaker(for: d))
        publishAudioState()
    }

    @MainActor
    private func sourceMaker(for decision: AudioSourceDecision) -> @MainActor (AudioKey) async -> AudioPipeline.Made {
        let custom = makeAudioSource
        let queue = pipeline.queue
        return { key in
            if let custom { return await custom(key, decision, queue) }
            return await Self.defaultSource(key, decision: decision, queue: queue)
        }
    }

    /// ScreenCaptureKit for the desktop and an app, the synthetic tone for `.test`.
    private static func defaultSource(_ key: AudioKey, decision: AudioSourceDecision,
                                      queue: DispatchQueue) async -> AudioPipeline.Made {
        switch key {
        case .none:
            return .failed("no source")
        case .test:
            return .source(SyntheticAudio(queue: queue), line: "Audio: the test tone (synthetic Host).")
        case .desktop(let display):
            do {
                let built = try await AudioCaptureFilter.desktop(excludingBundleIDs: decision.excludedBundleIDs,
                                                                 avoiding: decision.avoidingDisplayIDs,
                                                                 preferring: display == 0 ? nil : display)
                return .source(AudioCapture(filter: built.filter, queue: queue),
                               line: "Audio: capturing the whole Mac’s sound (built on display \(built.displayID)).")
            } catch {
                return .failed(AudioPipeline.describe(error))
            }
        case .app(let pid, let display, let name):
            do {
                let built = try await AudioCaptureFilter.app(pid: pid, displayID: display == 0 ? nil : display,
                                                             avoiding: decision.avoidingDisplayIDs)
                return .source(AudioCapture(filter: built.filter, queue: queue),
                               line: "Audio: capturing \(name)’s sound, all its windows (display \(built.displayID)).")
            } catch {
                return .failed(AudioPipeline.describe(error))
            }
        }
    }

    /// `AUDIO_STATE` from the decision and the pipeline's status (main), sent when it changed.
    @MainActor
    private func publishAudioState() {
        guard sessionActive, let d = decision else { return }
        let state: DarkoAudioState
        if !d.hasSound {
            state = DarkoAudioState(status: d.status, source: .desktop, epoch: epoch, problem: d.problem)
        } else if let status = pipeline.status {
            state = DarkoAudioState(status: AudioCaptureStatus(rawValue: status.wireStatus.rawValue) ?? .failed,
                                    source: AudioCaptureSource(rawValue: status.kind.rawValue) ?? .desktop,
                                    epoch: epoch, label: status.source, problem: status.problem ?? "")
        } else {
            let key = d.key ?? .none
            state = DarkoAudioState(status: .starting, source: Self.captureSource(key), epoch: epoch,
                                    label: AudioPipeline.shown(key))
        }
        sendAudioState(state)
    }

    private static func captureSource(_ key: AudioKey) -> AudioCaptureSource {
        switch key {
        case .app: .app
        case .test: .test
        case .desktop, .none: .desktop
        }
    }

    @MainActor
    private func sendAudioState(_ state: DarkoAudioState) {
        let connection = shared.withLockUnchecked { s -> UInt64? in
            guard s.viewerSpeaksDarko, s.lastAudioState != state else { return nil }
            s.lastAudioState = state
            s.counters.audioStatesSent += 1
            return s.connection
        }
        guard let connection else { return }
        audioStateStorage = state
        let message = DarkoExtMessage.audioState(state)
        encodeQueue.async { [weak self] in
            guard let self, self.engineConnection == connection, let engine = self.engine else { return }
            engine.sendDarkoExtension(sub: message.sub, body: message.encodePayload())
        }
    }

    /// The capture scale the mode wants (main): Strict brings a halved or scaled capture back to native,
    /// Compressed asks for its scale, Hybrid undoes a scale this session asked for.
    ///
    /// Strict asks for native at least once a session, whatever this session saw: a rung or scale an earlier
    /// session left survives a reconnect within the Host's disconnect grace, and `setCaptureScale(nil)` clears it
    /// (on a native capture it does nothing).
    @MainActor
    private func reconcileCaptureScale(_ knobs: HostFidelityKnobs, connection: UInt64) {
        guard sessionActive else { return }
        let (current, rung, reduced, request) = shared.withLockUnchecked {
            ($0.connection, $0.rungHalved, $0.hostCaptureReduced, $0.requestScaleChange)
        }
        guard current == connection, let request else { return }
        let want = knobs.restoresNativeCapture ? nil : knobs.captureScalePct
        if knobs.restoresNativeCapture {
            guard !nativeScaleRequestedForSession || rung || reduced || appliedCaptureScale != nil else { return }
            nativeScaleRequestedForSession = true
        } else {
            guard want != appliedCaptureScale else { return }
        }
        appliedCaptureScale = want
        shared.withLockUnchecked { s in
            s.captureScaled = want != nil
            s.counters.captureScaleRequests += 1
            if want == nil {   // setCaptureScale(nil) clears the rung too
                s.rungHalved = false
                s.rungArmed = false
                s.rungFull = nil
            }
        }
        say("darko: capture scale \(want.map { "\($0) %" } ?? "native")")
        request(want)
    }

    /// Reads the Host's `captureIsReduced` (main). Its value stands until the next read, after the next engine's
    /// `configure`: the engine in place until then has the old capture.
    @MainActor
    private func refreshHostCaptureReduced() {
        guard let captureIsReduced else { return }
        let reduced = captureIsReduced()
        shared.withLockUnchecked { $0.hostCaptureReduced = reduced }
    }

    // MARK: - Helpers

    private static let cgWindowOwner: WindowOwnerLookup = { windowID in
        guard windowID != 0,
              let list = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(windowID)) as? [[String: Any]],
              let info = list.first,
              let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value else { return nil }
        return (pid, info[kCGWindowOwnerName as String] as? String ?? "")
    }
}

/// Who is on the other end of a session.
public struct DarkoPeer: Equatable, Sendable {
    /// A headless Glass Act agent (no sound for agents).
    public var isAgent: Bool
    /// The Viewer runs on this Mac.
    public var isLoopback: Bool
    public var address: String

    public init(isAgent: Bool = false, isLoopback: Bool = false, address: String = "") {
        self.isAgent = isAgent
        self.isLoopback = isLoopback
        self.address = address
    }

    /// From a Host transport: its peer certificate and the address the Viewer dialed from.
    public init(transport: QUICTransport) {
        let address = transport.remoteAddress
        self.init(peerCertificate: transport.peerCertificate, address: address)
    }

    /// From a peer certificate (nil: none presented) and the address the Viewer dialed from. Without a certificate
    /// the peer counts as an agent, so it gets no sound (fails closed).
    public init(peerCertificate: QUICTransport.PeerCertificate?, address: String) {
        self.init(isAgent: peerCertificate?.isAgent ?? true, isLoopback: AudioSourcePolicy.isLoopback(address: address),
                  address: address)
    }
}

private struct WeakCeilingEncoder {
    weak var encoder: BitrateCeilingEncoder?
}
#endif
