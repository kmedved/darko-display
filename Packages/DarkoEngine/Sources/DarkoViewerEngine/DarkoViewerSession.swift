// DarkoEngine — the Viewer side of darko-display's extensions: the fidelity mode, the Mac's sound, Auto-Unlock, All
// Screens, per-window Aa, the input freshness lease, the Mac's menu bar, the Privacy Curtain, stopping an agent,
// opening an app, typing composed text, this device as the Mac's microphone and Picture in Picture's sound, for
// DarkoViewer (Mac) and DarkoDisplay (iOS).

import Foundation
public import Observation
public import GlassActCore
public import GlassActSession
public import GlassActTransport
public import DarkoCore
import DarkoAudioWire
import DarkoAudioPlayout
import os

/// One Viewer's darko-display controls and state, across its connections (attach per dial, before
/// `controller.start()`; detach at its end).
///
/// On every HELLO (`ViewerEngine.onHello`, before the engine answers) a darko Host (`DarkoWire.capsBit`) gets
/// `EXT_HELLO`, `FIDELITY_SET` and `AUDIO_SET`, so the mode is in force before its first encode tick. What both sides
/// offer is in force (`activeFeatures`). A stock Glass Act Host gets nothing of ours: `StockHostFallbackPolicy` and the
/// picture's own rules (`shouldHidePictureUntilExactKeyframe`, `onStockHostNeedsTileOnlyReconnect`) stand in.
///
/// Main actor, observable for SwiftUI. Three things run off it:
/// - the engine's hooks, on the controller's queue (the **engine queue**), which hop here. An `INPUT_LEASE` is taken in
///   and echoed there at its arrival, so a busy main thread neither ages it nor holds its echo (`leaseArrivedOnQueue`);
///   the gate itself stays on main, and every read of it there first takes in the leases already here (`drainLeases`);
/// - the darko stream's bytes (`StreamPump`, under a lock), into the sound's output;
/// - the bulk stream's (`BulkPump`, on `bulkQueue`): nothing of the snapshots touches the audio's stream.
///
/// What the engine queue reads is under `shared`'s lock.
@MainActor
@Observable
public final class DarkoViewerSession {
    // MARK: Settings

    /// The fidelity mode. Changed live: `FIDELITY_SET` at once on a darko Host; on a stock Host, the fallback
    /// (and `needsReconnectForStockFallback` when it needs another dial).
    public var fidelityMode: FidelityMode { didSet { if fidelityMode != oldValue { fidelityChanged() } } }

    /// Hear the Mac (`AUDIO_SET` to the Host).
    public var audioEnabled: Bool { didSet { if audioEnabled != oldValue { audioChanged() } } }

    /// What to hear: what's shared, or the whole Mac.
    public var audioSource: AudioRequestSource { didSet { if audioSource != oldValue { audioChanged() } } }

    /// Mute here only, at once (the Host keeps sending, so unmuting is quick).
    public var audioMuted = false { didSet { if audioMuted != oldValue { playback?.setMuted(audioMuted) } } }
    public var isPlaybackMuted: Bool { audioMuted || microphoneMuted }
    private var microphoneMuted = false

    public func setMicrophoneMuted(_ on: Bool) {
        guard microphoneMuted != on else { return }
        microphoneMuted = on
        playback?.setMicrophoneMuted(on, userMuted: audioMuted)
    }

    /// What this Viewer offers in its `EXT_HELLO` (default: everything this build implements).
    private nonisolated let features: DarkoFeatures

    /// The clock the input lease reads (monotonic µs), on main and on the engine queue (a lease's arrival, main's
    /// liveness).
    private nonisolated let leaseClock: @Sendable () -> UInt64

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
    /// What the Host offers (its `EXT_HELLO`; none before it, and on a stock Host).
    public private(set) var hostFeatures: DarkoFeatures = []
    /// What is in force: the Host's and this Viewer's `features`.
    public private(set) var activeFeatures: DarkoFeatures = []
    /// The Host's last `FIDELITY_STATE`.
    public private(set) var fidelityState: FidelityState?
    /// The Host's last `AUDIO_STATE`.
    public private(set) var audioState: DarkoAudioState?
    /// The Host's last `LOCK_STATE`.
    public private(set) var lockState: DarkoLockState?
    /// The Host's per-window Aa capabilities (`WINDOW_AA_CAPS`).
    public private(set) var windowAaCaps: DarkoWindowAaCaps?
    /// The Host's last `WINDOW_AA_STATE`.
    public private(set) var windowAaState: DarkoWindowAaState?
    /// The Host's last `CURTAIN_STATE` (nil before any this connection).
    public private(set) var curtainState: DarkoCurtainState?
    /// The Host's last `AGENT_STATUS` (nil before any this connection).
    public private(set) var agentStatus: DarkoAgentStatus?
    @ObservationIgnored public var onAgentStatus: ((DarkoAgentStatus) -> Void)?
    /// The Host's last `REMOTE_MIC_CAPS` and `REMOTE_MIC_STATE` (nil before any this connection).
    public private(set) var remoteMicCaps: DarkoRemoteMicCaps?
    public private(set) var remoteMicState: DarkoRemoteMicState?
    /// A password field has the Mac's keyboard (`SECURE_INPUT_STATE`): composed text is refused.
    public private(set) var hostSecureInputActive = false
    /// Picture in Picture as the app last set it (`setPictureInPicture`): showing, and paused there.
    public private(set) var pictureInPictureActive = false
    public private(set) var pictureInPicturePaused = false
    /// The input lease closed the gate after it had been open (lease aged out, or the Host moved to a new
    /// generation): new presses, moves, scrolls and keys are dropped. Show `inputLeasePauseReason`.
    public private(set) var inputLeasePaused = false
    /// "Connection paused" (the lease aged out) or "Resyncing…" (a new generation); nil while not paused.
    public private(set) var inputLeasePauseReason: String?
    /// `inputLeasePauseReason` when the lease aged out at the highest age limit there is (a link whose round trip is
    /// past what remote input can work with).
    public static let tooSlowPauseReason = "Connection paused: the network is too slow for remote input"
    /// The lease gate admits input now (always true without `.inputLease` in force).
    public private(set) var inputLeaseOpen = true
    /// The sound's away: the path is WAN, ICE or relayed (`setAway`, or the controller's packet path).
    public private(set) var isAway = false
    /// On a stock Host, the current mode needs other video decoders than this dial's: reconnect to apply it.
    public private(set) var needsReconnectForStockFallback = false
    /// A lossless keyframe applied since the last HELLO.
    public private(set) var keyframeAppliedSinceHello = false
    /// No lossless keyframe within `strictKeyframeGraceSeconds` of the last HELLO: the picture shows, best effort.
    public private(set) var keyframeWaitTimedOut = false
    /// This dial offered video, and a stock Host in Strict Lossless asked the app to dial again without it
    /// (`onStockHostNeedsTileOnlyReconnect`): the picture stays hidden meanwhile, for at most
    /// `tileOnlyReconnectGraceSeconds`.
    public private(set) var awaitingTileOnlyReconnect = false
    /// The QUALITY floor and motion preference the Host has from this connection (nil before the HELLO).
    private(set) var qualityInForce: QualityPrefs?

    /// Strict Lossless the Host doesn't enforce (a stock Glass Act Host): the badge says "best effort".
    public var isBestEffortStrictLossless: Bool {
        fidelityMode == .strictLossless && hostCapsKnown && !hostSupportsDarko
    }

    /// Hide the picture: a stock Host dialed in Strict Lossless may paint its q90 first paint, so nothing shows
    /// until the first lossless keyframe has applied. Only on a dial that offered no video, where that keyframe
    /// should come, for at most `strictKeyframeGraceSeconds` (a Host that paints the screen exactly without one,
    /// or never sends one, must not leave it black: `keyframeWaitTimedOut`), or while the app dials again without
    /// video (`awaitingTileOnlyReconnect`, for at most `tileOnlyReconnectGraceSeconds`): a stock Host offered video
    /// streams it and may never send a lossless keyframe, and the picture must never stay black for good. Not after
    /// a live switch to Strict: that picture is already on screen (and the switch needs a reconnect,
    /// `needsReconnectForStockFallback`).
    public var shouldHidePictureUntilExactKeyframe: Bool {
        isBestEffortStrictLossless && dialedMode == .strictLossless && !keyframeAppliedSinceHello
            && ((!dialedOffersVideo && !keyframeWaitTimedOut) || awaitingTileOnlyReconnect)
    }

    /// Hold the person's input back while the picture is hidden (`shouldHidePictureUntilExactKeyframe`): nobody
    /// should click or type into a screen they can't see. Input opens as the picture shows.
    public var shouldBlockInput: Bool { shouldHidePictureUntilExactKeyframe }

