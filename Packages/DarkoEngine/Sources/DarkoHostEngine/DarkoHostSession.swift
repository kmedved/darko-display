// DarkoEngine — one Host session's darko-display half: 3-mode fidelity on the engine queue, and the Mac's sound on
// the darko stream (engine blueprint §3–§6); the M2 extras (extras blueprint §1–§4): the input freshness lease,
// Auto-Unlock, All Screens snapshots on the bulk stream, and the per-window Aa bridge. The Host app's bridge forwards
// Glass Act's `HostSessionExtension` seam here (Apps/Host/HostExtensionPoint.swift); the in-memory tests drive the
// same entry points.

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
/// **Negotiation.** The features in force (`activeFeatures`) are the intersection of the Viewer's `EXT_HELLO` and
/// `options.features`, which the Host's reply carries (a Host build or setting can switch one off). Messages of a
/// feature not in force are ignored, or refused where the Viewer waits for an answer.
///
/// **Engine queue** (the Host's `encodeQueue`, given at init): `configure` runs for each engine before its
/// `start()` — the session's first and every in-session rebuild — and sets `DarkoWire.capsBit` in its HELLO,
/// installs `onDarkoExtension` and `onFilterInput`, and re-applies the fidelity knobs (a rebuilt engine starts with
/// upstream's defaults). `DARKO_EXT` from the Viewer arrives there too: `EXT_HELLO` is answered with the Host's
/// (`options.features`, AAC-ELD); `FIDELITY_SET` applies `HostFidelityKnobs` at once (`lossyFirstPaintEnabled`
/// before `videoSuppressed`, whose setter dissolves a live region); `INPUT_STAMP` / `INPUT_RESYNC` /
/// `INPUT_LEASE_ACK` drive the lease gate; the rest go to the main actor. A timer samples the engine and sends `FIDELITY_STATE` on change, debounced
/// (250 ms), and watches the packet path: on a relayed (TURN) path Hybrid and Compressed get
/// `options.relayedCeiling`'s video and tile caps, so a relay's monthly quota isn't spent on Hybrid's unbounded
/// video; Strict Lossless is never capped.
///
/// **Input freshness lease** (`DarkoFeatures.inputLease`, Astra's 3-second blackout fix): with the feature in force
/// the session issues `INPUT_LEASE` every `inputLeaseHeartbeatMs` (unchanged desktops included), and every INPUT
/// passes `HostInputLeaseGate` in `HostEngine.onFilterInput` before the Host injects it. A stale one is dropped; what
/// this session pressed and the drop leaves held is let go of through `injectSyntheticRelease`, synchronously, on the
/// engine queue. Agent input (kind flag `0x80`) passes untouched. `invalidateInputGeneration(reason:)` starts a new
/// generation (display or window switch, engine rebuild, wake, blackout). An accepted `INPUT_RESYNC` is answered with
/// a fresh lease and then `INPUT_RESYNC_ACK` (the Viewer reopens on it); one whose token aged out gets a new
/// generation's lease and no ack. Each heartbeat first runs the held-input watchdog: while this session holds a
/// button or key and the Viewer's `INPUT_LEASE_ACK` echoes (or valid stamps) have stopped for the age limit, the
/// generation expires and what it held is let go of at once, through `injectSyntheticRelease`, on the engine queue.
///
/// **Main actor**: session start and end, the auto-scale veto, capture-target changes, the screen lock, the audio
/// pipeline (`AudioPipeline.follow`, status as `AUDIO_STATE`), `LOCK_STATE` and `UNLOCK_REQUEST`
/// (`unlockService`), `OVERVIEW_REQUEST` (`OverviewThumbnailer`, chunks through `DarkoStreamBulkPacer` on the bulk
/// stream only), and `WINDOW_AA_SET` (`onWindowAaSet`, the Host app's resizer).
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
        /// How often the engine is sampled for `FIDELITY_STATE` (and the packet path for the relay ceiling).
        public var statePollSeconds: Double
        /// A capture-target change is acted on once it has held this long (the Host sets the window, display and
        /// filter in either order; a display switch settles in a few hundred ms). `AUDIO_SET` waits for it too, and
        /// at a session's start for at most this long, so the sound's first source is the settled one.
        public var captureTargetDebounceSeconds: Double
        /// `regionQuietFloorTicks` for Compressed with `holdVideo` (~30 s of video ticks at 20 fps).
        public var holdVideoQuietFloorTicks: Int
        /// A synthetic Host (glassact-testhost, tests): the test tone instead of ScreenCaptureKit.
        public var testTone: Bool
        public var loopbackRule: AudioSourcePolicy.LoopbackRule
        public var viewerBundleIDs: Set<String>
        /// Watch the screen lock with `ScreenLockMonitor`. Off: the caller reports it (`screenLockChanged`).
        public var watchesScreenLock: Bool
        /// While a shared window's app is unknown (no sound, `AudioSourcePolicy` rule 7), its owner is looked up
        /// again this often.
        public var windowOwnerRetrySeconds: Double
        /// What this Host offers in its `EXT_HELLO`; the features in force are this and the Viewer's.
        public var features: DarkoFeatures
        /// `INPUT_LEASE`'s interval.
        public var inputLeaseHeartbeatMs: UInt16
        /// Issue `INPUT_LEASE` on a timer (off: only through `heartbeatInputLease()`, for deterministic tests).
        public var inputLeaseAutoHeartbeat: Bool
        /// The video and tile caps on a relayed (TURN) path, in Hybrid and Compressed (nil: none). Strict is never
        /// capped.
        public var relayedCeiling: CompressedParams?
        /// While the screen is locked, `LOCK_STATE` readiness is looked at this often.
        public var lockPollSeconds: Double
        /// One `OVERVIEW_THUMB` chunk per this interval on the bulk stream.
        public var overviewChunkIntervalSeconds: Double

        public init(stateDebounceSeconds: Double = 0.25, statePollSeconds: Double = 0.05,
                    captureTargetDebounceSeconds: Double = 0.4, holdVideoQuietFloorTicks: Int = 600,
                    testTone: Bool = false, loopbackRule: AudioSourcePolicy.LoopbackRule = .excludeViewer,
                    viewerBundleIDs: Set<String> = AudioSourcePolicy.defaultViewerBundleIDs(),
                    watchesScreenLock: Bool = true, windowOwnerRetrySeconds: Double = 0.5,
                    features: DarkoFeatures = .all,
                    inputLeaseHeartbeatMs: UInt16 = HostInputLeaseGate.defaultHeartbeatMs,
                    inputLeaseAutoHeartbeat: Bool = true,
                    relayedCeiling: CompressedParams? = DarkoHostSession.relayedDefaultCeiling,
                    lockPollSeconds: Double = 0.5,
                    overviewChunkIntervalSeconds: Double = DarkoStreamBulkPacer.defaultInterval) {
            self.stateDebounceSeconds = stateDebounceSeconds
            self.statePollSeconds = statePollSeconds
            self.captureTargetDebounceSeconds = captureTargetDebounceSeconds
            self.holdVideoQuietFloorTicks = holdVideoQuietFloorTicks
            self.testTone = testTone
            self.loopbackRule = loopbackRule
            self.viewerBundleIDs = viewerBundleIDs
            self.watchesScreenLock = watchesScreenLock
            self.windowOwnerRetrySeconds = windowOwnerRetrySeconds
            self.features = features
            self.inputLeaseHeartbeatMs = inputLeaseHeartbeatMs
            self.inputLeaseAutoHeartbeat = inputLeaseAutoHeartbeat
            self.relayedCeiling = relayedCeiling
            self.lockPollSeconds = lockPollSeconds
            self.overviewChunkIntervalSeconds = overviewChunkIntervalSeconds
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
    /// `HostControls.injectSyntheticRelease`: on the engine queue, synchronously, lets go of one key (kind 6) or
    /// button (kind 3) this session pressed, past `onFilterInput`.
    public typealias SyntheticReleaseInjector = @Sendable (_ kind: UInt8, _ x: Int32, _ y: Int32, _ a: Int32,
                                                           _ b: Int32) -> Void
    /// The link's round trip and jitter, µs (for the lease's adaptive age limit).
    public typealias LinkRTTLookup = @Sendable () -> (rttUS: UInt64, jitterUS: UInt64)?

    /// `relayedCeiling`'s default: Compressed's weak-link video and tile caps (`CompressedParams.default`).
    public static let relayedDefaultCeiling: CompressedParams? = CompressedParams.default

    public struct Counters: Equatable, Sendable {
        public var extensionsReceived = 0
        public var malformedExtensions = 0
        public var fidelitySetsApplied = 0
        public var fidelityStatesSent = 0
        public var audioStatesSent = 0
        public var captureScaleRequests = 0
        public var enginesConfigured = 0
        // M2
        /// Malformed `UNLOCK_REQUEST`s (logged without their length).
        public var malformedUnlockRequests = 0
        public var lockStatesSent = 0
        public var unlockResultsSent = 0
        public var overviewStatesSent = 0
        public var windowAaStatesSent = 0
        public var windowAaCapsSent = 0
        public var inputLeasesSent = 0
        /// INPUT the lease gate let through.
        public var inputsAdmitted = 0
        /// INPUT the lease gate dropped.
        public var inputsRefused = 0
        /// Agent INPUT (kind flag 0x80), which never meets the gate.
        public var agentInputsPassed = 0
        public var syntheticReleasesInjected = 0
        public var inputResyncsAccepted = 0
        /// Resyncs on a token already aged out: a new generation instead.
        public var inputResyncsRestarted = 0
        /// `INPUT_RESYNC_ACK`s sent (one per accepted resync).
        public var inputResyncAcksSent = 0
        /// `INPUT_LEASE_ACK`s received, and those that counted (current generation, within the age limit).
        public var inputLeaseAcksReceived = 0
        public var inputLeaseAcksValid = 0
        /// Times the held-input watchdog expired the generation (the Viewer silent past the age limit while this
        /// session held a button or key). Each also counts in `inputGenerationsInvalidated`.
        public var heldInputDeadlinesExpired = 0
        public var inputGenerationsInvalidated = 0
        public var relayCeilingChanges = 0
    }

    /// The lease gate as last left on the engine queue (nil without the feature).
    public struct InputLeaseStatus: Equatable, Sendable {
        public var generation: UInt16
        public var awaitingResync: Bool
        public var maxAgeMs: UInt16
        public var heldButtons: [Int]
        public var heldKeys: [Int]
    }

    public let encodeQueue: DispatchQueue
    public let options: Options
    private let makeAudioSource: AudioSourceMaker?
    private let windowOwner: WindowOwnerLookup
    private let captureIsReduced: CaptureReductionLookup?
    private let clock: @Sendable () -> UInt64
    private let overviewCapturer: (any OverviewCapturing)?
    private let screenRecordingAllowed: (@MainActor () -> Bool)?
    private static let log = Logger(subsystem: "darko.engine", category: "host")

    // MARK: Shared state (any thread, under the lock)

    private struct Shared {
        /// Bumped at every session start and end: work queued for an older session is dropped.
        var connection: UInt64 = 0
        var stream: (any DarkoStreamTransport)?
        var sender: AudioStreamSender?
        var pacer: DarkoStreamBulkPacer?
        var viewerSpeaksDarko = false
        var viewerHello: DarkoExtHello?
        var activeFeatures: DarkoFeatures = []
        var fidelity = DarkoFidelitySet(mode: .hybridAuto)
        /// The knobs in force: the mode's, capped on a relayed path (`knobs(for:relayed:ceiling:)`).
        var knobs = HostFidelityKnobs.knobs(for: DarkoFidelitySet(mode: .hybridAuto))
        /// The connection's packet path is relayed (TURN).
        var relayed = false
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
        var leaseStatus: InputLeaseStatus?
        var inputDrops: [HostInputDropReason: Int] = [:]
        var requestScaleChange: (@MainActor @Sendable (Int?) -> Void)?
        var onLog: (@Sendable (String) -> Void)?
        var counters = Counters()

        mutating func resetConnection() {
            stream = nil
            sender = nil
            pacer = nil
            viewerSpeaksDarko = false
            viewerHello = nil
            activeFeatures = []
            fidelity = DarkoFidelitySet(mode: .hybridAuto)
            knobs = HostFidelityKnobs.knobs(for: fidelity)
            relayed = false
            audioRequest = nil
            captureScaled = false
            rungHalved = false
            rungArmed = false
            rungFull = nil
            lastFidelityState = nil
            lastAudioState = nil
            leaseStatus = nil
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
    private var leaseGate: HostInputLeaseGate?
    private var leaseTimer: (any DispatchSourceTimer)?
    private var injectRelease: SyntheticReleaseInjector?
    private var linkRTT: LinkRTTLookup?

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
    /// A capture-target change is waiting out its debounce.
    private var targetPending = false
    /// The session began and no capture target has settled yet (at most `captureTargetDebounceSeconds`).
    private var awaitingFirstTarget = false
    private var firstTargetGrace: Task<Void, Never>?
    /// The next look at a shared window's owner while it is unknown (no sound meanwhile).
    private var ownerRetry: Task<Void, Never>?
    private var epoch: UInt16 = 0
    private var audioStateStorage: DarkoAudioState?
    private var unlockServiceStorage: HostUnlockService?
    private var lastLockState: DarkoLockState?
    private var lockPoll: Task<Void, Never>?
    /// The lock epoch without an `unlockService` (bumped at each lock).
    private var fallbackLockEpoch: UInt16 = 0
    private var thumbnailerStorage: OverviewThumbnailer?
    private var windowAaCapsStorage: DarkoWindowAaCaps?
    private var lastWindowAaCapsSent: DarkoWindowAaCaps?
    private var windowAaHandler: (@MainActor (DarkoWindowAaSet) async -> DarkoWindowAaState)?

    private struct CaptureTarget: Equatable {
        var windowID: UInt32 = 0
        var sharedDisplayID: CGDirectDisplayID?
        var virtualDisplayID: CGDirectDisplayID?
        var awaitingWindowSelection = false
    }

    /// `captureIsReduced`: the Host's `HostControls.captureIsReduced` (nil: the Host never scales the capture).
    /// `clock`: monotonic µs for the input lease (default `MonotonicClock`). `overviewCapturer`: All Screens'
    /// snapshots (default ScreenCaptureKit). `screenRecordingAllowed`: default `CGPreflightScreenCaptureAccess`.
    public init(encodeQueue: DispatchQueue, options: Options = Options(), makeAudioSource: AudioSourceMaker? = nil,
                windowOwner: WindowOwnerLookup? = nil, captureIsReduced: CaptureReductionLookup? = nil,
                clock: (@Sendable () -> UInt64)? = nil, overviewCapturer: (any OverviewCapturing)? = nil,
                screenRecordingAllowed: (@MainActor () -> Bool)? = nil) {
        self.encodeQueue = encodeQueue
        self.options = options
        self.makeAudioSource = makeAudioSource
        self.windowOwner = windowOwner ?? Self.cgWindowOwner
        self.captureIsReduced = captureIsReduced
        self.clock = clock ?? { MonotonicClock.nowUS }
        self.overviewCapturer = overviewCapturer
        self.screenRecordingAllowed = screenRecordingAllowed
    }

    deinit {
        stateTimer?.cancel()
        leaseTimer?.cancel()
    }

    /// Loads AAC-ELD in the background now (`AudioPipeline.prepare`): the first encoder of a process pays for the
    /// codec's load, up to seconds on a loaded Mac. `DarkoHost` calls this at launch. Any thread.
    public static func warmUpAudio() {
        AudioPipeline().prepare()
    }

    // MARK: - Readings (any thread)

    /// The fidelity the Viewer asked for (hybrid until it says otherwise).
    public var fidelity: DarkoFidelitySet { shared.withLockUnchecked { $0.fidelity } }
    /// The knobs in force (the relay ceiling included).
    public var knobs: HostFidelityKnobs { shared.withLockUnchecked { $0.knobs } }
    /// The Viewer spoke darko-display's extension this session (`EXT_HELLO` or any valid sub-op).
    public var viewerSpeaksDarko: Bool { shared.withLockUnchecked { $0.viewerSpeaksDarko } }
    public var viewerHello: DarkoExtHello? { shared.withLockUnchecked { $0.viewerHello } }
    /// The features in force: the Viewer's `EXT_HELLO` and `options.features` (none before its `EXT_HELLO`).
    public var activeFeatures: DarkoFeatures { shared.withLockUnchecked { $0.activeFeatures } }
    /// The connection's packet path is relayed, so `options.relayedCeiling` caps Hybrid and Compressed.
    public var isRelayedPath: Bool { shared.withLockUnchecked { $0.relayed } }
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
    /// INPUT the lease gate dropped, by reason (all sessions).
    public var inputDropReasons: [HostInputDropReason: Int] { shared.withLockUnchecked { $0.inputDrops } }
    /// The lease gate now (nil without the feature in force).
    public var inputLeaseStatus: InputLeaseStatus? { shared.withLockUnchecked { $0.leaseStatus } }
    /// The session's audio sender (nil between sessions).
    public var audioSender: AudioStreamSender? { shared.withLockUnchecked { $0.sender } }
    /// The session's bulk-stream pacer (nil between sessions).
    public var bulkPacer: DarkoStreamBulkPacer? { shared.withLockUnchecked { $0.pacer } }
    /// Every line this session logs (also to os.Logger, subsystem "darko.engine"). Any thread. Never a password, nor
    /// its length.
    public var onLog: (@Sendable (String) -> Void)? {
        get { shared.withLockUnchecked { $0.onLog } }
        set { shared.withLockUnchecked { $0.onLog = newValue } }
    }

    private func say(_ line: String) {
        Self.log.info("\(line, privacy: .public)")
        shared.withLockUnchecked { $0.onLog }?(line)
    }

    /// The knobs for `set`, capped by `ceiling` on a relayed path in Hybrid and Compressed (each cap the stricter of
    /// the two). Strict Lossless is never capped: the person chose exact pixels over the relay's quota.
    public static func knobs(for set: DarkoFidelitySet, relayed: Bool, ceiling: CompressedParams?) -> HostFidelityKnobs {
        var k = HostFidelityKnobs.knobs(for: set)
        guard relayed, let ceiling, set.mode != .strictLossless else { return k }
        if ceiling.maxVideoKbps > 0 { k.encoderCeilingKbps = min(k.encoderCeilingKbps ?? .max, ceiling.maxVideoKbps) }
        if ceiling.maxTileKbps > 0 { k.tileCapKbps = min(k.tileCapKbps ?? .max, ceiling.maxTileKbps) }
        return k
    }

    /// A new connection in `s`, on `stream`: its audio sender and bulk pacer, and the knobs for its path.
    private func adopt(_ s: inout Shared, stream: any DarkoStreamTransport) {
        s.connection &+= 1
        s.resetConnection()
        s.stream = stream
        s.sender = AudioStreamSender(stream: stream)
        s.relayed = stream.pathInfo.route == .relayed
        s.knobs = Self.knobs(for: s.fidelity, relayed: s.relayed, ceiling: options.relayedCeiling)
        let connection = s.connection
        s.pacer = DarkoStreamBulkPacer(interval: options.overviewChunkIntervalSeconds,
                                       send: { [weak stream] data in stream?.sendDarkoBulkStream(data) },
                                       onAbort: { [weak self] seq, displayID in
                                           self?.sendExtension(.overviewState(DarkoOverviewState(
                                               seq: seq, displayID: displayID, status: .failed)), connection: connection)
                                       })
    }

    /// `message` to the Viewer through the engine of `connection` (any thread; the send runs on the engine queue).
    private func sendExtension(_ message: DarkoExtMessage, connection: UInt64) {
        encodeQueue.async { [weak self] in
            guard let self, self.engineConnection == connection, let engine = self.engine else { return }
            engine.sendDarkoExtension(sub: message.sub, body: message.encodePayload())
        }
    }

    // MARK: - Engine queue

    /// For each engine the Host builds, on the engine queue before its `start()`. `baseRateLimit`: the Host's own
    /// bandwidth setting (nil: the engine's `rateLimit` as the Host set it). `injectSyntheticRelease`: the Host's
    /// `HostControls.injectSyntheticRelease` (nil: through the engine's `onInput`). `requestScaleChange`: the Host's
    /// `HostControls.setCaptureScale` (main actor; nil = native).
    public func configure(engine: HostEngine, transport: QUICTransport, baseRateLimit: RateLimit? = nil,
                          injectSyntheticRelease: SyntheticReleaseInjector? = nil,
                          requestScaleChange: @escaping @MainActor @Sendable (Int?) -> Void) {
        let rtt: LinkRTTLookup = { [weak transport] in
            guard let r = transport?.transportRTT else { return nil }
            return (r.smoothedUS, r.smoothedUS > r.minUS ? r.smoothedUS - r.minUS : 0)
        }
        configure(engine: engine, darkoStream: transport, peer: DarkoPeer(transport: transport),
                  baseRateLimit: baseRateLimit, linkRTT: rtt, injectSyntheticRelease: injectSyntheticRelease,
                  requestScaleChange: requestScaleChange)
    }

    /// `configure` with any darko stream (tests use a stand-in). `peer` is used only when no `sessionBegan` came
    /// for this stream.
    public func configure(engine: HostEngine, darkoStream: any DarkoStreamTransport, peer: DarkoPeer = DarkoPeer(),
                          baseRateLimit: RateLimit? = nil, linkRTT: LinkRTTLookup? = nil,
                          injectSyntheticRelease: SyntheticReleaseInjector? = nil,
                          requestScaleChange: @escaping @MainActor @Sendable (Int?) -> Void) {
        dispatchPrecondition(condition: .onQueue(encodeQueue))
        let width = engine.grid.width, height = engine.grid.height
        let relayed = darkoStream.pathInfo.route == .relayed
        let (connection, adopted, knobs) = shared.withLockUnchecked { s -> (UInt64, Bool, HostFidelityKnobs) in
            var adopted = false
            if s.stream !== darkoStream {
                // No `sessionBegan` for this stream: adopt it here (its audio sink is set on main).
                s.pacer?.close()
                adopt(&s, stream: darkoStream)
                adopted = true
            }
            if s.relayed != relayed {
                s.relayed = relayed
                s.knobs = Self.knobs(for: s.fidelity, relayed: relayed, ceiling: options.relayedCeiling)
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
        injectRelease = injectSyntheticRelease
        self.linkRTT = linkRTT
        if engineConnection != connection {
            pendingState = nil
            ceilingEncoders.removeAll()
            stopInputLease(releasing: false)
        } else if leaseGate != nil {
            // An in-session rebuild: every token the old engine's Viewer holds stops counting. The new engine sends
            // the next lease once it is up (the heartbeat; its HELLO's `EXT_HELLO` answer too).
            invalidateOnEncodeQueue(.reconnect, sendLease: false)
        }
        self.engine = engine
        engineConnection = connection
        self.baseRateLimit = baseRateLimit ?? engine.rateLimit
        engine.extraHelloCaps |= DarkoWire.capsBit
        engine.onDarkoExtension = { [weak self, weak engine] sub, body in
            guard let self, let engine else { return }
            self.received(sub: sub, body: body, engine: engine)
        }
        engine.onFilterInput = { [weak self, weak engine] kind, x, y, a, b in
            guard let self else { return true }
            return self.filterInput(kind: kind, x: x, y: y, a: a, b: b, engine: engine)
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
    /// ceiling in force (none outside Compressed and a relayed Hybrid), so a later `FIDELITY_SET` reaches it live.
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
            let isUnlock = sub == DarkoWire.Sub.unlockRequest
            shared.withLockUnchecked { s in
                s.counters.malformedExtensions += 1
                if isUnlock { s.counters.malformedUnlockRequests += 1 }
            }
            // An UNLOCK_REQUEST's length would tell the password's: never logged.
            say(isUnlock ? "darko: malformed UNLOCK_REQUEST dropped"
                         : "darko: malformed DARKO_EXT sub \(sub) (\(body.count) B) dropped")
            return
        }
        let connection = shared.withLockUnchecked { s -> UInt64 in
            s.counters.extensionsReceived += 1
            return s.connection
        }
        switch message {
        case .extHello(let hello):
            viewerSaidHello(hello, engine: engine)
        case .fidelitySet(let set):
            applyFidelity(set, engine: engine)
        case .audioSet(let request):
            shared.withLockUnchecked { s in
                s.viewerSpeaksDarko = true
                s.audioRequest = request
            }
            onMain { $0.audioRequested(connection: connection) }
        case .inputStamp(let stamp):
            guard leaseGate != nil else { return }
            leaseGate?.stageStamp(stamp)
        case .inputResync(let resync):
            resyncReceived(resync, engine: engine)
        case .inputLeaseAck(let ack):
            leaseAckReceived(ack)
        case .unlockRequest(let request):
            // One owner from here, wiped once answered (`UnlockRequestBox`).
            let box = UnlockRequestBox(request)
            onMain { $0.unlockRequested(box, connection: connection) }
        case .overviewRequest(let request):
            onMain { $0.overviewRequested(request, connection: connection) }
        case .overviewCancel(let cancel):
            shared.withLockUnchecked { $0.pacer }?.cancel(seq: cancel.seq)
            onMain { $0.overviewCancelled(cancel, connection: connection) }
        case .windowAaSet(let set):
            onMain { $0.windowAaRequested(set, connection: connection) }
        case .fidelityState, .audioState, .lockState, .unlockResult, .overviewState, .windowAaState, .windowAaCaps,
             .inputLease, .inputResyncAck, .unknown:
            break   // Host → Viewer messages, or a newer Viewer's: ignored
        }
    }

    private func onMain(_ body: @escaping @MainActor @Sendable (DarkoHostSession) -> Void) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                body(self)
            }
        }
    }

    /// `EXT_HELLO` (engine queue): the answer at once, ahead of HELLO_OK's reply; then the lease, if in force.
    private func viewerSaidHello(_ hello: DarkoExtHello, engine: HostEngine) {
        let active = options.features.intersection(hello.features)
        let connection = shared.withLockUnchecked { s -> UInt64 in
            s.viewerSpeaksDarko = true
            s.viewerHello = hello
            s.activeFeatures = active
            // Every (re-)HELLO's answer: the state goes again, whatever was sent to the last engine.
            s.lastFidelityState = nil
            s.lastAudioState = nil
            return s.connection
        }
        let reply = DarkoExtMessage.extHello(DarkoExtHello(features: options.features,
                                                           codecs: [DarkoWire.Codec.aacELD]))
        engine.sendDarkoExtension(sub: reply.sub, body: reply.encodePayload())
        if active.contains(.inputLease) {
            if leaseGate == nil {
                leaseGate = HostInputLeaseGate(heartbeatMs: options.inputLeaseHeartbeatMs)
                say("darko: input lease on (\(options.inputLeaseHeartbeatMs) ms heartbeat)")
            }
            sendLease(engine)
            startLeaseTimer()
        } else {
            stopInputLease(releasing: true)
        }
        onMain { $0.viewerSaidHello(connection: connection) }
    }

    /// Compressed's caps where a Viewer's `FIDELITY_SET` leaves them automatic (0): `CompressedParams.default` (3.5
    /// Mbit/s of video, 1.5 Mbit/s of tiles, a 75 % capture, video held), the same as
    /// `DarkoViewerSession.compressedDefaults`. Compressed is for thin links, and an automatic cap is none at all.
    public static let compressedDefaults = CompressedParams.default

    /// `params` with each automatic (0) cap replaced by `compressedDefaults`'; all-automatic parameters are
    /// `compressedDefaults` whole (video held too). A capture scale of 100 stays native.
    public static func compressedParamsWithFloor(_ params: CompressedParams) -> CompressedParams {
        let d = compressedDefaults
        guard params != .automatic else { return d }
        return CompressedParams(maxVideoKbps: params.maxVideoKbps > 0 ? params.maxVideoKbps : d.maxVideoKbps,
                                maxTileKbps: params.maxTileKbps > 0 ? params.maxTileKbps : d.maxTileKbps,
                                captureScalePct: params.captureScalePct > 0 ? params.captureScalePct
                                    : d.captureScalePct,
                                holdVideo: params.holdVideo)
    }

    /// `FIDELITY_SET` (engine queue): the knobs at once, the state at once, the capture scale on main. Compressed
    /// always caps (`compressedParamsWithFloor`), whatever the Viewer sent.
    private func applyFidelity(_ request: DarkoFidelitySet, engine: HostEngine) {
        let set = request.mode == .compressed
            ? DarkoFidelitySet(mode: .compressed, params: Self.compressedParamsWithFloor(request.params))
            : DarkoFidelitySet(mode: request.mode)
        let ceiling = options.relayedCeiling
        let (connection, knobs) = shared.withLockUnchecked { s -> (UInt64, HostFidelityKnobs) in
            s.viewerSpeaksDarko = true
            s.fidelity = set
            s.knobs = Self.knobs(for: set, relayed: s.relayed, ceiling: ceiling)
            s.counters.fidelitySetsApplied += 1
            return (s.connection, s.knobs)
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

    /// The packet path now (engine queue, at every state poll): on a change between relayed and direct, the knobs
    /// with or without the relay ceiling.
    private func checkPath(engine: HostEngine) {
        guard let stream = shared.withLockUnchecked({ $0.stream }) else { return }
        let relayed = stream.pathInfo.route == .relayed
        let ceiling = options.relayedCeiling
        let changed = shared.withLockUnchecked { s -> HostFidelityKnobs? in
            guard s.relayed != relayed, s.connection == engineConnection else { return nil }
            s.relayed = relayed
            s.knobs = Self.knobs(for: s.fidelity, relayed: relayed, ceiling: ceiling)
            s.counters.relayCeilingChanges += 1
            return s.knobs
        }
        guard let changed else { return }
        apply(changed, to: engine)
        say("darko: packet path \(relayed ? "relayed: relay ceiling on" : "direct: relay ceiling off")")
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
        if let engine { checkPath(engine: engine) }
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
        stopInputLease(releasing: true)
        engine = nil
        ceilingEncoders.removeAll()
    }

    private func installStreamReset(_ stream: any DarkoStreamTransport) {
        let (sender, pacer) = shared.withLockUnchecked { ($0.sender, $0.pacer) }
        // On the transport's own queue: the transport is running by now (`sessionBegan` comes at `.ready`).
        if let sender { stream.setOnDarkoStreamReset { [weak sender] in sender?.streamDidReset() } }
        if let pacer { stream.setOnDarkoBulkStreamReset { [weak pacer] in pacer?.streamDidReset() } }
    }

    // MARK: - Input freshness lease (engine queue)

    /// `HostEngine.onFilterInput`: agent input passes untouched; without the lease, everything passes; with it, the
    /// gate decides, and a drop injects the releases it hands back, synchronously, before returning false.
    private func filterInput(kind: UInt8, x: Int32, y: Int32, a: Int32, b: Int32, engine: HostEngine?) -> Bool {
        if kind & DarkoInputKind.agentFlag != 0 {
            shared.withLockUnchecked { $0.counters.agentInputsPassed += 1 }
            return true
        }
        guard var gate = leaseGate else { return true }
        let decision = gate.evaluateInput(kind: kind, x: Int(x), y: Int(y), a: Int(a), b: Int(b), nowUS: clock())
        leaseGate = gate
        switch decision {
        case .allow:
            shared.withLockUnchecked { s in
                s.counters.inputsAdmitted += 1
                s.leaseStatus = Self.status(gate)
            }
            return true
        case let .drop(reason, releases):
            shared.withLockUnchecked { s in
                s.counters.inputsRefused += 1
                s.inputDrops[reason, default: 0] += 1
            }
            inject(releases, engine: engine)
            publishLeaseStatus()
            return false
        }
    }

    /// `INPUT_RESYNC` (engine queue): the Viewer holds nothing now, so whatever this session still has down is let
    /// go of; then the lease the gate hands back, at once, and, when accepted, the `INPUT_RESYNC_ACK` that reopens
    /// the Viewer, right behind it on the ordered stream. A resync whose token aged out gets the new generation's
    /// lease and no ack.
    private func resyncReceived(_ resync: DarkoInputResync, engine: HostEngine) {
        guard var gate = leaseGate else { return }
        let outcome = gate.acceptResync(resync, nowUS: clock())
        leaseGate = gate
        inject(outcome.syntheticReleases, engine: engine)
        if case .accepted = outcome {
            shared.withLockUnchecked { $0.counters.inputResyncsAccepted += 1 }
        } else if case .restarted = outcome {
            shared.withLockUnchecked { $0.counters.inputResyncsRestarted += 1 }
            say("darko: input generation \(gate.generation) (stale resync)")
        }
        if let lease = outcome.lease { send(lease, engine: engine) }
        if let ack = outcome.ack {
            let message = DarkoExtMessage.inputResyncAck(ack)
            engine.sendDarkoExtension(sub: message.sub, body: message.encodePayload())
            shared.withLockUnchecked { $0.counters.inputResyncAcksSent += 1 }
        }
        publishLeaseStatus()
    }

    /// `INPUT_LEASE_ACK` (engine queue): the Viewer's echo, which keeps the held-input watchdog quiet.
    private func leaseAckReceived(_ ack: DarkoInputLeaseAck) {
        guard var gate = leaseGate else { return }
        let valid = gate.noteLeaseAck(ack, nowUS: clock())
        leaseGate = gate
        shared.withLockUnchecked { s in
            s.counters.inputLeaseAcksReceived += 1
            if valid { s.counters.inputLeaseAcksValid += 1 }
        }
    }

    /// One heartbeat now (engine queue): the held-input watchdog, then `INPUT_LEASE`. The timer calls it every
    /// `inputLeaseHeartbeatMs`; with `inputLeaseAutoHeartbeat` off, tests call it themselves.
    public func heartbeatInputLease() {
        dispatchPrecondition(condition: .onQueue(encodeQueue))
        guard let engine else { return }
        leaseTick(engine)
    }

    /// The heartbeat (engine queue). While this session holds a button or key and the Viewer has echoed nothing
    /// fresh for the age limit, its own up cannot come in time: the generation expires, what this session held is
    /// let go of here and now, and the new generation's lease goes in place of the heartbeat's.
    private func leaseTick(_ engine: HostEngine) {
        guard var gate = leaseGate else { return }
        guard let expiry = gate.checkHeldInputDeadline(nowUS: clock()) else {
            sendLease(engine)
            return
        }
        leaseGate = gate
        shared.withLockUnchecked { s in
            s.counters.heldInputDeadlinesExpired += 1
            s.counters.inputGenerationsInvalidated += 1
        }
        inject(expiry.syntheticReleases, engine: engine)
        say("darko: input generation \(gate.generation) (held input, Viewer silent past \(gate.maxAgeMs) ms)")
        if engine.state == .helloSent || engine.state == .running { send(expiry.lease, engine: engine) }
        publishLeaseStatus()
    }

    /// Every token outstanding stops counting (display or window switch, engine rebuild, wake, blackout): what this
    /// session holds is let go of, and a new generation's lease goes at once. Any thread; the work runs on the
    /// engine queue. Without the lease in force, nothing.
    public func invalidateInputGeneration(reason: HostInputLeaseGate.InvalidationReason) {
        encodeQueue.async { [weak self] in self?.invalidateOnEncodeQueue(reason, sendLease: true) }
    }

    private func invalidateOnEncodeQueue(_ reason: HostInputLeaseGate.InvalidationReason, sendLease send: Bool) {
        guard var gate = leaseGate else { return }
        let releases = gate.invalidateGeneration(reason: reason)
        leaseGate = gate
        shared.withLockUnchecked { $0.counters.inputGenerationsInvalidated += 1 }
        inject(releases, engine: engine)
        say("darko: input generation \(gate.generation) (\(reason))")
        if send, let engine { sendLease(engine) } else { publishLeaseStatus() }
    }

    private func sendLease(_ engine: HostEngine) {
        guard var gate = leaseGate, engine.state == .helloSent || engine.state == .running else { return }
        if let link = linkRTT?() { gate.updateLinkEstimate(rttUS: link.rttUS, jitterUS: link.jitterUS) }
        let lease = gate.issueLease(nowUS: clock())
        leaseGate = gate
        send(lease, engine: engine)
        publishLeaseStatus()
    }

    private func send(_ lease: DarkoInputLease, engine: HostEngine) {
        let message = DarkoExtMessage.inputLease(lease)
        engine.sendDarkoExtension(sub: message.sub, body: message.encodePayload())
        shared.withLockUnchecked { $0.counters.inputLeasesSent += 1 }
    }

    private func startLeaseTimer() {
        guard options.inputLeaseAutoHeartbeat, leaseTimer == nil, let gate = leaseGate else { return }
        let ms = Int(gate.heartbeatMs)
        let timer = DispatchSource.makeTimerSource(queue: encodeQueue)
        timer.schedule(deadline: .now() + .milliseconds(ms), repeating: .milliseconds(ms), leeway: .milliseconds(5))
        let connection = engineConnection
        timer.setEventHandler { [weak self] in
            guard let self, self.engineConnection == connection, let engine = self.engine else { return }
            self.leaseTick(engine)
        }
        timer.resume()
        leaseTimer = timer
    }

    /// The lease ends (session end, or a Viewer without it): with `releasing`, whatever this session holds is let go.
    private func stopInputLease(releasing: Bool) {
        leaseTimer?.cancel()
        leaseTimer = nil
        if releasing, var gate = leaseGate { inject(gate.releaseAll(), engine: engine) }
        leaseGate = nil
        shared.withLockUnchecked { $0.leaseStatus = nil }
    }

    /// The releases, in order, as the Host would inject the Viewer's own (engine queue, synchronously).
    private func inject(_ releases: [SyntheticRelease], engine: HostEngine?) {
        guard !releases.isEmpty else { return }
        shared.withLockUnchecked { $0.counters.syntheticReleasesInjected += releases.count }
        for r in releases {
            if let injectRelease {
                injectRelease(r.kind, Int32(clamping: r.x), Int32(clamping: r.y), Int32(clamping: r.a),
                              Int32(clamping: r.b))
            } else {
                engine?.onInput?(Int(r.kind), r.x, r.y, r.a, r.b)
            }
        }
    }

    private func publishLeaseStatus() {
        let status = leaseGate.map(Self.status)
        shared.withLockUnchecked { $0.leaseStatus = status }
    }

    private static func status(_ gate: HostInputLeaseGate) -> InputLeaseStatus {
        InputLeaseStatus(generation: gate.generation, awaitingResync: gate.awaitingResync, maxAgeMs: gate.maxAgeMs,
                         heldButtons: gate.heldButtons, heldKeys: gate.heldKeys)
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
            s.pacer?.close()
            adopt(&s, stream: darkoStream)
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
        lastLockState = nil
        lastWindowAaCapsSent = nil
        pipeline.sink = shared.withLockUnchecked { $0.sender }
        startLockMonitorIfNeeded()
        // The sound's first source waits for the capture target to settle (at most one debounce): an AUDIO_SET at
        // the handshake would otherwise start one SCStream for the old target and another 400 ms later.
        awaitingFirstTarget = true
        firstTargetGrace?.cancel()
        let delay = options.captureTargetDebounceSeconds
        firstTargetGrace = Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, let self, self.awaitingFirstTarget,
                  self.shared.withLockUnchecked({ $0.connection }) == connection else { return }
            self.awaitingFirstTarget = false
            self.reevaluateAudio()
        }
        say("darko: session began (\(peer.isAgent ? "agent" : "viewer")\(peer.isLoopback ? ", this Mac" : ""))")
    }

    /// That session ended (main): no more sound, nothing more sent, the engine released.
    @MainActor
    public func sessionEnded() {
        guard sessionActive else { return }
        sessionActive = false
        let (sender, pacer) = shared.withLockUnchecked { s -> (AudioStreamSender?, DarkoStreamBulkPacer?) in
            let ended = (s.sender, s.pacer)
            s.connection &+= 1
            s.resetConnection()
            return ended
        }
        sender?.close()
        pacer?.close()
        thumbnailerStorage?.reset()
        targetDebounce?.cancel()
        targetDebounce = nil
        targetPending = false
        firstTargetGrace?.cancel()
        firstTargetGrace = nil
        awaitingFirstTarget = false
        ownerRetry?.cancel()
        ownerRetry = nil
        stopLockPoll()
        lastLockState = nil
        lastWindowAaCapsSent = nil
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
    /// change has held for `captureTargetDebounceSeconds`. `awaitingWindowSelection`: the Host waits for the person
    /// to pick a window (single-window mode's `choosingWindow`): no sound of the shared content until one is.
    /// A window or display switch starts a new input generation at once.
    @MainActor
    public func captureTargetChanged(windowID: UInt32, sharedDisplayID: CGDirectDisplayID?,
                                     virtualDisplayID: CGDirectDisplayID?, awaitingWindowSelection: Bool = false) {
        let new = CaptureTarget(windowID: windowID, sharedDisplayID: sharedDisplayID, virtualDisplayID: virtualDisplayID,
                                awaitingWindowSelection: awaitingWindowSelection && windowID == 0)
        guard new != target else { return }
        let old = target
        target = new
        if sessionActive {
            if new.windowID != old.windowID {
                invalidateInputGeneration(reason: .windowSwitch)
            } else if new.sharedDisplayID != old.sharedDisplayID {
                invalidateInputGeneration(reason: .displaySwitch)
            }
        }
        targetDebounce?.cancel()
        targetPending = true
        let delay = options.captureTargetDebounceSeconds
        targetDebounce = Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, let self else { return }
            self.targetPending = false
            self.awaitingFirstTarget = false
            self.reevaluateAudio()
        }
    }

    /// The screen locked or unlocked (main). `ScreenLockMonitor` reports it unless `watchesScreenLock` is off.
    @MainActor
    public func screenLockChanged(_ locked: Bool) {
        guard locked != screenLocked else { return }
        screenLocked = locked
        if locked { fallbackLockEpoch = fallbackLockEpoch == .max ? 1 : fallbackLockEpoch + 1 }
        unlockServiceStorage?.lockChanged(locked: locked)
        reevaluateAudio()
        publishLockState()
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

    /// The Viewer's `EXT_HELLO` was answered (main): the states that follow it.
    @MainActor
    private func viewerSaidHello(connection: UInt64) {
        guard sessionActive, shared.withLockUnchecked({ $0.connection }) == connection else { return }
        publishAudioState()
        lastLockState = nil
        publishLockState()
        lastWindowAaCapsSent = nil
        publishWindowAaCaps()
    }

    @MainActor
    private func audioRequested(connection: UInt64) {
        guard shared.withLockUnchecked({ $0.connection }) == connection else { return }
        // The target settling (or the session's first grace) evaluates it: one source, not two in a row.
        guard !targetPending, !awaitingFirstTarget else { return }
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
                                       isAgentPeer: peer.isAgent, isLoopbackPeer: peer.isLoopback,
                                       awaitingWindowSelection: target.awaitingWindowSelection)
        let d = AudioSourcePolicy.decide(inputs, testTone: options.testTone, loopback: options.loopbackRule,
                                         viewerBundleIDs: options.viewerBundleIDs)
        decision = d
        pipeline.follow(d.key ?? .none, reason: d.reason, make: sourceMaker(for: d))
        publishAudioState()
        retryWindowOwnerIfUnknown(d)
    }

    /// No sound while the shared window's app is unknown (never the whole Mac's): look its owner up again shortly,
    /// until it is known or the target, the request or the session changes (main).
    @MainActor
    private func retryWindowOwnerIfUnknown(_ d: AudioSourceDecision) {
        ownerRetry?.cancel()
        ownerRetry = nil
        guard d.reason == AudioSourcePolicy.windowAppUnknownReason else { return }
        let waiting = target
        let delay = max(options.windowOwnerRetrySeconds, 0.05)
        ownerRetry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.target == waiting else { return }
            self.reevaluateAudio()
        }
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
        sendExtension(.audioState(state), connection: connection)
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

    /// The session's connection, if a session is up and its Viewer speaks darko with `feature` in force (main).
    @MainActor
    private func liveConnection(with feature: DarkoFeatures) -> UInt64? {
        guard sessionActive else { return nil }
        return shared.withLockUnchecked { s in
            s.viewerSpeaksDarko && s.activeFeatures.contains(feature) ? s.connection : nil
        }
    }

    @MainActor
    private func isCurrent(_ connection: UInt64) -> Bool {
        sessionActive && shared.withLockUnchecked { $0.connection } == connection
    }

    // MARK: - Auto-Unlock (main)

    /// The Host's Auto-Unlock (nil: `LOCK_STATE` still says locked or not, but never `canUnlock`, and every
    /// `UNLOCK_REQUEST` is `unavailable`). Set once at launch (`DarkoHostExtension.hostDidLaunch`).
    @MainActor
    public var unlockService: HostUnlockService? {
        get { unlockServiceStorage }
        set {
            unlockServiceStorage = newValue
            publishLockState()
        }
    }

    /// The `LOCK_STATE` last sent this session.
    @MainActor
    public var lastSentLockState: DarkoLockState? { lastLockState }

    @MainActor
    private func currentLockState() -> DarkoLockState {
        if let unlockServiceStorage { return unlockServiceStorage.lockState(for: peer) }
        return DarkoLockState(epoch: fallbackLockEpoch, state: screenLocked ? .locked : .unlocked, canUnlock: false,
                              reason: .disabledOnHost)
    }

    /// `LOCK_STATE` when it changed (main): after `EXT_HELLO`, at each lock change, after each unlock attempt, and
    /// while locked every `lockPollSeconds` (the password field's readiness, the rate limiter's cooldown).
    @MainActor
    private func publishLockState() {
        guard let connection = liveConnection(with: .autoUnlock) else {
            stopLockPoll()
            return
        }
        let state = currentLockState()
        if state.state == .unlocked { stopLockPoll() } else { startLockPoll() }
        guard state != lastLockState else { return }
        lastLockState = state
        shared.withLockUnchecked { $0.counters.lockStatesSent += 1 }
        sendExtension(.lockState(state), connection: connection)
    }

    @MainActor
    private func startLockPoll() {
        guard lockPoll == nil else { return }
        let every = max(options.lockPollSeconds, 0.05)
        lockPoll = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(every))
                guard !Task.isCancelled, let self else { return }
                self.publishLockState()
            }
        }
    }

    @MainActor
    private func stopLockPoll() {
        lockPoll?.cancel()
        lockPoll = nil
    }

    /// One `UNLOCK_REQUEST` (main). Its password is wiped once answered, and never logged, nor its length.
    @MainActor
    private func unlockRequested(_ box: UnlockRequestBox, connection: UInt64) {
        guard isCurrent(connection) else { return box.wipe() }
        let id = box.request.requestID, requestEpoch = box.request.epoch
        guard liveConnection(with: .autoUnlock) == connection, let service = unlockServiceStorage else {
            box.wipe()
            sendUnlockResult(DarkoUnlockResult(requestID: id, epoch: requestEpoch, result: .unavailable),
                             connection: connection)
            return
        }
        say("darko: unlock request \(id) for lock \(requestEpoch)")
        let peer = peer
        Task { @MainActor [weak self] in
            await service.handle(box, peer: peer) { result in
                self?.sendUnlockResult(result, connection: connection)
            }
            self?.publishLockState()
        }
    }

    @MainActor
    private func sendUnlockResult(_ result: DarkoUnlockResult, connection: UInt64) {
        guard isCurrent(connection) else { return }
        say("darko: unlock request \(result.requestID): \(result.result)")
        shared.withLockUnchecked { $0.counters.unlockResultsSent += 1 }
        sendExtension(.unlockResult(result), connection: connection)
    }

    // MARK: - All Screens (main)

    /// All Screens' capture rounds (made on first use).
    @MainActor
    public var thumbnailer: OverviewThumbnailer {
        if let t = thumbnailerStorage { return t }
        let t = OverviewThumbnailer(capturer: overviewCapturer ?? ScreenCaptureOverviewCapturer(),
                                    screenRecordingAllowed: screenRecordingAllowed ?? { CGPreflightScreenCaptureAccess() })
        t.isLocked = { [weak self] in self?.screenLocked ?? false }
        t.excludedDisplayIDs = { [weak self] in
            guard let self else { return [] }
            var ids: Set<UInt32> = []
            if let virtual = self.target.virtualDisplayID { ids.insert(UInt32(virtual)) }
            if let stage = self.windowAaCapsStorage?.stageDisplayID, stage != 0 { ids.insert(stage) }
            return ids
        }
        thumbnailerStorage = t
        return t
    }

    @MainActor
    private func overviewRequested(_ request: DarkoOverviewRequest, connection: UInt64) {
        guard isCurrent(connection) else { return }
        guard liveConnection(with: .overview) == connection else {
            sendOverviewState(DarkoOverviewState(seq: request.seq, displayID: request.displayID, status: .notOffered),
                              connection: connection)
            return
        }
        thumbnailer.request(request) { [weak self] seq, displayID, status, chunks in
            guard let self, self.isCurrent(connection) else { return }
            self.sendOverviewState(DarkoOverviewState(seq: seq, displayID: displayID, status: status,
                                                      totalBytes: status == .sending ? chunks.first?.totalBytes ?? 0
                                                          : 0), connection: connection)
            // The chunks go on the bulk stream only, paced; never on the audio's darko stream.
            if status == .sending { self.shared.withLockUnchecked { $0.pacer }?.enqueue(chunks) }
        }
    }

    @MainActor
    private func overviewCancelled(_ cancel: DarkoOverviewCancel, connection: UInt64) {
        guard isCurrent(connection) else { return }
        thumbnailerStorage?.cancel(seq: cancel.seq)
    }

    @MainActor
    private func sendOverviewState(_ state: DarkoOverviewState, connection: UInt64) {
        shared.withLockUnchecked { $0.counters.overviewStatesSent += 1 }
        sendExtension(.overviewState(state), connection: connection)
    }

    // MARK: - Per-window Aa (main)

    /// The Host app's resizer (`SillWindowResize`, behind the app's glue): one `WINDOW_AA_SET` for the shared window
    /// in, the window's state after it out (`WINDOW_AA_STATE`, sent as returned, with the request's `seq`). Nil: every
    /// request is `refused`. A request for a window that isn't the one shared is `notShared` without asking.
    @MainActor
    public var onWindowAaSet: (@MainActor (DarkoWindowAaSet) async -> DarkoWindowAaState)? {
        get { windowAaHandler }
        set { windowAaHandler = newValue }
    }

    /// The Host's per-window Aa capabilities (Accessibility, the stage display): sent after each `EXT_HELLO`, and
    /// now if they changed. Main.
    @MainActor
    public func sendWindowAaCaps(_ caps: DarkoWindowAaCaps) {
        windowAaCapsStorage = caps
        publishWindowAaCaps()
    }

    /// A `WINDOW_AA_STATE` the Host app has to report on its own (a restore that was pending finished, say). Main.
    @MainActor
    public func sendWindowAaState(_ state: DarkoWindowAaState) {
        guard let connection = liveConnection(with: .windowAa) else { return }
        sendWindowAaState(state, connection: connection)
    }

    @MainActor
    private func publishWindowAaCaps() {
        guard let connection = liveConnection(with: .windowAa), let caps = windowAaCapsStorage,
              caps != lastWindowAaCapsSent else { return }
        lastWindowAaCapsSent = caps
        shared.withLockUnchecked { $0.counters.windowAaCapsSent += 1 }
        sendExtension(.windowAaCaps(caps), connection: connection)
    }

    @MainActor
    private func windowAaRequested(_ set: DarkoWindowAaSet, connection: UInt64) {
        guard isCurrent(connection), liveConnection(with: .windowAa) == connection else { return }
        func answer(_ status: WindowAaStatus) {
            sendWindowAaState(DarkoWindowAaState(seq: set.seq, windowID: set.windowID, status: status,
                                                 appliedAaX100: 0, actualWidth: 0, actualHeight: 0),
                              connection: connection)
        }
        guard target.windowID != 0, set.windowID == target.windowID else { return answer(.notShared) }
        guard let handler = windowAaHandler else { return answer(.refused) }
        Task { @MainActor [weak self] in
            var state = await handler(set)
            state.seq = set.seq
            guard let self, self.isCurrent(connection) else { return }
            self.sendWindowAaState(state, connection: connection)
        }
    }

    @MainActor
    private func sendWindowAaState(_ state: DarkoWindowAaState, connection: UInt64) {
        shared.withLockUnchecked { $0.counters.windowAaStatesSent += 1 }
        sendExtension(.windowAaState(state), connection: connection)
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
    /// A headless Glass Act agent (no sound for agents; never an unlock).
    public var isAgent: Bool
    /// The Viewer runs on this Mac.
    public var isLoopback: Bool
    public var address: String
    /// The peer's key fingerprint ("" when it presented none): the unlock rate limiter's key.
    public var fingerprint: String
    /// A view-only key (the Host's approvals): never an unlock.
    public var isViewOnly: Bool

    public init(isAgent: Bool = false, isLoopback: Bool = false, address: String = "", fingerprint: String = "",
                isViewOnly: Bool = false) {
        self.isAgent = isAgent
        self.isLoopback = isLoopback
        self.address = address
        self.fingerprint = fingerprint
        self.isViewOnly = isViewOnly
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
                  address: address, fingerprint: peerCertificate?.fingerprint ?? "")
    }
}

private struct WeakCeilingEncoder {
    weak var encoder: BitrateCeilingEncoder?
}
#endif