    /// Main actor: every `LOCK_STATE` / `UNLOCK_RESULT` (Auto-Unlock's `AutoUnlockController` inputs).
    @ObservationIgnored public var onLockState: ((DarkoLockState) -> Void)?
    @ObservationIgnored public var onUnlockResult: ((DarkoUnlockResult) -> Void)?
    /// Main actor: every `OVERVIEW_STATE`, and every whole snapshot from the bulk stream.
    @ObservationIgnored public var onOverviewState: ((DarkoOverviewState) -> Void)?
    @ObservationIgnored public var onOverviewThumb: ((OverviewThumbAssembler.Thumbnail) -> Void)?
    /// Main actor: every `WINDOW_AA_CAPS`.
    @ObservationIgnored public var onWindowAaCaps: ((DarkoWindowAaCaps) -> Void)?
    /// Main actor: every `MENUBAR_TREE`, inline or from the bulk stream (an answer by its token, or an unasked top
    /// level with token 0), and every `MENUBAR_RESULT`.
    @ObservationIgnored public var onMenuBarTree: ((DarkoMenuBarTree) -> Void)?
    @ObservationIgnored public var onMenuBarResult: ((DarkoMenuBarResult) -> Void)?
    /// Main actor: every `CURTAIN_STATE` (also kept as `curtainState`).
    @ObservationIgnored public var onCurtainState: ((DarkoCurtainState) -> Void)?
    /// Main actor: every `APP_LIST` (inline or from the bulk stream), `APP_LAUNCH_RESULT` and `HUMAN_TEXT_RESULT`.
    @ObservationIgnored public var onAppList: ((DarkoAppList) -> Void)?
    @ObservationIgnored public var onAppLaunchResult: ((DarkoAppLaunchResult) -> Void)?
    @ObservationIgnored public var onHumanTextResult: ((DarkoHumanTextResult) -> Void)?
    /// Main actor: every `REMOTE_MIC_CAPS` and `REMOTE_MIC_STATE` (also kept).
    @ObservationIgnored public var onRemoteMicCaps: ((DarkoRemoteMicCaps) -> Void)?
    @ObservationIgnored public var onRemoteMicState: ((DarkoRemoteMicState) -> Void)?
    @ObservationIgnored public var onFileState: ((DarkoFileState) -> Void)?
    @ObservationIgnored public var onFileActionResult: ((DarkoFileActionResult) -> Void)?
    /// Main actor: Get from Mac's answers, and the item's bytes from the bulk stream (no order between the two).
    @ObservationIgnored public var onFileCopied: ((DarkoFileCopied) -> Void)?
    @ObservationIgnored public var onFileGetState: ((DarkoFileGetState) -> Void)?
    @ObservationIgnored public var onFileBytes: ((DarkoFileBytes) -> Void)?
    /// Main actor: the lease gate closed (or closed for a new reason). Clear gesture and modifier state now; held
    /// keys and buttons are released through the controller (`releaseHeldInput`).
    @ObservationIgnored public var onInputLeasePaused: ((ViewerInputPauseReason) -> Void)?
    /// Main actor: the lease gate reopened (the Host acknowledged its `INPUT_RESYNC`).
    @ObservationIgnored public var onInputLeaseResumed: (() -> Void)?
    /// Every line the session logs (also to os.Logger, subsystem "darko.engine"). Main actor.
    @ObservationIgnored public var onLog: ((String) -> Void)?
    /// Main actor, at most once a dial: this dial offered video in Strict Lossless and the Host turned out to be a
    /// stock Glass Act Host, which streams video and may never send a lossless keyframe. Dial again: the session
    /// already counts the Host as stock (`lastHostSupportsDarko == false`), so the next `videoDecoders(base:)` gives
    /// none (`noVideoDecoders`) and that dial's picture shows from its first lossless keyframe. Meanwhile the
    /// picture stays hidden (`awaitingTileOnlyReconnect`). With no handler the picture shows, best effort, and
    /// `needsReconnectForStockFallback` says a reconnect would apply Strict.
    @ObservationIgnored public var onStockHostNeedsTileOnlyReconnect: (() -> Void)?

    /// How long the picture stays hidden for a tile-only reconnect the app was asked for and hasn't made.
    @ObservationIgnored var tileOnlyReconnectGraceSeconds = 5.0
    /// How long a Strict Lossless dial without video keeps the picture hidden waiting for the stock Host's first
    /// lossless keyframe (from each HELLO) before it shows, best effort (`keyframeWaitTimedOut`).
    @ObservationIgnored var strictKeyframeGraceSeconds = 3.0

    // MARK: Wiring

    /// What the engine queue reads (in `onHello`) and the main actor writes.
    private struct Shared: Sendable {
        var generation: UInt64 = 0
        var mode = FidelityMode.hybridAuto
        var audio = DarkoAudioSet(enabled: false)
        var darko = false
        /// `.inputLease` is in force as the engine queue sees it (from the Host's `EXT_HELLO`).
        var leaseActive = false
        /// Leases the engine queue took in and main's gate hasn't yet (`drainLeases`), in order.
        var pendingLeases: [PendingLease] = []
        /// Leases dropped from a full `pendingLeases` (main wedged for over `maxPendingLeases` heartbeats).
        var pendingLeasesDropped = 0
        /// When main last showed it was alive (`leaseClock`): the housekeeping tick, and every hand-over of leases. The
        /// engine queue echoes a lease itself only while this is within `mainAliveWindowUS`.
        var mainAliveUS: UInt64 = 0
        var sentMode: FidelityMode?
        var sentAudio: DarkoAudioSet?
    }
    private nonisolated let shared = OSAllocatedUnfairLock(initialState: Shared())

    /// One `INPUT_LEASE` as the engine queue took it in: its arrival (`leaseClock`), and whether it was echoed there.
    private struct PendingLease: Sendable {
        var lease: DarkoInputLease
        var arrivalUS: UInt64
        var echoedOffMain: Bool
    }

    /// At most this many leases wait for main (the oldest go first): 32 s of heartbeats at 125 ms. The newest is the
    /// one that matters; an older one of its generation adds nothing.
    private nonisolated static let maxPendingLeases = 256

    /// How long main may go quiet and the engine queue still echo leases for it (2 s). Longer, the Viewer is treated as
    /// gone: nothing is echoed until main is back, so the Host lets go of the input it holds.
    nonisolated static let mainAliveWindowUS: UInt64 = 2_000_000

    /// Main: main is alive now.
    private func noteMainAlive() {
        let now = leaseClock()
        shared.withLock { $0.mainAliveUS = max($0.mainAliveUS, now) }
    }

    /// The darko stream's bytes, deframed where they come: a packet is about 180 bytes.
    private nonisolated let pump = OSAllocatedUnfairLock(uncheckedState: StreamPump())
    /// The bulk stream's bytes, deframed and reassembled on `bulkQueue`.
    private nonisolated let bulkQueue = DispatchQueue(label: "darko.viewer.bulk-stream", qos: .utility)
    private nonisolated let bulkPump = BulkPump()

    @ObservationIgnored private var engine: ViewerEngine?
    @ObservationIgnored private var engineQueue: DispatchQueue?
    @ObservationIgnored private weak var controller: ViewerController?
    @ObservationIgnored private var playback: (any DarkoAudioPlayback)?
    /// The mode and video offer the attached connection was dialed with.
    private var dialedMode = FidelityMode.hybridAuto
    private var dialedOffersVideo = true
    @ObservationIgnored private var nextDialOffersVideo: Bool?
    /// A tile-only reconnect was asked for and no `videoDecoders(base:)` has run since: the next offers no video in
    /// Strict. Still set at a HELLO, the app dialed without asking, and it is not asked again (no reconnect loop).
    @ObservationIgnored private var tileOnlyDialPending = false
    /// This connection asked for its tile-only reconnect already.
    @ObservationIgnored private var tileOnlyReconnectAsked = false
    /// Bumped at each HELLO and reset: a keyframe grace armed for an earlier one does nothing.
    @ObservationIgnored private var keyframeGraceToken: UInt64 = 0
    /// The QUALITY preferences the app set on the controller before the dial (`ViewerController.setQualityPrefs`),
    /// and those Hybrid restores: the app's own when it dialed in Hybrid, else `.balanced`.
    @ObservationIgnored private var appQuality = QualityPrefs.balanced
    @ObservationIgnored private var hybridQuality = QualityPrefs.balanced
    @ObservationIgnored private var agentControlSeq: UInt16 = 0
    /// The input lease's Viewer side (main actor).
    @ObservationIgnored private let lease = ViewerInputLeaseState()
    @ObservationIgnored private var inputLeaseSuspended = false
    /// The last presented surface's number (never 0 once one is).
    @ObservationIgnored private var surfaceSeq: UInt32 = 0
    /// Leases of the current generation received since the gate last closed (a static desktop's checkpoint needs a
    /// second one).
    @ObservationIgnored private var leasesSinceClose = 0
    /// A picture of the current grid has been shown (`picturePresented`, `pictureReady`): false from each connection's
    /// start and each re-HELLO (an in-session rebuild's new grid) until its first. A static desktop's checkpoint
    /// needs it: before the new grid's first frame, nothing pending to present proves nothing.
    @ObservationIgnored private var surfaceShownForGrid = false
    /// The Host's HELLOs this connection (the first starts the grid the connection opened with).
    @ObservationIgnored private var hellosThisConnection = 0
    /// The counters at the last `inputDropFields`, and a headless session's immediate drop line's rate limit.
    @ObservationIgnored private var inputDropsReported = InputLeaseCounters()
    @ObservationIgnored private var dropLineLimiter = InputDropLineLimiter()
    /// `drainLeases` is handing leases over now.
    @ObservationIgnored private var drainingLeases = false
    /// The away the app set (`setAway`), and the controller's packet path's.
    @ObservationIgnored private var appAway = false
    @ObservationIgnored private var pathAway = false
    /// The controller's own handlers this session chains (restored at detach).
    @ObservationIgnored private var chainedPictureReady: ((TileGrid) -> Void)?
    @ObservationIgnored private var chainedPathChange: ((PacketPathInfo) -> Void)?
    /// Every 100 ms while attached: the lease's expiry, and (every second) the link's round trip for the sound.
    @ObservationIgnored private var housekeeping: (any DispatchSourceTimer)?
    @ObservationIgnored private var housekeepingTicks = 0
    private static let log = Logger(subsystem: "darko.engine", category: "viewer")

    /// File sending and Get from Mac are on iOS. iOS pauses its lease with the picture and skips `.leaseAcrossRescale`, whose
    /// stale-grid drop needs input mapped in step with the engine's grid (iOS maps it asynchronously and sends no
    /// `gridEpoch`). Without it the Host starts a new generation at every rebuild.
    public static nonisolated let defaultFeatures = defaultFeatures(macOS: isMacOS)

    static nonisolated func defaultFeatures(macOS: Bool) -> DarkoFeatures {
        macOS
            ? DarkoFeatures.all.subtracting([.fileDrop, .fileFetch])
            : DarkoFeatures.all.subtracting(.leaseAcrossRescale).union(.pausesInputLease)
    }

    #if os(macOS)
    private static nonisolated let isMacOS = true
    #else
    private static nonisolated let isMacOS = false
    #endif

    /// `playback`: the sound's output (default: a new `AudioOutput` at the first attach). `features`: what this Viewer
    /// offers in its `EXT_HELLO`. `leaseClock`: the input lease's, monotonic µs. Tests pass their own.
    public init(fidelityMode: FidelityMode = .default, audioEnabled: Bool = true,
                audioSource: AudioRequestSource = .followSharedContent,
                features: DarkoFeatures = DarkoViewerSession.defaultFeatures,
                playback: (any DarkoAudioPlayback)? = nil,
                leaseClock: @escaping @Sendable () -> UInt64 = { MonotonicClock.nowUS }) {
        self.fidelityMode = fidelityMode
        self.audioEnabled = audioEnabled
        self.audioSource = audioSource
        self.features = features
        self.playback = playback
        self.leaseClock = leaseClock
        let audio = DarkoAudioSet(enabled: audioEnabled, source: audioSource)
        shared.withLock { s in
            s.mode = fidelityMode
            s.audio = audio
        }
        lease.onPaused = { [weak self] reason in self?.leasePaused(reason) }
        lease.onResumed = { [weak self] in self?.leaseResumed() }
        lease.onNeedsResync = { [weak self] resync in self?.leaseNeedsResync(resync) }
        lease.onResyncReady = { [weak self] in self?.scheduleResyncFlush() }
    }

    /// The `FIDELITY_SET` for a mode: Compressed carries its caps, the others none.
    private nonisolated static func fidelitySet(_ mode: FidelityMode) -> DarkoFidelitySet {
        DarkoFidelitySet(mode: mode, params: mode == .compressed ? .default : .automatic)
    }

    /// QUALITY's floor and motion preference (`ViewerController.setQualityPrefs`'s arguments).
    struct QualityPrefs: Equatable, Sendable {
        /// A Glass Act `QualityFloor` (`StockHostFallback.QualityFloor`).
        var floor: Int
        /// `StockHostFallback.MotionPreference`: 0 automatic, 1 sharpness, 2 smooth motion.
        var motionPreference: Int

        /// Automatic floor, automatic motion: Glass Act's own balance.
        static let balanced = QualityPrefs(StockHostFallbackPolicy.fallback(for: .hybridAuto))

        var prefersSharpness: Bool { motionPreference == StockHostFallback.MotionPreference.preferSharpness }
        var prefersSmoothMotion: Bool { motionPreference == StockHostFallback.MotionPreference.preferSmoothMotion }
    }

    /// The QUALITY a mode asks for, nil where it leaves the app's own: Compressed asks for smooth motion (on any
    /// Host), Strict Lossless on a stock Host for sharpness and a high floor. Sent at the handshake
    /// (`initialQualityPolicy`) and live, at every mode change.
    private nonisolated static func qualityPrefs(for mode: FidelityMode, hostSupportsDarko: Bool) -> QualityPrefs? {
        switch mode {
        case .compressed: QualityPrefs(StockHostFallbackPolicy.fallback(for: .compressed))
        case .strictLossless where !hostSupportsDarko: QualityPrefs(StockHostFallbackPolicy.fallback(for: mode))
        case .hybridAuto, .strictLossless: nil
        }
    }

    /// Decoders that offer no video: the Host then sends lossless tiles only.
    private nonisolated static let noVideoDecoders = ViewerVideoDecoders(caps: 0) { _ in nil }

    /// The decoders for the next dial: `base`, except Strict Lossless against a known stock Host, which gets none
    /// (a stock Host can't be told not to send video). `knownStockHost`: nil = what the last connection found.
    /// The first call after `onStockHostNeedsTileOnlyReconnect` counts the Host as stock whatever `knownStockHost`
    /// says (the app may not have noted it yet).
    public func videoDecoders(base: ViewerVideoDecoders, knownStockHost: Bool? = nil) -> ViewerVideoDecoders {
        let pending = tileOnlyDialPending
        tileOnlyDialPending = false
        let stock = pending || (knownStockHost ?? (lastHostSupportsDarko == false))
        let offersVideo = !stock || StockHostFallbackPolicy.fallback(for: fidelityMode).offersVideo
        nextDialOffersVideo = offersVideo && base.caps != 0
        return offersVideo ? base : Self.noVideoDecoders
    }

    /// Whether a packet path counts as away for the sound: WAN (`isRemotePath`), ICE, peer-to-peer Wi‑Fi (AWDL: about
    /// 75 ms typical and 265 ms worst round trips, past the home bounds' 150 ms ceiling), or relayed. USB is home.
    /// The sound's jitter target only: the input lease's freshness (input, menu presses) never reads it.
    public nonisolated static func isAwayPath(_ info: PacketPathInfo) -> Bool {
        info.isRemotePath || info.kind == .ice || info.kind == .peerToPeer || info.route == .relayed
    }

    // MARK: - Attach

    /// Attaches to a dial's controller, before `controller.start()`: the engine's `onHello` / `onDarkoExtension`
    /// (installed on `controller.queue`), the session's darko and bulk streams, the presented pictures, the
    /// packet path, and the input lease's `onPrepareInput`. `away`: the app knows the path is WAN or relayed (the
    /// controller's own path counts too; never pass the scene's background here, that is `setSceneActive`).
    /// The controller's QUALITY preferences (`setQualityPrefs`, set before this) are the app's own,
    /// which Hybrid keeps. Its `onPictureReady` and `onPathChange`, set before this, are chained, not replaced.
    public func attach(to controller: ViewerController, away: Bool = false) {
        let app = QualityPrefs(floor: controller.qualityFloor, motionPreference: controller.qualityMotionPreference)
        appAway = away
        pathAway = Self.isAwayPath(controller.pathInfo)
        let generation = begin(engine: controller.engine, queue: controller.queue, away: appAway || pathAway,
                               appQuality: app)
        self.controller = controller
        controller.onPicturePresented = { [weak self] captures, presented in
            self?.picturePresented(captureTimestampsUS: captures, presentedUS: presented)
        }
        let previousReady = controller.onPictureReady
        chainedPictureReady = previousReady
        controller.onPictureReady = { [weak self] grid in
            previousReady?(grid)
            MainActor.assumeIsolated { self?.pictureReady() }
        }
        let previousPath = controller.onPathChange
        chainedPathChange = previousPath
        controller.onPathChange = { [weak self] info in
            previousPath?(info)
            MainActor.assumeIsolated { self?.pathChanged(info) }
        }
        controller.onPrepareInput = { [weak self] kind, x, y, a, b in
            MainActor.assumeIsolated { self?.prepareInput(kind: kind, x: x, y: y, a: a, b: b) ?? .allow }
        }
        // `.leaseAcrossRescale`'s Viewer half: a move or a press mapped in a grid the engine has left by its send is
        // dropped there too (a HELLO_OK may have gone ahead of it).
        controller.dropsInputMappedInLeftGrid = true
        // The stats line's input drops of ours, beside the controller's own.
        controller.telemetryExtraFields = { [weak self] in
            MainActor.assumeIsolated { self?.inputDropFields() ?? "" }
        }
        let session = controller.session
        controller.queue.async { [weak self] in
            guard let self else { return }
            session.onDarkoStream = { [weak self] data, arrivalUS in
                self?.streamBytes(data, arrivalUS: arrivalUS, generation: generation)
            }
            session.onDarkoStreamReset = { [weak self] in self?.streamReset(generation: generation) }
            session.onDarkoBulkStream = { [weak self] data, _ in
                self?.bulkBytes(data, generation: generation)
            }
            session.onDarkoBulkStreamReset = { [weak self] in self?.bulkReset(generation: generation) }
        }
    }

    /// Attaches to an engine confined to `queue` (headless viewers and tests). The darko stream's bytes then come
    /// through `receiveDarkoStream` and `darkoStreamDidReset`, the bulk stream's through `receiveDarkoBulkStream` and
    /// `darkoBulkStreamDidReset`; pictures through `picturePresented`; input through `prepareInput`.
    func attach(engine: ViewerEngine, queue: DispatchQueue, away: Bool = false) {
        appAway = away
        pathAway = false
        _ = begin(engine: engine, queue: queue, away: away, appQuality: .balanced)
    }

    private func begin(engine: ViewerEngine, queue: DispatchQueue, away: Bool, appQuality: QualityPrefs) -> UInt64 {
        detach()
        let generation = nextGeneration()
        noteMainAlive()
        self.engine = engine
        engineQueue = queue
        isAttached = true
        dialedMode = fidelityMode
        dialedOffersVideo = nextDialOffersVideo ?? true
        nextDialOffersVideo = nil
        self.appQuality = appQuality
        hybridQuality = fidelityMode == .hybridAuto ? appQuality : .balanced
        resetConnectionState()
        let output = playback ?? AudioOutput()
        playback = output
        output.onRouteMuted = { [weak self] in self?.audioMuted = true }
        pump.withLockUnchecked { $0.begin(generation: generation, playback: output) }
        let bulkPump = bulkPump
        bulkQueue.async { [weak self] in
            bulkPump.begin(generation: generation, deliver: { [weak self] thumbnail in
                self?.onMain { $0.thumbnailArrived(thumbnail, generation: generation) }
            }, deliverMenu: { [weak self] tree in
                self?.onMain { $0.menuTreeArrived(tree, generation: generation) }
            }, deliverApps: { [weak self] list in
                self?.onMain { $0.hostMessage(.appList(list), generation: generation) }
            }, deliverFile: { [weak self] part in
                self?.onMain { $0.fileBytesArrived(part, generation: generation) }
            })
        }
        isAway = away
        output.sessionStarted(away: away)
        output.setMuted(audioMuted)
        if microphoneMuted { output.setMicrophoneMuted(true, userMuted: audioMuted) }
        if appLocked { output.setAppLocked(true) }
        if pictureInPictureActive {
            output.setPictureInPicture(active: true, paused: pictureInPicturePaused)
        }
        queue.async { [weak self, weak engine] in
            guard let self, let engine else { return }
            engine.onHello = { [weak self, weak engine] caps in
                guard let self, let engine else { return }
                self.hostSaidHello(caps: caps, engine: engine, generation: generation)
            }
            engine.onDarkoExtension = { [weak self, weak engine] sub, body in
                self?.hostSent(sub: sub, body: body, generation: generation, engine: engine)
            }
        }
        startHousekeeping()
        return generation
    }

    /// A connection begins or ends: whatever the other queues still hold of the last one does nothing.
    private func nextGeneration() -> UInt64 {
        shared.withLock { s in
            s.generation &+= 1
            s.darko = false
            s.leaseActive = false
            s.pendingLeases.removeAll()
            return s.generation
        }
    }

    /// Ends the attached connection's hooks and sound. Settings and `lastHostSupportsDarko` are kept.
    public func detach() {
        guard isAttached else { return }
        isAttached = false
        let generation = nextGeneration()
        stopHousekeeping()
        if let controller {
            controller.onPicturePresented = nil
            controller.onPictureReady = chainedPictureReady
            controller.onPathChange = chainedPathChange
            controller.onPrepareInput = nil
            controller.dropsInputMappedInLeftGrid = false
            controller.telemetryExtraFields = nil
            let session = controller.session
            controller.queue.async {
                session.onDarkoStream = nil
                session.onDarkoStreamReset = nil
                session.onDarkoBulkStream = nil
                session.onDarkoBulkStreamReset = nil
            }
        }
        chainedPictureReady = nil
        chainedPathChange = nil
        if let engine, let engineQueue {
            engineQueue.async { [weak engine] in
                engine?.onHello = nil
                engine?.onDarkoExtension = nil
                engine?.onLosslessKeyframe = nil
            }
        }
        pump.withLockUnchecked { $0.begin(generation: generation, playback: nil) }
        let bulkPump = bulkPump
        bulkQueue.async { bulkPump.begin(generation: generation, deliver: nil, deliverMenu: nil, deliverApps: nil, deliverFile: nil) }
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
        hostFeatures = []
        activeFeatures = []
        fidelityState = nil
        audioState = nil
        lockState = nil
        windowAaCaps = nil
        windowAaState = nil
        curtainState = nil
        agentStatus = nil
        remoteMicCaps = nil
        remoteMicState = nil
        hostSecureInputActive = false
        needsReconnectForStockFallback = false
        keyframeAppliedSinceHello = false
        keyframeWaitTimedOut = false
        keyframeGraceToken &+= 1
        awaitingTileOnlyReconnect = false
        tileOnlyReconnectAsked = false
        qualityInForce = nil
        lease.reset()
        inputLeaseSuspended = false
        leasesSinceClose = 0
        surfaceShownForGrid = false
        hellosThisConnection = 0
        surfaceSeq = 0
        inputLeasePaused = false
        inputLeasePauseReason = nil
        inputLeaseOpen = true
    }

    /// App Lock is locked (Lock Now in front, a lock or lease from Picture in Picture, the device's lock).
    public private(set) var appLocked = false

    /// App Lock locked (`true`) or opened: locked, nothing of the Mac's sound is heard, at once and with no fade
    /// (`DarkoAudioPlayback.setAppLocked`); kept for the next connection's output too.
    public func setAppLocked(_ locked: Bool) {
        appLocked = locked
        playback?.setAppLocked(locked)
    }

    /// The scene (iOS) or window went to the background or came back: the sound pauses there. Separate from the path's
    /// away (`setAway`).
    public func setSceneActive(_ active: Bool) {
        playback?.setSceneForeground(active)
    }

    /// This Viewer's Picture in Picture (iOS): while it plays (`active`, not `paused`) the Mac's sound is heard with
    /// the app in the background; paused or stopped, it follows the scene again. Separate from `setSceneActive`.
    public func setPictureInPicture(active: Bool, paused: Bool) {
        pictureInPictureActive = active
        pictureInPicturePaused = active && paused
        playback?.setPictureInPicture(active: active, paused: pictureInPicturePaused)
    }

    /// The app is sending PAUSE_HINT and has stopped admitting input. Give up the old lease before that hint
    /// leaves so a quick resume still waits for a fresh lease and resync acknowledgement.
    public func setInputLeaseSuspended(_ suspended: Bool) {
        guard activeFeatures.contains([.inputLease, .pausesInputLease]), suspended != inputLeaseSuspended
        else { return }
        inputLeaseSuspended = suspended
        if suspended {
            let wasOpen = lease.isOpen
            lease.reset()
            if !wasOpen { leasePaused(.awaitingFirstLease) }
        }
    }

    /// The path is WAN, Tailscale or relayed (`true`), as the app knows it: the sound's jitter target
    /// allows for it. The controller's packet path (ICE, relayed, remote) counts as away whatever this says. Never
    /// the scene's foreground: that is `setSceneActive`.
    public func setAway(_ isWANOrRelayed: Bool) {
        appAway = isWANOrRelayed
        applyAway()
    }

    /// The panel's refresh rate (a Mac window moved to a 120 Hz display; ProMotion), for the sound's timing.
    public func setDisplayRefresh(_ hz: Double) {
        guard hz > 0, hz.isFinite else { return }
        playback?.setRefresh(1 / hz)
    }

    /// The link's round trip (µs; nil: unknown) for the sound's clock-step rule. A controller's
    /// `transportRTTMedianUS` goes here every second on its own; a headless session's caller calls it.
    func updateTransportRTT(_ rttUS: UInt64?) {
        playback?.rtt(median: rttUS.map { Int(min((Double($0) / 1000).rounded(), Double(Int.max))) })
    }

    private func applyAway() {
        let away = appAway || pathAway
        guard away != isAway else { return }
        isAway = away
        playback?.setAway(away)
    }

    private func pathChanged(_ info: PacketPathInfo) {
        guard isAttached else { return }
        pathAway = Self.isAwayPath(info)
        applyAway()
    }

    // MARK: - Live changes (main)

    private func fidelityChanged() {
        let mode = fidelityMode
        let send = shared.withLock { s -> Bool in
            s.mode = mode
            guard s.darko, s.sentMode != mode else { return false }
            s.sentMode = mode
            return true
        }
        if send { sendToHost(.fidelitySet(Self.fidelitySet(mode))) }
        if hostCapsKnown, !hostSupportsDarko { updateStockFallback() }
        syncQuality()
    }

    /// QUALITY to the Host when the mode's differs from what the Host has (main): `qualityPrefs(for:)`, or the app's
    /// own in Hybrid. The controller keeps it too (`setQualityPrefs`), so its own QUALITY at the next presented-
    /// scale change, and a re-HELLO's `initialQualityPolicy`, carry the same. The live message carries the
    /// presented scale the controller last sent (`currentPresentedScalePct`; 0 before any, or headless).
    private func syncQuality() {
        guard isAttached, hostCapsKnown, let current = qualityInForce else { return }
        let want = Self.qualityPrefs(for: fidelityMode, hostSupportsDarko: hostSupportsDarko) ?? hybridQuality
        guard want != current else { return }
        qualityInForce = want
        controller?.setQualityPrefs(floor: want.floor, motionPreference: want.motionPreference)
        let scale = Int(controller?.currentPresentedScalePct ?? 0)
        guard let engine, let engineQueue else { return }
        let generation = shared.withLock { $0.generation }
        let shared = shared
        engineQueue.async { [weak engine] in
            guard let engine, shared.withLock({ $0.generation == generation }) else { return }
            engine.initialQualityPolicy = (want.floor, want.prefersSharpness, want.prefersSmoothMotion)
            engine.sendQualityPolicy(presentedScalePct: scale, floor: want.floor,
                                     preferSharpness: want.prefersSharpness, preferSmoothness: want.prefersSmoothMotion)
        }
        say("darko: QUALITY floor \(want.floor), motion \(want.motionPreference), scale \(scale) % (\(fidelityMode.title))")
    }

    private func audioChanged() {
        let audio = DarkoAudioSet(enabled: audioEnabled, source: audioSource)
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
        }
    }

    private func updateStockFallback() {
        needsReconnectForStockFallback =
            StockHostFallbackPolicy.fallback(for: fidelityMode).offersVideo != dialedOffersVideo
    }

    // MARK: - Requests (main)

    /// Sends `UNLOCK_REQUEST` (with `.autoUnlock` in force; false otherwise). The request is consumed: its password
    /// is zeroed as soon as it is encoded, and the encoded bytes once handed to the engine. Never logged.
    @discardableResult
    public func sendUnlock(_ request: consuming DarkoUnlockRequest) -> Bool {
        guard activeFeatures.contains(.autoUnlock), let engine, let engineQueue else {
            request.zeroize()
            return false
        }
        let payload = SecretBytes(DarkoExtMessage.unlockRequest(request).encodePayload())
        request.zeroize()
        let generation = shared.withLock { $0.generation }
        let shared = shared
        engineQueue.async { [weak engine] in
            defer { payload.wipe() }
            guard let engine, shared.withLock({ $0.generation == generation && $0.darko }) else { return }
            engine.sendDarkoExtension(sub: DarkoUnlockRequest.sub, body: payload.bytes)
        }
        return true
    }

    /// Asks for All Screens snapshots (`OVERVIEW_REQUEST`; with `.overview` in force, false otherwise). They arrive
    /// as `onOverviewState`, then `onOverviewThumb` from the bulk stream.
    @discardableResult
    public func requestOverview(_ request: DarkoOverviewRequest) -> Bool {
        guard activeFeatures.contains(.overview) else { return false }
        sendToHost(.overviewRequest(request))
        return true
    }

    /// `OVERVIEW_CANCEL` for request `seq` (0: every request). Cancelling everything also drops any snapshot in
    /// progress here.
    @discardableResult
    public func cancelOverview(seq: UInt16 = DarkoOverviewCancel.all) -> Bool {
        guard activeFeatures.contains(.overview) else { return false }
        sendToHost(.overviewCancel(DarkoOverviewCancel(seq: seq)))
        if seq == DarkoOverviewCancel.all {
            let bulkPump = bulkPump, generation = generation
            bulkQueue.async { bulkPump.cancelAll(generation: generation) }
        }
        return true
    }

    /// Asks the Host to size the shared window for this pane at `set.aa` (`WINDOW_AA_SET`; with `.windowAa` in
    /// force, false otherwise). The answer comes as `windowAaState`.
    @discardableResult
    public func setWindowAa(_ set: DarkoWindowAaSet) -> Bool {
        guard activeFeatures.contains(.windowAa) else { return false }
        sendToHost(.windowAaSet(set))
        return true
    }

    /// Asks for the Mac's top level (subscribing to its changes) or one menu's items (`MENUBAR_REQUEST`; with
    /// `.menuBar` in force, false otherwise). The answer comes as `onMenuBarTree` with the request's token, inline or
    /// from the bulk stream; give up after `DarkoMenuWire.answerTimeout`.
    @discardableResult
    public func sendMenuBarRequest(_ request: DarkoMenuBarRequest) -> Bool {
        guard activeFeatures.contains(.menuBar) else { return false }
        sendToHost(.menuBarRequest(request))
        return true
    }

    /// Presses a menu item (`MENUBAR_INVOKE`; with `.menuBar` in force, false otherwise). Call it where the person
    /// chose the item: with `.inputLease` in force the press is stamped here and now with the input lease, exactly as
    /// a click is (`leaseGeneration`, `leaseToken`), and the Host makes it only while that stamp is still fresh by its
    /// own clock; while the lease gate is closed ("Connection paused", resyncing, or no lease yet) nothing is sent and
    /// the answer is false at once, so the caller can say so instead of waiting out `DarkoMenuWire.answerTimeout`.
    /// The answer comes as `onMenuBarResult` with the invoke's token and version.
    @discardableResult
    public func sendMenuBarInvoke(_ invoke: DarkoMenuBarInvoke) -> Bool {
        guard activeFeatures.contains(.menuBar) else { return false }
        guard let stamp = stampForChoice() else {
            inputLeaseCounters.menuInvokesRefused += 1
            return false
        }
        var stamped = invoke
        (stamped.leaseGeneration, stamped.leaseToken) = stamp
        sendToHost(.menuBarInvoke(stamped))
        return true
    }

    /// The input lease's stamp for something the person chose just now, as a click's: (0, 0) without `.inputLease` in
    /// force, nil while its gate is closed.
    private func stampForChoice() -> (generation: UInt32, token: UInt32)? {
        guard activeFeatures.contains(.inputLease) else { return (0, 0) }
        drainLeases()
        return lease.freshLease(nowUS: leaseClock()).map { (UInt32($0.generation), $0.token) }
    }

    /// Asks for the Privacy Curtain on or off (`CURTAIN_SET`; with `.privacyCurtain` in force, false otherwise). The
    /// answer comes as `curtainState` / `onCurtainState` with the set's `seq`, at once or once the Host's capture
    /// exclusion holds.
    @discardableResult
    public func sendCurtainSet(_ set: DarkoCurtainSet) -> Bool {
        guard activeFeatures.contains(.privacyCurtain) else { return false }
        sendToHost(.curtainSet(set))
        return true
    }

    /// Stops the agent driving the Mac, or lets it go on (`AGENT_CONTROL`; with `.agentControl` in force, false
    /// otherwise). The answer comes as `agentStatus`.
    @discardableResult
    public func sendAgentControl(_ action: DarkoAgentAction) -> Bool {
        guard activeFeatures.contains(.agentControl) else { return false }
        agentControlSeq &+= 1
        sendToHost(.agentControl(DarkoAgentControl(seq: agentControlSeq, action: action)))
        return true
    }

    /// Asks for the Mac's installed apps (`APP_LIST_REQUEST`; with `.appLaunch` in force, false otherwise). The answer
    /// comes as `onAppList` with this token.
    @discardableResult
    public func sendAppListRequest(token: UInt16) -> Bool {
        guard activeFeatures.contains(.appLaunch) else { return false }
        sendToHost(.appListRequest(DarkoAppListRequest(token: token)))
        return true
    }

    /// Opens one of those apps (`APP_LAUNCH`; with `.appLaunch` in force, false otherwise). The answer comes as
    /// `onAppLaunchResult` with the launch's token, a few seconds later while its window opens.
    @discardableResult
    public func sendAppLaunch(_ launch: DarkoAppLaunch) -> Bool {
        guard activeFeatures.contains(.appLaunch) else { return false }
        sendToHost(.appLaunch(launch))
        return true
    }

    /// Types composed text on the Mac (`HUMAN_TEXT_SEND`; with `.humanText` in force, false otherwise). Call it where
    /// the person tapped Send: it is stamped with the input lease then, as `sendMenuBarInvoke` is, and not sent
    /// (false) while the lease gate is closed. The answer comes as `onHumanTextResult` with its `seq`.
    @discardableResult
    public func sendHumanText(_ send: DarkoHumanTextSend) -> Bool {
        guard activeFeatures.contains(.humanText), let stamp = stampForChoice() else { return false }
        var stamped = send
        (stamped.leaseGeneration, stamped.leaseToken) = stamp
        sendToHost(.humanTextSend(stamped))
        return true
    }

    /// Asks to be the Mac's microphone (`REMOTE_MIC_START`; with `.remoteMic` and `.inputLease` in force, false
    /// otherwise), stamped with the input lease so a stale start never switches the Mac's microphone after a blackout.
    /// The answer comes as `remoteMicState` with the start's `seq`.
    @discardableResult
    public func sendRemoteMicStart(_ start: DarkoRemoteMicStart) -> Bool {
        guard activeFeatures.contains([.remoteMic, .inputLease]), let stamp = stampForChoice() else { return false }
        var stamped = start
        (stamped.leaseGeneration, stamped.leaseToken) = stamp
        sendToHost(.remoteMicStart(stamped))
        return true
    }

    /// That session's sound (`REMOTE_MIC_AUDIO`), stamped with the input lease as it is said: not sent (false) while the
    /// lease gate is closed, so nothing said into a dead link is heard once it is back.
    @discardableResult
    public func sendRemoteMicAudio(_ audio: DarkoRemoteMicAudio) -> Bool {
        guard activeFeatures.contains([.remoteMic, .inputLease]), let stamp = stampForChoice() else { return false }
        var stamped = audio
        (stamped.leaseGeneration, stamped.leaseToken) = stamp
        sendToHost(.remoteMicAudio(stamped))
        return true
    }

    /// Ends it (`REMOTE_MIC_STOP`), whatever the lease.
    @discardableResult
    public func sendRemoteMicStop(_ stop: DarkoRemoteMicStop) -> Bool {
        guard activeFeatures.contains(.remoteMic) else { return false }
        sendToHost(.remoteMicStop(stop))
        return true
    }

    @discardableResult
    public func sendFileOffer(_ offer: DarkoFileOffer) -> Bool {
        guard activeFeatures.contains([.fileDrop, .inputLease]), let stamp = stampForChoice() else { return false }
        var stamped = offer
        (stamped.leaseGeneration, stamped.leaseToken) = stamp
        sendToHost(.fileOffer(stamped))
        return true
    }

    /// Of a file the Host has accepted. A paused lease doesn't stop it: the bytes wait in the ordered stream, and a
    /// connection that is really gone ends the session.
    @discardableResult
    public func sendFileChunk(_ chunk: DarkoFileChunk) -> Bool {
        guard activeFeatures.contains([.fileDrop, .inputLease]) else { return false }
        sendToHost(.fileChunk(chunk))
        return true
    }

    public func cancelFileDrop(_ id: UInt32) {
        guard activeFeatures.contains(.fileDrop) else { return }
        sendToHost(.fileCancel(DarkoFileCancel(id: id)))
    }

    @discardableResult
    public func sendFileAction(_ action: DarkoFileAction) -> Bool {
        guard activeFeatures.contains([.fileDrop, .inputLease]), let stamp = stampForChoice() else { return false }
        var stamped = action
        (stamped.leaseGeneration, stamped.leaseToken) = stamp
        sendToHost(.fileAction(stamped))
        return true
    }

    /// Asks what is copied on the Mac (`FILE_COPIED_REQUEST`; with `.fileFetch` in force, false otherwise or while the
    /// lease gate is closed). The answer comes as `onFileCopied` with this `seq`.
    @discardableResult
    public func requestCopiedFile(seq: UInt16) -> Bool {
        guard activeFeatures.contains([.fileFetch, .inputLease]), let stamp = stampForChoice() else { return false }
        sendToHost(.fileCopiedRequest(DarkoFileCopiedRequest(seq: seq, leaseGeneration: stamp.0, leaseToken: stamp.1)))
        return true
    }

    /// Accepts that offer (`FILE_GET`): its bytes come as `onFileBytes`, its end as `onFileGetState`. Be ready for the
    /// bytes before calling it.
    @discardableResult
    public func getCopiedFile(_ id: UInt32) -> Bool {
        guard activeFeatures.contains([.fileFetch, .inputLease]), let stamp = stampForChoice() else { return false }
        sendToHost(.fileGet(DarkoFileGet(id: id, leaseGeneration: stamp.0, leaseToken: stamp.1)))
        return true
    }

    /// Every byte before `received` is written here: the Host sends more.
    public func acknowledgeCopiedFile(_ id: UInt32, received: UInt64) {
        guard activeFeatures.contains(.fileFetch) else { return }
        sendToHost(.fileGetAck(DarkoFileGetAck(id: id, received: received)))
    }

    public func cancelCopiedFile(_ id: UInt32) {
        guard activeFeatures.contains(.fileFetch) else { return }
        sendToHost(.fileGetCancel(DarkoFileGetCancel(id: id)))
    }

    // MARK: - Input freshness lease (main)

    /// What happens to one input the person just made (`controller.onPrepareInput`, synchronously at recognition):
    /// unchanged without the lease (or for agent input), stamped (`INPUT_STAMP` right ahead of it) while the lease is
    /// fresh, or dropped once it has aged out (releases still go, stamped with the last lease).
    func prepareInput(kind: UInt8, x: Int32 = 0, y: Int32 = 0, a: Int32 = 0,
                      b: Int32 = 0) -> ViewerController.PreparedInputAction {
        guard activeFeatures.contains(.inputLease), kind & DarkoInputKind.agentFlag == 0 else { return .allow }
        drainLeases()
        let nowUS = leaseClock()
        // An in-session reconfigure not yet handed to the app: a move or a press was mapped in the old grid's pixels,
        // and the Host, which keeps the generation across a pure capture-scale change (`.leaseAcrossRescale`), would
        // admit it at the new grid's. Releases still go (the Host let go of what it held at that change), and so do
        // keys and scrolls, which carry no position (`ViewerController.inputNeedsItsGrid`). The controller checks
        // again right before the send (`dropsInputMappedInLeftGrid`).
        if let controller, !controller.inputGridIsCurrent, ViewerController.inputNeedsItsGrid(kind: kind) {
            inputLeaseCounters.droppedForStaleGrid += 1
            logInputDrop(kind: kind, b: Int(b), reason: "stale_grid", detail: "")
            return .drop
        }
        switch lease.prepareInput(kind: kind, nowUS: nowUS) {
        case .stamp(let stamp):
            let message = DarkoExtMessage.inputStamp(stamp)
            return .allowWithPrefixExtension(sub: message.sub, body: message.encodePayload())
        case .drop:
            // Closed (only a closed gate drops): why, for the stats line and a click's line.
            let reason: ViewerInputPauseReason = if case let .closed(why) = lease.status { why } else { .awaitingFirstLease }
            switch reason {
            case .awaitingFirstLease: inputLeaseCounters.droppedAwaitingFirstLease += 1
            case .leaseExpired: inputLeaseCounters.droppedLeaseExpired += 1
            case .generationChanged: inputLeaseCounters.droppedGenerationChanged += 1
            }
            logInputDrop(kind: kind, b: Int(b), reason: reason.rawValue, detail: leaseDropDetail(nowUS: nowUS))
            return .drop
        }
    }

    /// What the gate knew as it dropped a click: `gen=4 lease_age_ms=812 max_age_ms=600`, the newest lease's
    /// generation and its age by this Viewer's clock (`lease=none` before any), and `awaiting_ack=1` while a resync
    /// waits for the Host's answer.
    private func leaseDropDetail(nowUS: UInt64) -> String {
        guard let current = lease.lease else { return "lease=none" }
        let ageUS = nowUS > lease.leaseReceivedAtUS ? nowUS - lease.leaseReceivedAtUS : 0
        var detail = "gen=\(current.generation) lease_age_ms=\(ageUS / 1000) max_age_ms=\(current.maxAgeMs)"
        if lease.awaitingHostConfirmation != nil { detail += " awaiting_ack=1" }
        return detail
    }

    /// A click's down or up this session dropped (counted by the caller): its immediate line, through the
    /// controller's session log and rate limit (`ViewerController.logInputDrop`); headless, through `onLog`, at most
    /// `InputDropLineLimiter.linesPerWindow` a second as well. Other kinds log nothing.
    private func logInputDrop(kind: UInt8, b: Int, reason: String, detail: @autoclosure () -> String) {
        guard InputDropLine.isButton(kind) else { return }
        if let controller {
            controller.logInputDrop(kind: kind, b: b, reason: reason, detail: detail())
            return
        }
        guard let suppressed = dropLineLimiter.admit(nowUS: leaseClock()) else { return }
        say("darko: input_drop side=viewer " + InputDropLine.fields(kind: kind, button: b, reason: reason,
                                                                    detail: detail(), suppressed: suppressed))
    }

    /// The app dropped an input the person made because its own door to the Mac was shut (iOS's
    /// `InputGate`, closed while not in session, locked, in the background or with the picture hidden): counted
    /// (`in_drop_gate_closed`), and a click logged as it happens. Main.
    public func noteAppInputDropped(kind: UInt8, b: Int) {
        inputLeaseCounters.droppedByAppGate += 1
        logInputDrop(kind: kind, b: b, reason: "gate_closed", detail: "")
    }

    /// The Viewer's stats line's input drops from this session since the last call (main, through
    /// `ViewerController.telemetryExtraFields` once a line): the lease gate's by why it was closed
    /// (`in_drop_lease_first`, `in_drop_lease_expired`, `in_drop_lease_generation`), a move or press mapped in a grid
    /// the engine had left (`stale_grid`), the app's shut gate (`gate_closed`) and menu presses refused while the gate
    /// was closed (`menu_closed`). Only the non-zero ones; "" when none.
    func inputDropFields() -> String {
        let now = inputLeaseCounters
        let before = inputDropsReported
        inputDropsReported = now
        var fields = TelemetryFields()
        fields.drop(ViewerInputPauseReason.awaitingFirstLease.rawValue, now.droppedAwaitingFirstLease,
                    before.droppedAwaitingFirstLease)
        fields.drop(ViewerInputPauseReason.leaseExpired.rawValue, now.droppedLeaseExpired, before.droppedLeaseExpired)
        fields.drop(ViewerInputPauseReason.generationChanged.rawValue, now.droppedGenerationChanged,
                    before.droppedGenerationChanged)
        fields.drop("stale_grid", now.droppedForStaleGrid, before.droppedForStaleGrid)
        fields.drop("gate_closed", now.droppedByAppGate, before.droppedByAppGate)
        fields.drop("menu_closed", now.menuInvokesRefused, before.menuInvokesRefused)
        return fields.text
    }

    /// The lease's tallies (this session object, all connections).
    public struct InputLeaseCounters: Equatable, Sendable {
        /// Inputs dropped by why the gate was closed: before it first opened (no lease yet, or no resync acknowledged),
        /// the lease aged out ("Connection paused"), a new generation awaiting its resync.
        public internal(set) var droppedAwaitingFirstLease = 0
        public internal(set) var droppedLeaseExpired = 0
        public internal(set) var droppedGenerationChanged = 0
        /// Inputs dropped because they were mapped in a grid the engine had already left (`inputGridIsCurrent`).
        var droppedForStaleGrid = 0
        /// The app's own door to the Mac was shut (`noteAppInputDropped`).
        public internal(set) var droppedByAppGate = 0
        /// Menu presses (`MENUBAR_INVOKE`) refused unsent while the gate was closed.
        var menuInvokesRefused = 0
        /// Leases dropped while waiting for a wedged main (`maxPendingLeases`).
        public internal(set) var leasesDroppedWaiting = 0
        var leasesReceived = 0
        var resyncsSent = 0
    }
    @ObservationIgnored public private(set) var inputLeaseCounters = InputLeaseCounters()

    /// The lease's pause in progress, or its last one, timed on the lease clock (`leaseClock`): the pause, the first
    /// lease and surface after it, the resync, and the `INPUT_RESYNC_ACK` that reopened the gate.
    public var inputLeaseRecovery: ViewerInputLeaseState.Recovery? { lease.recovery }

    /// Hands the gate every lease the engine queue has taken in since the last hand-over, in order, each at
    /// its arrival (main). Each lease's own hop calls it, and so does everything on main that reads the gate first,
    /// so the gate never judges by a lease older than one already here. Leases wait while `.inputLease` isn't in
    /// force on main yet (the `EXT_HELLO` still on its way here).
    private func drainLeases() {
        // Not from inside a hand-over (a lease's pause lets go of held input, whose releases come back through
        // `prepareInput`): the leases still to come wait their turn, in order.
        guard isAttached, activeFeatures.contains(.inputLease), !drainingLeases else { return }
        drainingLeases = true
        defer { drainingLeases = false }
        let now = leaseClock()
        let (leases, dropped) = shared.withLock { s -> ([PendingLease], Int) in
            s.mainAliveUS = max(s.mainAliveUS, now)
            defer {
                s.pendingLeases = []
                s.pendingLeasesDropped = 0
            }
            return (s.pendingLeases, s.pendingLeasesDropped)
        }
        inputLeaseCounters.leasesDroppedWaiting += dropped
        for pending in leases { leaseArrived(pending) }
    }

    private func leaseArrived(_ pending: PendingLease) {
        inputLeaseCounters.leasesReceived += 1
        let newLease = pending.lease
        // The echo, whatever the gate's state: the Host's held-input watchdog lives on it. Sent at the arrival on the
        // engine queue while main is alive; from here otherwise (late, and the Host may not count it).
        if !pending.echoedOffMain { sendToHost(.inputLeaseAck(DarkoInputLeaseAck(echoing: newLease))) }
        guard !inputLeaseSuspended else { return }
        let previousGeneration = lease.lease?.generation
        lease.receiveLease(newLease, nowUS: pending.arrivalUS)
        // Open, or a resync already awaits the Host's ack: no checkpoint needed.
        guard !lease.isOpen, lease.awaitingHostConfirmation == nil else { return }
        // A new generation while closed: only its own leases count toward the checkpoint.
        if let previousGeneration, previousGeneration != newLease.generation { leasesSinceClose = 0 }
        leasesSinceClose += 1
        // An unchanged desktop presents nothing new: once a second fresh lease finds nothing waiting to be
        // presented, the surface on screen is the current one (the ordered checkpoint), provided the current grid
        // has shown a picture at all.
        let pendingPresent = controller?.hasPendingPresent ?? engine?.hasPendingPresent ?? true
        if leasesSinceClose >= 2, surfaceShownForGrid, !pendingPresent { noteSurfacePresented() }
    }

    private func noteSurfacePresented() {
        guard activeFeatures.contains(.inputLease) else { return }
        drainLeases()
        surfaceSeq = surfaceSeq == .max ? 1 : surfaceSeq + 1
        lease.noteSurfacePresented(seq: surfaceSeq, nowUS: leaseClock())
    }

    private func leasePaused(_ reason: ViewerInputPauseReason) {
        leasesSinceClose = 0
        inputLeaseOpen = false
        switch reason {
        case .leaseExpired:
            inputLeasePaused = true
            // The Host raised the age limit to the wire's maximum for a slow link, and the lease still aged out: the
            // round trip itself is the problem, so say so rather than only "paused".
            let atCeiling = (lease.lease?.maxAgeMs ?? 0) >= HostInputLeaseGate.highLatencyMaxAgeCeilingMs
            inputLeasePauseReason = atCeiling ? Self.tooSlowPauseReason : "Connection paused"
        case .generationChanged:
            inputLeasePaused = true
            inputLeasePauseReason = "Resyncing with the Mac…"
        case .awaitingFirstLease:
            inputLeasePaused = false
            inputLeasePauseReason = nil
        }
        if reason != .awaitingFirstLease { say("darko: input paused (\(reason))") }
        onInputLeasePaused?(reason)
        // What the person holds goes up now (stamped releases still go), so nothing stays down on either side.
        if reason != .awaitingFirstLease { controller?.releaseHeldInput() }
    }

    private func leaseResumed() {
        let wasPaused = inputLeasePaused
        inputLeaseOpen = true
        inputLeasePaused = false
        inputLeasePauseReason = nil
        if wasPaused {
            say("darko: input resumed")
            if let recovery = lease.recovery, recovery.isComplete { say(Self.recoveryLine(recovery)) }
        }
        onInputLeaseResumed?()
    }

    /// "darko: input recovery 2794 ms (first lease +2774, surface +2774, resync +2774 ×1, ack +2794; 26 leases)":
    /// each step from the pause.
    private static func recoveryLine(_ r: ViewerInputLeaseState.Recovery) -> String {
        func step(_ us: UInt64?) -> String { us.map { "+\(($0 > r.pausedAtUS ? $0 - r.pausedAtUS : 0) / 1000)" } ?? "–" }
        return "darko: input recovery \((r.durationUS ?? 0) / 1000) ms (first lease \(step(r.firstLeaseAtUS)), "
            + "surface \(step(r.firstSurfaceAtUS)), resync \(step(r.resyncSentAtUS)) ×\(r.resyncsSent), "
            + "ack \(step(r.resumedAtUS)); \(r.leasesReceived) leases)"
    }

    private func leaseNeedsResync(_ resync: DarkoInputResync) {
        inputLeaseCounters.resyncsSent += 1
        sendToHost(.inputResync(resync))
    }

    /// A resync fell due (main). It goes once everything the engine has handed over so far has been applied here:
    /// the engine delivers one control read (after a blackout, the whole backlog of leases) in a single block on its
    /// queue, each message hopping here in order, so a hop through that queue and back lands behind all of them, and
    /// the resync carries the newest lease's token rather than one issued during the blackout. No added round trip:
    /// two queue hops, and only while the gate is closed.
    private func scheduleResyncFlush() {
        let generation = generation
        guard let engineQueue else {
            onMain { $0.flushReadyResync(generation: generation) }
            return
        }
        engineQueue.async { [weak self] in
            self?.onMain { $0.flushReadyResync(generation: generation) }
        }
    }

    private func flushReadyResync(generation: UInt64) {
        guard isAttached, generation == self.generation, activeFeatures.contains(.inputLease) else { return }
        drainLeases()
        lease.sendReadyResync(nowUS: leaseClock())
    }

    private func resyncAckArrived(_ ack: DarkoInputResyncAck) {
        // The lease the Host sent ahead of this ack is taken in first.
        drainLeases()
        lease.receiveResyncAck(ack, nowUS: leaseClock())
    }

    private func startHousekeeping() {
        stopHousekeeping()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.housekeep() }
        }
        timer.resume()
        housekeeping = timer
        housekeepingTicks = 0
    }

    private func stopHousekeeping() {
        housekeeping?.cancel()
        housekeeping = nil
    }

    /// Every 100 ms (main): main is alive (the engine queue echoes leases for it), and "Connection paused" the
    /// moment the lease ages out, before the person touches anything; every second, the link's round trip for the
    /// sound.
    private func housekeep() {
        guard isAttached else { return }
        noteMainAlive()
        if activeFeatures.contains(.inputLease) {
            drainLeases()
            lease.pollExpiry(nowUS: leaseClock())
        }
        housekeepingTicks += 1
        if housekeepingTicks % 10 == 0, let controller {
            updateTransportRTT(controller.transportRTTMedianUS)
        }
    }

    // MARK: - Engine queue

    /// Every HELLO, on the engine's queue, before the engine answers it.
    private nonisolated func hostSaidHello(caps: UInt32, engine: ViewerEngine, generation: UInt64) {
        let darko = DarkoWire.hostSupportsExtensions(caps: caps)
        let current = shared.withLock { s -> (mode: FidelityMode, audio: DarkoAudioSet)? in
            guard s.generation == generation else { return nil }
            s.darko = darko
            s.sentMode = darko ? s.mode : nil
            s.sentAudio = darko ? s.audio : nil
            return (s.mode, s.audio)
        }
        guard let (mode, audio) = current else { return }
        // Ahead of HELLO_OK: the engine sends it right after this returns.
        if darko {
            for message in [DarkoExtMessage.extHello(DarkoExtHello(features: features)),
                            .fidelitySet(Self.fidelitySet(mode)), .audioSet(audio)] {
                engine.sendDarkoExtension(sub: message.sub, body: message.encodePayload())
            }
        }
        // QUALITY at the handshake (`initialQualityPolicy` goes out with the session's start): Strict on a stock
        // Host asks for sharpness, Compressed anywhere for smooth motion; otherwise the app's own stands.
        let quality = Self.qualityPrefs(for: mode, hostSupportsDarko: darko)
        if let quality {
            engine.initialQualityPolicy = (quality.floor, quality.prefersSharpness, quality.prefersSmoothMotion)
        }
        onMain { $0.hostHello(darko: darko, handshakeQuality: quality, generation: generation) }
        // A stock Host's first lossless keyframe since this HELLO, once (`shouldHidePictureUntilExactKeyframe`).
        engine.onLosslessKeyframe = darko ? nil : { [weak self, weak engine] in
            engine?.onLosslessKeyframe = nil
            self?.onMain { $0.keyframeApplied(generation: generation) }
        }
    }

    /// `DARKO_EXT` from the Host (engine queue). `INPUT_LEASE` is taken in right here (`leaseArrivedOnQueue`);
    /// everything else hops to main.
    private nonisolated func hostSent(sub: UInt8, body: [UInt8], generation: UInt64, engine: ViewerEngine?) {
        guard let message = DarkoExtMessage.decode(sub: sub, payload: body[...]) else {
            let line = sub == DarkoUnlockRequest.sub ? "darko: malformed UNLOCK_REQUEST dropped"
                : "darko: malformed DARKO_EXT sub \(sub) (\(body.count) B) dropped"
            onMain { $0.say(line) }
            return
        }
        switch message {
        case .extHello(let hello):
            // What is in force, as this queue sees it: the leases right behind it are taken in here.
            shared.withLock { s in
                guard s.generation == generation else { return }
                s.leaseActive = features.intersection(hello.features).contains(.inputLease)
            }
        case .inputLease(let newLease):
            leaseArrivedOnQueue(newLease, generation: generation, engine: engine)
            return
        default:
            break
        }
        onMain { $0.hostMessage(message, generation: generation) }
    }

    /// An `INPUT_LEASE`, on the engine queue as it arrives: stamped with its arrival (`leaseClock`), queued for main's
    /// gate (`drainLeases`), and, while main is alive (`mainAliveWindowUS`), echoed to the Host here and now
    /// (`INPUT_LEASE_ACK`), ahead of anything main still has to do. A stamped input is one control write with its
    /// `INPUT_STAMP` (`allowWithPrefixExtension`), so no echo can come between them.
    private nonisolated func leaseArrivedOnQueue(_ newLease: DarkoInputLease, generation: UInt64,
                                                 engine: ViewerEngine?) {
        let nowUS = leaseClock()
        let echo = shared.withLock { s -> Bool? in
            guard s.generation == generation, s.leaseActive else { return nil }
            let mainAlive = nowUS <= s.mainAliveUS || nowUS - s.mainAliveUS <= Self.mainAliveWindowUS
            let echo = s.darko && engine != nil && mainAlive
            if s.pendingLeases.count >= Self.maxPendingLeases {
                s.pendingLeases.removeFirst()
                s.pendingLeasesDropped += 1
            }
            s.pendingLeases.append(PendingLease(lease: newLease, arrivalUS: nowUS, echoedOffMain: echo))
            return echo
        }
        guard let echo else { return }
        if echo, let engine {
            let ack = DarkoExtMessage.inputLeaseAck(DarkoInputLeaseAck(echoing: newLease))
            engine.sendDarkoExtension(sub: ack.sub, body: ack.encodePayload())
        }
        onMain { $0.drainLeases() }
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

    private func hostHello(darko: Bool, handshakeQuality: QualityPrefs?, generation: UInt64) {
        guard isAttached, generation == self.generation else { return }
        hellosThisConnection += 1
        // A re-HELLO (an in-session rebuild) starts a new grid: the old one's pictures say nothing about it.
        if hellosThisConnection > 1 { surfaceShownForGrid = false }
        hostCapsKnown = true
        hostSupportsDarko = darko
        lastHostSupportsDarko = darko
        keyframeAppliedSinceHello = false
        keyframeWaitTimedOut = false
        keyframeGraceToken &+= 1
        // What the handshake's QUALITY said: the mode's, else the app's own (a re-HELLO repeats the last one sent).
        qualityInForce = handshakeQuality ?? qualityInForce ?? appQuality
        syncQuality()   // the mode changed while the HELLO hopped here
        if darko {
            needsReconnectForStockFallback = false
        } else {
            updateStockFallback()
            say("darko: stock Glass Act Host — \(fidelityMode.title) is best effort")
            armKeyframeGrace(generation: generation)
            askForTileOnlyReconnectIfNeeded(generation: generation)   // last: the app may detach and dial here
        }
    }

    /// The picture hidden for a lossless keyframe (main): shown, best effort, if none has applied after
    /// `strictKeyframeGraceSeconds`.
    private func armKeyframeGrace(generation: UInt64) {
        let token = keyframeGraceToken
        DispatchQueue.main.asyncAfter(deadline: .now() + max(strictKeyframeGraceSeconds, 0)) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isAttached, generation == self.generation, token == self.keyframeGraceToken,
                      !self.keyframeAppliedSinceHello else { return }
                let wasHidden = self.shouldHidePictureUntilExactKeyframe
                self.keyframeWaitTimedOut = true
                if wasHidden, !self.shouldHidePictureUntilExactKeyframe {
                    self.say("darko: no lossless keyframe after \(self.strictKeyframeGraceSeconds) s; "
                             + "showing the picture, best effort")
                }
            }
        }
    }

    /// Strict Lossless on a dial that offered video, to a stock Host (main): that Host streams video and may never
    /// send a lossless keyframe, so the app is asked once to dial again without video. The picture stays hidden
    /// for at most `tileOnlyReconnectGraceSeconds` meanwhile; with no handler it shows, best effort.
    private func askForTileOnlyReconnectIfNeeded(generation: UInt64) {
        guard fidelityMode == .strictLossless, dialedOffersVideo, !tileOnlyReconnectAsked, !tileOnlyDialPending else {
            return
        }
        tileOnlyReconnectAsked = true
        guard let reconnect = onStockHostNeedsTileOnlyReconnect else {
            say("darko: stock Glass Act Host offers video; reconnect without video for Strict Lossless")
            return
        }
        awaitingTileOnlyReconnect = true
        tileOnlyDialPending = true
        say("darko: stock Glass Act Host — reconnecting without video for Strict Lossless")
        DispatchQueue.main.asyncAfter(deadline: .now() + max(tileOnlyReconnectGraceSeconds, 0)) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isAttached, generation == self.generation,
                      self.awaitingTileOnlyReconnect else { return }
                self.awaitingTileOnlyReconnect = false
                self.say("darko: no reconnect without video came; showing the picture, best effort")
            }
        }
        reconnect()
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
            hostFeatures = hello.features
            activeFeatures = features.intersection(hello.features)
            if !activeFeatures.contains(.inputLease) {
                inputLeaseOpen = true
                inputLeasePaused = false
                inputLeasePauseReason = nil
            } else if !lease.isOpen {
                inputLeaseOpen = false
            }
            drainLeases()
        case .fidelityState(let state):
            fidelityState = state
        case .audioState(let state):
            audioState = state
        case .lockState(let state):
            lockState = state
            onLockState?(state)
        case .unlockResult(let result):
            onUnlockResult?(result)
        case .overviewState(let state):
            onOverviewState?(state)
        case .windowAaCaps(let caps):
            windowAaCaps = caps
            onWindowAaCaps?(caps)
        case .windowAaState(let state):
            windowAaState = state
        case .inputLease:
            break   // taken in on the engine queue (`leaseArrivedOnQueue`)
        case .inputResyncAck(let ack):
            guard activeFeatures.contains(.inputLease) else { return }
            resyncAckArrived(ack)
        case .menuBarTree(let tree):
            onMenuBarTree?(tree)
        case .menuBarResult(let result):
            onMenuBarResult?(result)
        case .curtainState(let state):
            curtainState = state
            onCurtainState?(state)
        case .agentStatus(let status):
            agentStatus = status
            onAgentStatus?(status)
        case .appList(let list):
            onAppList?(list)
        case .appLaunchResult(let result):
            onAppLaunchResult?(result)
        case .humanTextResult(let result):
            onHumanTextResult?(result)
        case .secureInputState(let state):
            hostSecureInputActive = state.secure
        case .fileState(let state):
            if activeFeatures.contains(.fileDrop) { onFileState?(state) }
        case .fileActionResult(let result):
            if activeFeatures.contains(.fileDrop) { onFileActionResult?(result) }
        case .fileCopied(let copied):
            if activeFeatures.contains(.fileFetch) { onFileCopied?(copied) }
        case .fileGetState(let state):
            if activeFeatures.contains(.fileFetch) { onFileGetState?(state) }
        case .remoteMicCaps(let caps):
            remoteMicCaps = caps
            onRemoteMicCaps?(caps)
        case .remoteMicState(let state):
            remoteMicState = state
            onRemoteMicState?(state)
        case .fidelitySet, .audioSet, .unlockRequest, .overviewRequest, .overviewCancel, .windowAaSet, .inputStamp,
             .inputResync, .inputLeaseAck, .menuBarRequest, .menuBarInvoke, .curtainSet, .agentControl, .appListRequest,
             .appLaunch, .humanTextSend, .remoteMicStart, .remoteMicAudio, .remoteMicStop,
             .fileOffer, .fileChunk, .fileCancel, .fileAction, .fileCopiedRequest, .fileGet, .fileGetAck,
             .fileGetCancel, .unknown:
            break   // Viewer → Host messages, or a newer Host's
        }
    }

    private func thumbnailArrived(_ thumbnail: OverviewThumbAssembler.Thumbnail, generation: UInt64) {
        guard isAttached, generation == self.generation else { return }
        onOverviewThumb?(thumbnail)
    }

    private func fileBytesArrived(_ part: DarkoFileBytes, generation: UInt64) {
        guard isAttached, generation == self.generation, activeFeatures.contains(.fileFetch) else { return }
        onFileBytes?(part)
    }

    /// A menu tree too large to go inline, from the bulk stream.
    private func menuTreeArrived(_ tree: DarkoMenuBarTree, generation: UInt64) {
        guard isAttached, generation == self.generation else { return }
        onMenuBarTree?(tree)
    }

    private func say(_ line: String) {
        Self.log.info("\(line, privacy: .public)")
        onLog?(line)
    }

    // MARK: - Pictures and sound

    /// A picture flipped (main; `ViewerController.onPicturePresented` when attached to a controller): lip sync, and
    /// the lease's presented surface.
    func picturePresented(captureTimestampsUS: [UInt64], presentedUS: UInt64) {
        playback?.picturePresented(captureTimestampsUS: captureTimestampsUS, presentedUS: presentedUS)
        if isAttached { surfaceShownForGrid = true }
        drainLeases()
        if !lease.isOpen { noteSurfacePresented() }
    }

    /// Real content reached the canvas (`ViewerController.onPictureReady` when attached to a controller; a headless
    /// session's caller otherwise, once the current grid's first picture is on screen): a presented surface for the
    /// lease, and the current grid has shown a picture (a static desktop's checkpoint may follow).
    func pictureReady() {
        guard isAttached else { return }
        surfaceShownForGrid = true
        drainLeases()
        if !lease.isOpen { noteSurfacePresented() }
    }

    /// Bytes of the darko stream with their arrival time (Viewer mach µs), for a session attached with
    /// `attach(engine:queue:)`. Any thread.
    nonisolated func receiveDarkoStream(_ data: Data, arrivalUS: UInt64) {
        streamBytes(data, arrivalUS: arrivalUS, generation: shared.withLock { $0.generation })
    }

    /// The darko stream ended mid-session (a partial message is garbage). Any thread.
    nonisolated func darkoStreamDidReset() {
        streamReset(generation: shared.withLock { $0.generation })
    }

    /// Bytes of the bulk stream (`0xDB`), for a session attached with `attach(engine:queue:)`. Any thread; the work
    /// moves to the bulk queue at once.
    nonisolated func receiveDarkoBulkStream(_ data: Data) {
        bulkBytes(data, generation: shared.withLock { $0.generation })
    }

    /// The bulk stream ended mid-session: any snapshot in progress is dropped. Any thread.
    nonisolated func darkoBulkStreamDidReset() {
        bulkReset(generation: shared.withLock { $0.generation })
    }

    private nonisolated func streamBytes(_ data: Data, arrivalUS: UInt64, generation: UInt64) {
        pump.withLockUnchecked { $0.feed(data, arrivalUS: arrivalUS, generation: generation) }
    }

    private nonisolated func streamReset(generation: UInt64) {
        pump.withLockUnchecked { $0.reset(generation: generation) }
    }

    private nonisolated func bulkBytes(_ data: Data, generation: UInt64) {
        let bulkPump = bulkPump
        bulkQueue.async { bulkPump.feed(data, generation: generation) }
    }

    private nonisolated func bulkReset(generation: UInt64) {
        let bulkPump = bulkPump
        bulkQueue.async { bulkPump.reset(generation: generation) }
    }

}

extension DarkoViewerSession.QualityPrefs {
    init(_ fallback: StockHostFallback) {
        self.init(floor: Int(fallback.qualityFloor), motionPreference: fallback.motionPreference)
    }
}

/// The darko stream's deframer and the output it feeds.
private struct StreamPump {
    private var generation: UInt64 = 0
    private var deframer = DarkoStreamDeframer()
    private var playback: (any DarkoAudioPlayback)?
    /// A known type's body didn't parse (a peer bug, on a reliable stream): the rest of this stream is dropped.
    private var malformed = false

    mutating func begin(generation: UInt64, playback: (any DarkoAudioPlayback)?) {
        self.generation = generation
        self.playback = playback
        reset(generation: generation)
    }

    mutating func reset(generation: UInt64) {
        guard generation == self.generation else { return }
        deframer = DarkoStreamDeframer()
        malformed = false
    }

    mutating func feed(_ data: Data, arrivalUS: UInt64, generation: UInt64) {
        guard generation == self.generation, !malformed, let playback else { return }
        deframer.append(data)
        while let (type, body) = deframer.next() {
            if let message = AudioStreamMessage.parseBody(type: type, body) {
                playback.receive(message, arrivalUS: arrivalUS)
            } else if AudioStreamMessage.isKnownType(type) {
                malformed = true
                return
            }
        }
    }
}

/// The bulk stream's deframer, the snapshots' assembler, the large menu trees and app lists and a file's bytes, apart
/// from the audio's.
/// Confined to the session's bulk queue.
private final class BulkPump: @unchecked Sendable {
    typealias Deliver = @Sendable (OverviewThumbAssembler.Thumbnail) -> Void
    typealias DeliverMenu = @Sendable (DarkoMenuBarTree) -> Void
    typealias DeliverApps = @Sendable (DarkoAppList) -> Void
    typealias DeliverFile = @Sendable (DarkoFileBytes) -> Void
    private var generation: UInt64 = 0
    private var deframer = DarkoStreamDeframer()
    private var assembler = OverviewThumbAssembler()
    private var deliver: Deliver?
    private var deliverMenu: DeliverMenu?
    private var deliverApps: DeliverApps?
    private var deliverFile: DeliverFile?

    func begin(generation: UInt64, deliver: Deliver?, deliverMenu: DeliverMenu?, deliverApps: DeliverApps?,
               deliverFile: DeliverFile?) {
        self.generation = generation
        self.deliver = deliver
        self.deliverMenu = deliverMenu
        self.deliverApps = deliverApps
        self.deliverFile = deliverFile
        reset(generation: generation)
    }

    func reset(generation: UInt64) {
        guard generation == self.generation else { return }
        deframer = DarkoStreamDeframer()
        assembler.reset()
    }

    func cancelAll(generation: UInt64) {
        if generation == self.generation { assembler.reset() }
    }

    func feed(_ data: Data, generation: UInt64) {
        guard generation == self.generation, let deliver, let deliverMenu, let deliverApps, let deliverFile
        else { return }
        deframer.append(data)
        while let (type, body) = deframer.next() {
            switch DarkoStreamType(rawValue: type) {
            case .menuTree:
                if let tree = DarkoMenuBarTree.decode(body: body) { deliverMenu(tree) }
            case .appList:
                if let list = DarkoAppList.decode(body: body) { deliverApps(list) }
            case .fileBytes:
                if let part = DarkoFileBytes.decode(body: body) { deliverFile(part) }
            case .overviewThumb:
                if let chunk = OverviewThumbChunk.decode(body: body), let thumbnail = assembler.receive(chunk) {
                    deliver(thumbnail)
                }
            default:
                break   // a newer Host's, or the darko stream's own types
            }
        }
    }
}

/// Encoded secret bytes on their way to the engine queue: one owner, wiped in place once sent.
private final class SecretBytes: @unchecked Sendable {   // confined: main, then the engine queue
    private(set) var bytes: [UInt8]

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    func wipe() {
        DarkoSecret.wipe(&bytes)
    }
}
