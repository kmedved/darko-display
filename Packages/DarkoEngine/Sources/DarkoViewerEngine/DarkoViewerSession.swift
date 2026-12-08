// DarkoEngine — the Viewer side of darko-display's extensions (engine blueprint §3, §4, §6; extras blueprint §1–§4;
// M3 blueprint §1.3, §2.3, §3.3, §4.4): the fidelity mode, the Mac's sound, the M2 extras (Auto-Unlock, All Screens,
// per-window Aa, the input freshness lease) and the M3 ones (the Mac's menu bar, the Privacy Curtain, Picture in
// Picture's sound) for DarkoViewer (Mac) and DarkoDisplay (iOS), attached to a Glass Act ViewerController before it
// starts.

public import Foundation
public import Observation
public import GlassActCore
public import GlassActSession
public import GlassActTransport
public import DarkoCore
import DarkoAudioWire
import DarkoAudioPlayout
import os

/// One Viewer's darko-display controls and state, across its connections (attach per dial, detach at its end).
///
/// **Negotiation.** On every HELLO (`ViewerEngine.onHello`, on the apply queue, before the engine answers) the
/// session reads the Host's caps. A darko Host (`DarkoWire.capsBit`) gets `EXT_HELLO` (`features`), the current
/// `FIDELITY_SET` and `AUDIO_SET` right there, so they reach it ahead of `HELLO_OK` on the ordered control stream and
/// the mode is in force before the first encode tick. The Host's `EXT_HELLO` says what it offers (`hostFeatures`);
/// what both offer is in force (`activeFeatures`). A stock Glass Act Host gets nothing of ours: the session applies
/// `StockHostFallbackPolicy` instead (QUALITY prefs at the handshake, the picture hidden until the first lossless
/// keyframe in Strict Lossless, and `needsReconnectForStockFallback` when a switch needs other video decoders). A
/// first dial in Strict Lossless that offered video to a Host that turns out stock asks the app to dial again
/// without video (`onStockHostNeedsTileOnlyReconnect`): that Host streams video and may never send a lossless
/// keyframe, so the picture would otherwise wait for one forever.
///
/// **Quality.** Compressed always caps: `FIDELITY_SET` carries `effectiveCompressedParams` (automatic caps filled
/// in from `CompressedParams.default`). QUALITY follows the mode live too (`qualityPrefs(for:hostSupportsDarko:)`):
/// smooth motion in Compressed, sharpness in Strict on a stock Host, and back to the app's own preferences in Hybrid;
/// the live message carries the presented scale the controller last sent.
///
/// **Sound.** The darko stream's (`0xDA`) bytes leave the apply queue at once for the session's audio queue, where an
/// `AudioStreamDeframer` turns them into `AUDIO_FORMAT` / `AUDIO_PACKETS` for the output (`AudioOutput`); presented
/// pictures go to it for lip sync. The path's away (WAN, ICE, peer-to-peer Wi‑Fi, relayed: `setAway`) is not the
/// scene's foreground (`setSceneActive`), nor is Picture in Picture (`setPictureInPicture`), and the link's round trip
/// reaches the output once a second, so a WAN or TURN path never reads as a Mac clock step.
///
/// **All Screens.** Snapshots ride the bulk stream (`0xDB`) only, into their own `DarkoStreamDeframer` and
/// `OverviewThumbAssembler` on their own queue: nothing of them touches the audio's stream.
///
/// **Menu bar and curtain** (`.menuBar`, `.privacyCurtain`). A `MENUBAR_TREE` comes inline (`DARKO_EXT 0x61`) or, when
/// over 8 KiB, as bulk TLV `0x20` (decoded on the bulk queue): both reach `onMenuBarTree`, and the app correlates by
/// token and version. `MENUBAR_RESULT` reaches `onMenuBarResult`, `CURTAIN_STATE` `curtainState` and
/// `onCurtainState`.
///
/// **Input freshness lease** (with `.inputLease` in force): every input the person makes is stamped at recognition
/// (`controller.onPrepareInput`, on main, before the hop to the engine queue) with the Host's current lease, or
/// dropped once that lease has aged out ("Connection paused"; releases still go). After a fresh lease and a presented
/// surface the session sends `INPUT_RESYNC`; the gate reopens only on the Host's `INPUT_RESYNC_ACK` for it. Every
/// lease is echoed at once (`INPUT_LEASE_ACK`), so the Host can let go of a held button or key itself when the echoes
/// stop. A menu press (`sendMenuBarInvoke`) passes the same gate and carries the same stamp. The lease's timing is the
/// Host's age limit alone: the path's away (`isAwayPath`, peer-to-peer Wi‑Fi included) is the sound's and never
/// loosens it. Every input dropped here counts by why (`InputLeaseCounters`: the gate closed before it first opened,
/// paused, or resyncing on a new generation; a stale grid; no connection; the app's shut gate), the controller's 5 s
/// stats line carries this interval's (`inputDropFields`, through `ViewerController.telemetryExtraFields`), and a
/// dropped click logs `input_drop side=viewer …` with the lease's generation and age as it happens (Wave 11).
///
/// A lease is taken in on the controller's queue, not main (Wave 10C): stamped with its arrival there (`leaseClock`)
/// and echoed there at once, so a busy main thread (a session window being made, a menu open) neither ages it nor
/// holds its echo. The gate itself stays on main; every read of it there first hands it the leases already in
/// (`drainLeases`), in order, with their arrival times. The echo goes off main only while main is alive
/// (`mainAliveWindowUS`, refreshed by the 100 ms housekeeping): a Viewer whose UI is wedged stops echoing, and the
/// Host's held-input watchdog lets go of what it holds, as before.
///
/// With `.leaseAcrossRescale` in force the Host keeps the generation across an in-session rebuild that only rescales
/// the capture. A move or a press mapped in a grid the engine has already left is dropped: at recognition
/// (`ViewerController.inputGridIsCurrent`), and again on the controller's queue right before the send
/// (`ViewerController.dropsInputMappedInLeftGrid`), since a HELLO already queued there can install the new grid and
/// answer HELLO_OK in between. Releases, keys and scrolls go. Offered by default on macOS only
/// (`defaultFeatures`): on iOS the canvas and trackpad mappers take a new grid asynchronously (`updateUIView`), after
/// the engine's `gridEpoch` has moved, and its input carries no epoch (`sendInput`), so a tap in between would carry
/// old-grid coordinates under the kept generation (Wave 10C-1 review, Sol).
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

    /// What this Viewer offers in its `EXT_HELLO` (default: everything this build implements).
    public let features: DarkoFeatures

    /// The clock the input lease reads (monotonic µs), on main and on the controller's queue (a lease's arrival,
    /// main's liveness). Tests drive it.
    public var leaseClock: @Sendable () -> UInt64 {
        get { clock.withLock { $0.read } }
        set { clock.withLock { $0.read = newValue } }
    }
    /// The clock boxed in a struct. A bare function type as the lock's state was re-abstracted by every `withLock`
    /// (its `inout` writeback wrapped the stored closure in one more thunk on each read), so each read went one call
    /// deeper: after ~100 s of leases (8 a second) and housekeeping (10), a read overflowed the controller queue's
    /// stack (live, Studio ↔ Air R7, 2026-12-07). A struct's stored closure keeps its own representation.
    private struct LeaseClock: Sendable {
        var read: @Sendable () -> UInt64
    }
    private nonisolated let clock = OSAllocatedUnfairLock(initialState: LeaseClock(read: { MonotonicClock.nowUS }))
    /// `leaseClock`, from any thread.
    nonisolated func leaseNowUS() -> UInt64 { clock.withLock { $0.read }() }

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
    /// The Host's last `UNLOCK_RESULT`.
    public private(set) var lastUnlockResult: DarkoUnlockResult?
    /// The Host's last `OVERVIEW_STATE`.
    public private(set) var lastOverviewState: DarkoOverviewState?
    /// The Host's per-window Aa capabilities (`WINDOW_AA_CAPS`).
    public private(set) var windowAaCaps: DarkoWindowAaCaps?
    /// The Host's last `WINDOW_AA_STATE`.
    public private(set) var windowAaState: DarkoWindowAaState?
    /// The Host's last `CURTAIN_STATE` (nil before any this connection).
    public private(set) var curtainState: DarkoCurtainState?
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
    /// The stock-host fallback for the current mode (nil on a darko Host, or before the HELLO).
    public private(set) var stockFallback: StockHostFallback?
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
    public private(set) var qualityInForce: QualityPrefs?

    /// Strict Lossless the Host doesn't enforce (a stock Glass Act Host): the badge says "best effort".
    public var isBestEffortStrictLossless: Bool {
        mode == .strictLossless && hostCapsKnown && !hostSupportsDarko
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

    /// Main actor: every `FIDELITY_STATE` / `AUDIO_STATE` from the Host, as it arrives.
    @ObservationIgnored public var onFidelityStateChange: ((FidelityState) -> Void)?
    @ObservationIgnored public var onAudioStateChange: ((DarkoAudioState) -> Void)?
    /// Main actor: every `LOCK_STATE` / `UNLOCK_RESULT` (Auto-Unlock's `AutoUnlockController` inputs).
    @ObservationIgnored public var onLockState: ((DarkoLockState) -> Void)?
    @ObservationIgnored public var onUnlockResult: ((DarkoUnlockResult) -> Void)?
    /// Main actor: every `OVERVIEW_STATE`, and every whole snapshot from the bulk stream.
    @ObservationIgnored public var onOverviewState: ((DarkoOverviewState) -> Void)?
    @ObservationIgnored public var onOverviewThumb: ((OverviewThumbAssembler.Thumbnail) -> Void)?
    /// Main actor: every `WINDOW_AA_CAPS` / `WINDOW_AA_STATE`.
    @ObservationIgnored public var onWindowAaCaps: ((DarkoWindowAaCaps) -> Void)?
    @ObservationIgnored public var onWindowAaState: ((DarkoWindowAaState) -> Void)?
    /// Main actor: every `MENUBAR_TREE`, inline or from the bulk stream (an answer by its token, or an unasked top
    /// level with token 0), and every `MENUBAR_RESULT`.
    @ObservationIgnored public var onMenuBarTree: ((DarkoMenuBarTree) -> Void)?
    @ObservationIgnored public var onMenuBarResult: ((DarkoMenuBarResult) -> Void)?
    /// Main actor: every `CURTAIN_STATE` (also kept as `curtainState`).
    @ObservationIgnored public var onCurtainState: ((DarkoCurtainState) -> Void)?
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
    @ObservationIgnored public var tileOnlyReconnectGraceSeconds = 5.0
    /// How long a Strict Lossless dial without video keeps the picture hidden waiting for the stock Host's first
    /// lossless keyframe (from each HELLO) before it shows, best effort (`keyframeWaitTimedOut`).
    @ObservationIgnored public var strictKeyframeGraceSeconds = 3.0

    // MARK: Wiring

    /// What the controller's queue reads (in `onHello`) and the main actor writes.
    private struct Shared: Sendable {
        var generation: UInt64 = 0
        var features: DarkoFeatures = DarkoViewerSession.defaultFeatures
        var set = DarkoFidelitySet(mode: .hybridAuto)
        var mode = FidelityMode.hybridAuto
        var audio = DarkoAudioSet(enabled: false)
        var av1Available = false
        var hostCapsKnown = false
        var darko = false
        var keyframesAtHello = 0
        /// The lossless-keyframe poll runs (`pollKeyframes`): only on a stock Host dialed in Strict Lossless, the one
        /// session whose picture waits for that keyframe. `keyframePollToken` names the run that may go on.
        var keyframePollArmed = false
        var keyframePollToken: UInt64 = 0
        /// The mode this connection was dialed in (`dialedMode`).
        var dialedMode = FidelityMode.hybridAuto
        /// `.inputLease` is in force as the controller's queue sees it (from the Host's `EXT_HELLO`).
        var leaseActive = false
        /// Leases the controller's queue took in and main's gate hasn't yet (`drainLeases`), in order.
        var pendingLeases: [PendingLease] = []
        /// Leases dropped from a full `pendingLeases` (main wedged for over `maxPendingLeases` heartbeats).
        var pendingLeasesDropped = 0
        /// `sendInput`'s inputs dropped on the engine queue (`InputLeaseCounters.droppedForLeftGridOnQueue`).
        var leftGridDropsOnQueue = 0
        var sentSet: DarkoFidelitySet?
        var sentAudio: DarkoAudioSet?
        var extensionsSent = 0
        var qualityPoliciesSent = 0
        var lastQualityScalePct = 0
    }
    private nonisolated let shared = OSAllocatedUnfairLock(initialState: Shared())

    /// One `INPUT_LEASE` as the controller's queue took it in: its arrival (`leaseClock`), and whether it was echoed
    /// there.
    struct PendingLease: Sendable {
        var lease: DarkoInputLease
        var arrivalUS: UInt64
        var echoedOffMain: Bool
    }

    /// At most this many leases wait for main (the oldest go first): 32 s of heartbeats at 125 ms. The newest is the
    /// one that matters; an older one of its generation adds nothing.
    nonisolated static let maxPendingLeases = 256

    /// When main last showed it was alive (`leaseClock`): the housekeeping tick, and every hand-over of leases. The
    /// controller's queue echoes a lease itself only while this is within `mainAliveWindowUS`.
    private nonisolated let mainAliveUS = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    /// How long main may go quiet and the controller's queue still echo leases for it (2 s). Longer, the Viewer is
    /// treated as gone: nothing is echoed until main is back, so the Host lets go of the input it holds.
    public nonisolated static let mainAliveWindowUS: UInt64 = 2_000_000

    /// The controller's queue echoes a lease arriving at `nowUS` itself: main was alive within `mainAliveWindowUS`.
    public nonisolated static func echoesOffMain(nowUS: UInt64, mainAliveUS: UInt64) -> Bool {
        nowUS <= mainAliveUS || nowUS - mainAliveUS <= mainAliveWindowUS
    }

    /// Main: main is alive now.
    private func noteMainAlive() {
        let now = leaseClock()
        mainAliveUS.withLock { $0 = max($0, now) }
    }

    /// Whether the lossless-keyframe poll runs for a HELLO: on a stock Host (no `DarkoWire.capsBit`), on a connection
    /// dialed in Strict Lossless. Nowhere else does anything wait for that keyframe (`shouldHidePictureUntilExactKeyframe`
    /// needs both); a darko Host's Hybrid or video session may never send one, and the poll ran at 40 Hz for good.
    public nonisolated static func armsKeyframePoll(hostSupportsDarko: Bool, dialedMode: FidelityMode) -> Bool {
        !hostSupportsDarko && dialedMode == .strictLossless
    }

    /// The darko stream's bytes, deframed on `audioQueue`.
    private nonisolated let audioQueue = DispatchQueue(label: "darko.viewer.audio-stream", qos: .userInteractive)
    private nonisolated let pump = StreamPump()
    /// The bulk stream's bytes, deframed and reassembled on `bulkQueue` (never the audio's queue).
    private nonisolated let bulkQueue = DispatchQueue(label: "darko.viewer.bulk-stream", qos: .utility)
    private nonisolated let bulkPump = BulkPump()

    @ObservationIgnored private var engine: ViewerEngine?
    @ObservationIgnored private var engineQueue: DispatchQueue?
    @ObservationIgnored private weak var controller: ViewerController?
    @ObservationIgnored private var playback: (any DarkoAudioPlayback)?
    @ObservationIgnored private let makePlayback: @MainActor () -> any DarkoAudioPlayback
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
    /// The input lease's Viewer side (main actor).
    @ObservationIgnored private let lease = ViewerInputLeaseState()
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
    @ObservationIgnored private var leaseCountersStorage = InputLeaseCounters()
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

    /// What a Viewer offers by default: everything on macOS; elsewhere all but `.leaseAcrossRescale`, whose stale-grid
    /// drop needs input mapped in step with the engine's grid (iOS maps it asynchronously and sends no `gridEpoch`).
    /// Without it the Host starts a new generation at every rebuild, as before Wave 10C-1.
    public static nonisolated let defaultFeatures = defaultFeatures(macOS: isMacOS)

    public static nonisolated func defaultFeatures(macOS: Bool) -> DarkoFeatures {
        macOS ? .all : DarkoFeatures.all.subtracting(.leaseAcrossRescale)
    }

    #if os(macOS)
    private static nonisolated let isMacOS = true
    #else
    private static nonisolated let isMacOS = false
    #endif

    /// `playback`: the sound's output (default: a new `AudioOutput` at the first attach). `features`: what this
    /// Viewer offers in its `EXT_HELLO` (`defaultFeatures`).
    public init(fidelityMode: FidelityMode = .default, compressedParams: CompressedParams = .automatic,
                audioEnabled: Bool = true, audioSource: AudioRequestSource = .followSharedContent,
                av1Available: Bool = false, features: DarkoFeatures = DarkoViewerSession.defaultFeatures,
                playback: (any DarkoAudioPlayback)? = nil) {
        mode = fidelityMode
        params = compressedParams
        audioOn = audioEnabled
        source = audioSource
        self.av1Available = av1Available
        self.features = features
        self.playback = playback
        makePlayback = { AudioOutput() }
        let set = Self.fidelitySet(mode: fidelityMode, params: compressedParams)
        let audio = DarkoAudioSet(enabled: audioEnabled, source: audioSource)
        shared.withLock { s in
            s.features = features
            s.set = set
            s.mode = fidelityMode
            s.audio = audio
            s.av1Available = av1Available
        }
        lease.onPaused = { [weak self] reason in self?.leasePaused(reason) }
        lease.onResumed = { [weak self] in self?.leaseResumed() }
        lease.onNeedsResync = { [weak self] resync in self?.leaseNeedsResync(resync) }
        lease.onResyncReady = { [weak self] in self?.scheduleResyncFlush() }
    }

    /// The `FIDELITY_SET` for a mode: the Compressed parameters travel with `.compressed` only, with every automatic
    /// (0) cap filled in (`effectiveCompressedParams`).
    public nonisolated static func fidelitySet(mode: FidelityMode, params: CompressedParams) -> DarkoFidelitySet {
        DarkoFidelitySet(mode: mode, params: mode == .compressed ? effectiveCompressedParams(params) : .automatic)
    }

    /// Compressed's caps where its parameters leave them automatic (0): `CompressedParams.default` (3.5 Mbit/s of
    /// video, 1.5 Mbit/s of tiles, a 75 % capture, video held). Compressed is for thin links, and an automatic cap is
    /// none at all. `DarkoHostSession` fills in the same (`compressedDefaults`) for a Viewer that sends zeros.
    public nonisolated static let compressedDefaults = CompressedParams.default

    /// `params` with each automatic (0) cap replaced by `compressedDefaults`'; all-automatic parameters are
    /// `compressedDefaults` whole. A capture scale of 100 stays native.
    public nonisolated static func effectiveCompressedParams(_ params: CompressedParams) -> CompressedParams {
        let d = compressedDefaults
        guard params != .automatic else { return d }
        return CompressedParams(maxVideoKbps: params.maxVideoKbps > 0 ? params.maxVideoKbps : d.maxVideoKbps,
                                maxTileKbps: params.maxTileKbps > 0 ? params.maxTileKbps : d.maxTileKbps,
                                captureScalePct: params.captureScalePct > 0 ? params.captureScalePct
                                    : d.captureScalePct,
                                holdVideo: params.holdVideo)
    }

    /// QUALITY's floor and motion preference (`ViewerController.setQualityPrefs`'s arguments).
    public struct QualityPrefs: Equatable, Sendable {
        /// A Glass Act `QualityFloor` (`StockHostFallback.QualityFloor`).
        public var floor: Int
        /// `StockHostFallback.MotionPreference`: 0 automatic, 1 sharpness, 2 smooth motion.
        public var motionPreference: Int

        public init(floor: Int, motionPreference: Int) {
            self.floor = floor
            self.motionPreference = motionPreference
        }

        /// Automatic floor, automatic motion: Glass Act's own balance.
        public static let balanced = QualityPrefs(floor: Int(StockHostFallback.QualityFloor.automatic),
                                                  motionPreference: StockHostFallback.MotionPreference.automatic)

        public init(_ fallback: StockHostFallback) {
            self.init(floor: Int(fallback.qualityFloor), motionPreference: fallback.motionPreference)
        }

        public var prefersSharpness: Bool { motionPreference == StockHostFallback.MotionPreference.preferSharpness }
        public var prefersSmoothMotion: Bool {
            motionPreference == StockHostFallback.MotionPreference.preferSmoothMotion
        }
    }

    /// The QUALITY a mode asks for, nil where it leaves the app's own: Compressed asks for smooth motion (on any
    /// Host), Strict Lossless on a stock Host for sharpness and a high floor. Sent at the handshake
    /// (`initialQualityPolicy`) and live, at every mode change.
    public nonisolated static func qualityPrefs(for mode: FidelityMode, hostSupportsDarko: Bool) -> QualityPrefs? {
        switch mode {
        case .compressed: QualityPrefs(StockHostFallbackPolicy.fallback(for: .compressed))
        case .strictLossless where !hostSupportsDarko: QualityPrefs(StockHostFallbackPolicy.fallback(for: mode))
        case .hybridAuto, .strictLossless: nil
        }
    }

    /// Decoders that offer no video: the Host then sends lossless tiles only.
    public nonisolated static let noVideoDecoders = ViewerVideoDecoders(caps: 0) { _ in nil }

    /// The decoders for the next dial: `base`, except Strict Lossless against a known stock Host, which gets none
    /// (a stock Host can't be told not to send video). `knownStockHost`: nil = what the last connection found.
    /// The first call after `onStockHostNeedsTileOnlyReconnect` counts the Host as stock whatever `knownStockHost`
    /// says (the app may not have noted it yet).
    public func videoDecoders(base: ViewerVideoDecoders, knownStockHost: Bool? = nil) -> ViewerVideoDecoders {
        let pending = tileOnlyDialPending
        tileOnlyDialPending = false
        let stock = pending || (knownStockHost ?? (lastHostSupportsDarko == false))
        let offersVideo = !stock || StockHostFallbackPolicy.fallback(for: mode, av1Available: av1Available).offersVideo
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
    /// `dialedWithVideo`: whether the dial offers video decoders (nil: what the last `videoDecoders(base:)` gave,
    /// else yes). The controller's QUALITY preferences (`setQualityPrefs`, set before this) are the app's own,
    /// which Hybrid keeps. Its `onPictureReady` and `onPathChange`, set before this, are chained, not replaced.
    public func attach(to controller: ViewerController, away: Bool = false, dialedWithVideo: Bool? = nil) {
        let app = QualityPrefs(floor: controller.qualityFloor, motionPreference: controller.qualityMotionPreference)
        appAway = away
        pathAway = Self.isAwayPath(controller.pathInfo)
        let generation = begin(engine: controller.engine, queue: controller.queue, away: appAway || pathAway,
                               dialedWithVideo: dialedWithVideo, appQuality: app)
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
        // The stats line's input drops of ours (Wave 11), beside the controller's own.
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
    /// `darkoBulkStreamDidReset`; pictures through `picturePresented`; input through `sendInput`. `appQuality`: the
    /// QUALITY preferences the caller gave the engine itself (none: `.balanced`).
    public func attach(engine: ViewerEngine, queue: DispatchQueue, away: Bool = false, dialedWithVideo: Bool? = nil,
                       appQuality: QualityPrefs = .balanced) {
        appAway = away
        pathAway = false
        _ = begin(engine: engine, queue: queue, away: away, dialedWithVideo: dialedWithVideo, appQuality: appQuality)
    }

    private func begin(engine: ViewerEngine, queue: DispatchQueue, away: Bool, dialedWithVideo: Bool?,
                       appQuality: QualityPrefs) -> UInt64 {
        detach()
        let dialed = mode
        let generation = shared.withLock { s -> UInt64 in
            s.generation &+= 1
            s.hostCapsKnown = false
            s.darko = false
            s.keyframesAtHello = 0
            s.keyframePollArmed = false
            s.dialedMode = dialed
            s.leaseActive = false
            s.pendingLeases.removeAll()
            s.sentSet = nil
            s.sentAudio = nil
            return s.generation
        }
        noteMainAlive()
        self.engine = engine
        engineQueue = queue
        isAttached = true
        dialedMode = mode
        dialedOffersVideo = dialedWithVideo ?? nextDialOffersVideo ?? true
        nextDialOffersVideo = nil
        self.appQuality = appQuality
        hybridQuality = mode == .hybridAuto ? appQuality : .balanced
        resetConnectionState()
        let output = playback ?? makePlayback()
        playback = output
        let pump = pump
        audioQueue.async { pump.begin(generation: generation, playback: output) }
        let bulkPump = bulkPump
        let deliver: @Sendable (OverviewThumbAssembler.Thumbnail) -> Void = { [weak self] thumbnail in
            self?.onMain { $0.thumbnailArrived(thumbnail, generation: generation) }
        }
        let deliverMenu: @Sendable (DarkoMenuBarTree) -> Void = { [weak self] tree in
            self?.onMain { $0.menuTreeArrived(tree, generation: generation) }
        }
        bulkQueue.async { bulkPump.begin(generation: generation, deliver: deliver, deliverMenu: deliverMenu) }
        isAway = away
        output.sessionStarted(away: away)
        output.setMuted(muted)
        if appLocked { output.setAppLocked(true) }
        if pictureInPictureActive {
            output.setPictureInPicture(active: true, paused: pictureInPicturePaused)
        }
        queue.async { [weak self, weak engine] in
            guard let self, let engine else { return }
            engine.onHello = { [weak self, weak engine] caps in
                guard let self, let engine else { return }
                self.hostSaidHello(caps: caps, engine: engine, queue: queue, generation: generation)
            }
            engine.onDarkoExtension = { [weak self, weak engine] sub, body in
                self?.hostSent(sub: sub, body: body, generation: generation, engine: engine)
            }
        }
        startHousekeeping()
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
            s.leaseActive = false
            s.pendingLeases.removeAll()
            return s.generation
        }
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
            }
        }
        let pump = pump
        audioQueue.async { pump.end(generation: generation) }
        let bulkPump = bulkPump
        bulkQueue.async { bulkPump.end(generation: generation) }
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
        lastUnlockResult = nil
        lastOverviewState = nil
        windowAaCaps = nil
        windowAaState = nil
        curtainState = nil
        stockFallback = nil
        needsReconnectForStockFallback = false
        keyframeAppliedSinceHello = false
        keyframeWaitTimedOut = false
        keyframeGraceToken &+= 1
        awaitingTileOnlyReconnect = false
        tileOnlyReconnectAsked = false
        qualityInForce = nil
        lease.reset()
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
    @MainActor public func setAppLocked(_ locked: Bool) {
        appLocked = locked
        playback?.setAppLocked(locked)
    }

    /// The scene (iOS) or window went to the background or came back: the sound pauses there (iOS has no
    /// background audio in M1). Separate from the path's away (`setAway`).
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

    /// The path is WAN, Tailscale or relayed (`true`), as the app knows it (Carbon B.2): the sound's jitter target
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

    /// The stream's frame rate, for the sound's one-frame guard.
    public func setStreamFPS(_ fps: Double) {
        guard fps > 0, fps.isFinite else { return }
        playback?.setStreamFPS(max(1, Int(fps.rounded())))
    }

    /// The link's round trip (µs; nil: unknown) for the sound's clock-step rule. A controller's
    /// `transportRTTMedianUS` goes here every second on its own; a headless session's caller calls it.
    public func updateTransportRTT(_ rttUS: UInt64?) {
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

    /// The sound's output (for its refresh, round trip and away settings).
    public var audioPlayback: (any DarkoAudioPlayback)? { playback }

    /// `DARKO_EXT` messages this session sent (all connections).
    public var extensionsSent: Int { shared.withLock { $0.extensionsSent } }
    /// Live QUALITY messages this session sent at mode changes (all connections; not the handshake's).
    public var qualityPoliciesSent: Int { shared.withLock { $0.qualityPoliciesSent } }
    /// The presented scale the last live QUALITY carried.
    public var lastQualityPresentedScalePct: Int { shared.withLock { $0.lastQualityScalePct } }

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
        syncQuality()
    }

    /// QUALITY to the Host when the mode's differs from what the Host has (main): `qualityPrefs(for:)`, or the app's
    /// own in Hybrid. The controller keeps it too (`setQualityPrefs`), so its own QUALITY at the next presented-
    /// scale change, and a re-HELLO's `initialQualityPolicy`, carry the same. The live message carries the
    /// presented scale the controller last sent (`currentPresentedScalePct`; 0 before any, or headless).
    private func syncQuality() {
        guard isAttached, hostCapsKnown, let current = qualityInForce else { return }
        let want = Self.qualityPrefs(for: mode, hostSupportsDarko: hostSupportsDarko) ?? hybridQuality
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
            shared.withLock { s in
                s.qualityPoliciesSent += 1
                s.lastQualityScalePct = scale
            }
        }
        say("darko: QUALITY floor \(want.floor), motion \(want.motionPreference), scale \(scale) % (\(mode.title))")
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

    // MARK: - M2 requests (main)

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
            engine.sendDarkoExtension(sub: DarkoWire.Sub.unlockRequest, body: payload.bytes)
            shared.withLock { $0.extensionsSent += 1 }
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
    /// force, false otherwise). The answer comes as `onWindowAaState`.
    @discardableResult
    public func setWindowAa(_ set: DarkoWindowAaSet) -> Bool {
        guard activeFeatures.contains(.windowAa) else { return false }
        sendToHost(.windowAaSet(set))
        return true
    }

    // MARK: - M3 requests (main)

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
        var stamped = invoke
        if activeFeatures.contains(.inputLease) {
            drainLeases()
            guard let fresh = lease.freshLease(nowUS: leaseClock()) else {
                leaseCountersStorage.menuInvokesRefused += 1
                return false
            }
            stamped.leaseGeneration = UInt32(fresh.generation)
            stamped.leaseToken = fresh.token
            leaseCountersStorage.menuInvokesStamped += 1
        }
        sendToHost(.menuBarInvoke(stamped))
        return true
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

    // MARK: - Input freshness lease (main)

    /// What happens to one input the person just made (`controller.onPrepareInput`, synchronously at recognition):
    /// unchanged without the lease (or for agent input), stamped (`INPUT_STAMP` right ahead of it) while the lease is
    /// fresh, or dropped once it has aged out (releases still go, stamped with the last lease).
    public func prepareInput(kind: UInt8, x: Int32 = 0, y: Int32 = 0, a: Int32 = 0,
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
            leaseCountersStorage.droppedForStaleGrid += 1
            logInputDrop(kind: kind, b: Int(b), reason: "stale_grid", detail: "")
            return .drop
        }
        switch lease.prepareInput(kind: kind, nowUS: nowUS) {
        case .stamp(let stamp):
            leaseCountersStorage.stamped += 1
            let message = DarkoExtMessage.inputStamp(stamp)
            return .allowWithPrefixExtension(sub: message.sub, body: message.encodePayload())
        case .drop:
            // Closed (only a closed gate drops): why, for the stats line and a click's line.
            let reason: ViewerInputPauseReason = if case let .closed(why) = lease.status { why } else { .awaitingFirstLease }
            leaseCountersStorage.dropped += 1
            switch reason {
            case .awaitingFirstLease: leaseCountersStorage.droppedAwaitingFirstLease += 1
            case .leaseExpired: leaseCountersStorage.droppedLeaseExpired += 1
            case .generationChanged: leaseCountersStorage.droppedGenerationChanged += 1
            }
            logInputDrop(kind: kind, b: Int(b), reason: reason.dropLogName, detail: leaseDropDetail(nowUS: nowUS))
            return .drop
        }
    }

    /// What the gate knew as it dropped a click (Wave 11): `gen=4 lease_age_ms=812 max_age_ms=600`, the newest lease's
    /// generation and its age by this Viewer's clock (`lease=none` before any), and `awaiting_ack=1` while a resync
    /// waits for the Host's answer.
    private func leaseDropDetail(nowUS: UInt64) -> String {
        guard let current = lease.lease else { return "lease=none" }
        let ageUS = nowUS > lease.leaseReceivedAtUS ? nowUS - lease.leaseReceivedAtUS : 0
        var detail = "gen=\(current.generation) lease_age_ms=\(ageUS / 1000) max_age_ms=\(current.maxAgeMs)"
        if lease.awaitingHostConfirmation != nil { detail += " awaiting_ack=1" }
        return detail
    }

    /// A click's down or up this session dropped (Wave 11; counted by the caller): its immediate line, through the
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

    /// The app dropped an input the person made because its own door to the Mac was shut (Wave 11: iOS's
    /// `InputGate`, closed while not in session, locked, in the background or with the picture hidden): counted
    /// (`in_drop_gate_closed`), and a click logged as it happens. Main.
    public func noteAppInputDropped(kind: UInt8, b: Int) {
        leaseCountersStorage.droppedByAppGate += 1
        logInputDrop(kind: kind, b: b, reason: "gate_closed", detail: "")
    }

    /// The Viewer's stats line's input drops from this session since the last call (Wave 11; main, through
    /// `ViewerController.telemetryExtraFields` once a line): the lease gate's by why it was closed
    /// (`in_drop_lease_first`, `in_drop_lease_expired`, `in_drop_lease_generation`), a move or press mapped in a grid
    /// the engine had left (`stale_grid` at recognition; `left_grid`, a headless session's on the engine queue), input
    /// with no connection attached (`detached`), the app's shut gate (`gate_closed`) and menu presses refused while the
    /// gate was closed (`menu_closed`). Only the non-zero ones; "" when none.
    public func inputDropFields() -> String {
        let now = inputLeaseCounters
        let before = inputDropsReported
        inputDropsReported = now
        var fields = TelemetryFields()
        fields.drop(ViewerInputPauseReason.awaitingFirstLease.dropLogName, now.droppedAwaitingFirstLease,
                    before.droppedAwaitingFirstLease)
        fields.drop(ViewerInputPauseReason.leaseExpired.dropLogName, now.droppedLeaseExpired, before.droppedLeaseExpired)
        fields.drop(ViewerInputPauseReason.generationChanged.dropLogName, now.droppedGenerationChanged,
                    before.droppedGenerationChanged)
        fields.drop("stale_grid", now.droppedForStaleGrid, before.droppedForStaleGrid)
        fields.drop("left_grid", now.droppedForLeftGridOnQueue, before.droppedForLeftGridOnQueue)
        fields.drop("detached", now.droppedDetached, before.droppedDetached)
        fields.drop("gate_closed", now.droppedByAppGate, before.droppedByAppGate)
        fields.drop("menu_closed", now.menuInvokesRefused, before.menuInvokesRefused)
        return fields.text
    }

    /// One input through `prepareInput` onto the engine (a session attached with `attach(engine:queue:)`; a
    /// controller's go through `controller.sendInput`). False when dropped here. `gridEpoch`: the engine's
    /// `ViewerEngine.gridEpoch` for the grid `x`, `y` were mapped in (nil: unchecked); a move or a press whose grid
    /// the engine has left by its send is dropped there (`ViewerController.queuedInputStillMaps`), as a controller's
    /// (`dropsInputMappedInLeftGrid`), and counted in `droppedForLeftGridOnQueue`.
    @discardableResult
    public func sendInput(kind: UInt8, x: Int, y: Int, a: Int, b: Int, gridEpoch: UInt64? = nil) -> Bool {
        guard let engine, let engineQueue else {
            leaseCountersStorage.droppedDetached += 1
            logInputDrop(kind: kind, b: b, reason: "detached", detail: "")
            return false
        }
        let action = prepareInput(kind: kind, x: Int32(clamping: x), y: Int32(clamping: y), a: Int32(clamping: a),
                                  b: Int32(clamping: b))
        let prefix: (sub: UInt8, body: [UInt8])?
        switch action {
        case .drop:
            return false
        case .allow:
            prefix = nil
        case let .allowWithPrefixExtension(sub, body):
            prefix = (sub, body)
        }
        engineQueue.async { [weak self, weak engine] in
            guard let engine else { return }
            // Not running first (the engine counts it, `ViewerStats.inputsDroppedNotRunning`), then the grid.
            if engine.state == .running,
               !ViewerController.queuedInputStillMaps(kind: kind, mappedInGridEpoch: gridEpoch,
                                                      engineGridEpoch: engine.gridEpoch) {
                self?.shared.withLock { $0.leftGridDropsOnQueue += 1 }
                // Only a button's drop is logged: a move's never hops to main (as `ViewerController`).
                if InputDropLine.isButton(kind) {
                    self?.onMain { $0.logInputDrop(kind: kind, b: b, reason: "left_grid", detail: "") }
                }
                return
            }
            let sent = if let prefix {
                // One control write: the prefix and its input leave in one packet (glassact cdfa877).
                engine.sendInput(kind: kind, x: x, y: y, a: a, b: b, afterDarkoExtension: prefix.sub, body: prefix.body)
            } else {
                engine.sendInput(kind: kind, x: x, y: y, a: a, b: b)
            }
            if !sent, InputDropLine.isButton(kind) {
                self?.onMain { $0.logInputDrop(kind: kind, b: b, reason: "not_running", detail: "") }
            }
        }
        return true
    }

    /// The lease's tallies (this session object, all connections).
    public struct InputLeaseCounters: Equatable, Sendable {
        public var leasesReceived = 0
        public var stamped = 0
        public var dropped = 0
        public var resyncsSent = 0
        public var pauses = 0
        public var surfacesNoted = 0
        /// `INPUT_LEASE_ACK`s sent (one per lease received).
        public var leaseAcksSent = 0
        /// `INPUT_RESYNC_ACK`s received, and those that reopened the gate (the rest were superseded).
        public var resyncAcksReceived = 0
        public var resyncAcksAccepted = 0
        /// Menu presses (`MENUBAR_INVOKE`) stamped with the lease, and those refused unsent while the gate was closed.
        public var menuInvokesStamped = 0
        public var menuInvokesRefused = 0
        /// Of `leaseAcksSent`, those the controller's queue sent at the lease's arrival (main was alive); the rest
        /// went from main as it took the lease in.
        public var leaseAcksSentOffMain = 0
        /// Leases dropped while waiting for a wedged main (`maxPendingLeases`).
        public var leasesDroppedWaiting = 0
        /// Inputs dropped because they were mapped in a grid the engine had already left (`inputGridIsCurrent`).
        public var droppedForStaleGrid = 0
        /// Of `sendInput`'s (`attach(engine:queue:)`), those dropped on the engine queue: mapped in a grid the engine
        /// left between recognition and the send. A controller counts its own (`inputsDroppedForLeftGrid`).
        public var droppedForLeftGridOnQueue = 0
        /// `dropped` by why the gate was closed (Wave 11): before it first opened (no lease yet, or no resync
        /// acknowledged), the lease aged out ("Connection paused"), a new generation awaiting its resync.
        public var droppedAwaitingFirstLease = 0
        public var droppedLeaseExpired = 0
        public var droppedGenerationChanged = 0
        /// `sendInput` with no connection attached.
        public var droppedDetached = 0
        /// The app's own door to the Mac was shut (`noteAppInputDropped`).
        public var droppedByAppGate = 0
    }

    public var inputLeaseCounters: InputLeaseCounters {
        var counters = leaseCountersStorage
        counters.droppedForLeftGridOnQueue = shared.withLock { $0.leftGridDropsOnQueue }
        return counters
    }

    /// The lease's pause in progress, or its last one, timed on the lease clock (`leaseClock`): the pause, the first
    /// lease and surface after it, the resync, and the `INPUT_RESYNC_ACK` that reopened the gate.
    public var inputLeaseRecovery: ViewerInputLeaseState.Recovery? { lease.recovery }

    /// Hands the gate every lease the controller's queue has taken in since the last hand-over, in order, each at
    /// its arrival (main). Each lease's own hop calls it, and so does everything on main that reads the gate first,
    /// so the gate never judges by a lease older than one already here. Leases wait while `.inputLease` isn't in
    /// force on main yet (the `EXT_HELLO` still on its way here).
    private func drainLeases() {
        // Not from inside a hand-over (a lease's pause lets go of held input, whose releases come back through
        // `prepareInput`): the leases still to come wait their turn, in order.
        guard isAttached, activeFeatures.contains(.inputLease), !drainingLeases else { return }
        drainingLeases = true
        defer { drainingLeases = false }
        noteMainAlive()
        let taken = shared.withLock { s -> (leases: [PendingLease], dropped: Int)? in
            guard !s.pendingLeases.isEmpty || s.pendingLeasesDropped > 0 else { return nil }
            var leases: [PendingLease] = []
            swap(&leases, &s.pendingLeases)
            let dropped = s.pendingLeasesDropped
            s.pendingLeasesDropped = 0
            return (leases, dropped)
        }
        guard let taken else { return }
        leaseCountersStorage.leasesDroppedWaiting += taken.dropped
        for pending in taken.leases {
            leaseArrived(pending.lease, arrivalUS: pending.arrivalUS, echoedOffMain: pending.echoedOffMain)
        }
    }

    private func leaseArrived(_ newLease: DarkoInputLease, arrivalUS: UInt64, echoedOffMain: Bool) {
        leaseCountersStorage.leasesReceived += 1
        // The echo, whatever the gate's state: the Host's held-input watchdog lives on it. Sent at the arrival on
        // the controller's queue while main is alive; from here otherwise (late, and the Host may not count it).
        leaseCountersStorage.leaseAcksSent += 1
        if echoedOffMain {
            leaseCountersStorage.leaseAcksSentOffMain += 1
        } else {
            sendToHost(.inputLeaseAck(DarkoInputLeaseAck(echoing: newLease)))
        }
        let previousGeneration = lease.lease?.generation
        lease.receiveLease(newLease, nowUS: arrivalUS)
        // Open, or a resync already awaits the Host's ack: no checkpoint needed.
        guard !lease.isOpen, lease.awaitingHostConfirmation == nil else { return }
        // A new generation while closed: only its own leases count toward the checkpoint.
        if let previousGeneration, previousGeneration != newLease.generation { leasesSinceClose = 0 }
        leasesSinceClose += 1
        // An unchanged desktop presents nothing new: once a second fresh lease finds nothing waiting to be
        // presented, the surface on screen is the current one (the ordered checkpoint), provided the current grid
        // has shown a picture at all.
        let pending = controller?.hasPendingPresent ?? engine?.hasPendingPresent ?? true
        if leasesSinceClose >= 2, surfaceShownForGrid, !pending { noteSurfacePresented() }
    }

    private func noteSurfacePresented() {
        guard activeFeatures.contains(.inputLease) else { return }
        drainLeases()
        surfaceSeq = surfaceSeq == .max ? 1 : surfaceSeq + 1
        leaseCountersStorage.surfacesNoted += 1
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
        leaseCountersStorage.pauses += 1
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
        leaseCountersStorage.resyncsSent += 1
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
        leaseCountersStorage.resyncAcksReceived += 1
        if lease.receiveResyncAck(ack, nowUS: leaseClock()) { leaseCountersStorage.resyncAcksAccepted += 1 }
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

    /// Every 100 ms (main): main is alive (the controller's queue echoes leases for it), and "Connection paused" the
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
    private nonisolated func hostSaidHello(caps: UInt32, engine: ViewerEngine, queue: DispatchQueue,
                                           generation: UInt64) {
        let darko = DarkoWire.hostSupportsExtensions(caps: caps)
        let keyframes = engine.stats.keyframesApplied
        let plan = shared.withLock { s -> (messages: [DarkoExtMessage], mode: FidelityMode, poll: UInt64?)? in
            guard s.generation == generation else { return nil }
            s.hostCapsKnown = true
            s.darko = darko
            s.keyframesAtHello = keyframes
            // A run already going carries on against this HELLO's count; otherwise one starts where it is needed.
            var poll: UInt64?
            if !s.keyframePollArmed, Self.armsKeyframePoll(hostSupportsDarko: darko, dialedMode: s.dialedMode) {
                s.keyframePollArmed = true
                s.keyframePollToken &+= 1
                poll = s.keyframePollToken
            }
            guard darko else {
                s.sentSet = nil
                s.sentAudio = nil
                return ([], s.mode, poll)
            }
            s.sentSet = s.set
            s.sentAudio = s.audio
            s.extensionsSent += 3
            return ([.extHello(DarkoExtHello(features: s.features)), .fidelitySet(s.set), .audioSet(s.audio)], s.mode,
                    poll)
        }
        guard let plan else { return }
        // Ahead of HELLO_OK: the engine sends it right after this returns.
        for message in plan.messages { engine.sendDarkoExtension(sub: message.sub, body: message.encodePayload()) }
        // QUALITY at the handshake (`initialQualityPolicy` goes out with the session's start): Strict on a stock
        // Host asks for sharpness, Compressed anywhere for smooth motion; otherwise the app's own stands.
        let quality = Self.qualityPrefs(for: plan.mode, hostSupportsDarko: darko)
        if let quality {
            engine.initialQualityPolicy = (quality.floor, quality.prefersSharpness, quality.prefersSmoothMotion)
        }
        onMain { $0.hostHello(darko: darko, handshakeQuality: quality, generation: generation) }
        if let token = plan.poll { pollKeyframes(engine: engine, queue: queue, generation: generation, token: token) }
    }

    /// Until a lossless keyframe has applied since the HELLO (engine queue, every 25 ms), while armed
    /// (`armsKeyframePoll`; main disarms it once nothing waits for the keyframe, `stopKeyframePollIfMoot`).
    private nonisolated func pollKeyframes(engine: ViewerEngine, queue: DispatchQueue, generation: UInt64,
                                           token: UInt64) {
        let applied = engine.stats.keyframesApplied
        let state = shared.withLock { s -> Bool? in
            guard s.generation == generation, s.keyframePollArmed, s.keyframePollToken == token else {
                if s.keyframePollToken == token { s.keyframePollArmed = false }
                return nil
            }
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
            self.pollKeyframes(engine: engine, queue: queue, generation: generation, token: token)
        }
    }

    /// Whether the lossless-keyframe poll is running (tests).
    public nonisolated var keyframePollRunning: Bool { shared.withLock { $0.keyframePollArmed } }

    /// `DARKO_EXT` from the Host (engine queue). `INPUT_LEASE` is taken in right here (`leaseArrivedOnQueue`);
    /// everything else hops to main.
    private nonisolated func hostSent(sub: UInt8, body: [UInt8], generation: UInt64, engine: ViewerEngine?) {
        guard let message = DarkoExtMessage.decode(sub: sub, payload: body[...]) else {
            let line = sub == DarkoWire.Sub.unlockRequest ? "darko: malformed UNLOCK_REQUEST dropped"
                : "darko: malformed DARKO_EXT sub \(sub) (\(body.count) B) dropped"
            onMain { $0.say(line) }
            return
        }
        switch message {
        case .extHello(let hello):
            // What is in force, as this queue sees it: the leases right behind it are taken in here.
            shared.withLock { s in
                guard s.generation == generation else { return }
                s.leaseActive = s.features.intersection(hello.features).contains(.inputLease)
            }
        case .inputLease(let newLease):
            leaseArrivedOnQueue(newLease, generation: generation, engine: engine)
            return
        default:
            break
        }
        onMain { $0.hostMessage(message, generation: generation) }
    }

    /// An `INPUT_LEASE`, on the controller's queue as it arrives: stamped with its arrival (`leaseClock`), queued for
    /// main's gate (`drainLeases`), and, while main is alive (`echoesOffMain`), echoed to the Host here and now
    /// (`INPUT_LEASE_ACK`), ahead of anything main still has to do. A stamped input is one control write with its
    /// `INPUT_STAMP` (`allowWithPrefixExtension`), so no echo can come between them.
    private nonisolated func leaseArrivedOnQueue(_ newLease: DarkoInputLease, generation: UInt64,
                                                 engine: ViewerEngine?) {
        let nowUS = leaseNowUS()
        let aliveUS = mainAliveUS.withLock { $0 }
        let echo = shared.withLock { s -> Bool? in
            guard s.generation == generation, s.leaseActive else { return nil }
            let echo = s.darko && engine != nil && Self.echoesOffMain(nowUS: nowUS, mainAliveUS: aliveUS)
            if s.pendingLeases.count >= Self.maxPendingLeases {
                s.pendingLeases.removeFirst()
                s.pendingLeasesDropped += 1
            }
            s.pendingLeases.append(PendingLease(lease: newLease, arrivalUS: nowUS, echoedOffMain: echo))
            if echo { s.extensionsSent += 1 }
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
            stockFallback = nil
            needsReconnectForStockFallback = false
        } else {
            updateStockFallback()
            say("darko: stock Glass Act Host — \(mode.title) is best effort")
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
                self.stopKeyframePollIfMoot()
            }
        }
    }

    /// Strict Lossless on a dial that offered video, to a stock Host (main): that Host streams video and may never
    /// send a lossless keyframe, so the app is asked once to dial again without video. The picture stays hidden
    /// for at most `tileOnlyReconnectGraceSeconds` meanwhile; with no handler it shows, best effort.
    private func askForTileOnlyReconnectIfNeeded(generation: UInt64) {
        guard mode == .strictLossless, dialedOffersVideo, !tileOnlyReconnectAsked, !tileOnlyDialPending else { return }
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
                self.stopKeyframePollIfMoot()
            }
        }
        reconnect()
    }

    /// The picture waits for a lossless keyframe no longer (`shouldHidePictureUntilExactKeyframe` can't hold whatever
    /// comes): its poll stops.
    private func stopKeyframePollIfMoot() {
        let waits = (!dialedOffersVideo && !keyframeWaitTimedOut) || awaitingTileOnlyReconnect
        guard !waits else { return }
        shared.withLock { $0.keyframePollArmed = false }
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
            onFidelityStateChange?(state)
        case .audioState(let state):
            audioState = state
            onAudioStateChange?(state)
        case .lockState(let state):
            lockState = state
            onLockState?(state)
        case .unlockResult(let result):
            lastUnlockResult = result
            onUnlockResult?(result)
        case .overviewState(let state):
            lastOverviewState = state
            onOverviewState?(state)
        case .windowAaCaps(let caps):
            windowAaCaps = caps
            onWindowAaCaps?(caps)
        case .windowAaState(let state):
            windowAaState = state
            onWindowAaState?(state)
        case .inputLease:
            break   // taken in on the controller's queue (`leaseArrivedOnQueue`)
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
        case .fidelitySet, .audioSet, .unlockRequest, .overviewRequest, .overviewCancel, .windowAaSet, .inputStamp,
             .inputResync, .inputLeaseAck, .menuBarRequest, .menuBarInvoke, .curtainSet, .unknown:
            break   // Viewer → Host messages, or a newer Host's
        }
    }

    private func thumbnailArrived(_ thumbnail: OverviewThumbAssembler.Thumbnail, generation: UInt64) {
        guard isAttached, generation == self.generation else { return }
        onOverviewThumb?(thumbnail)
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
    public func picturePresented(captureTimestampsUS: [UInt64], presentedUS: UInt64) {
        playback?.picturePresented(captureTimestampsUS: captureTimestampsUS, presentedUS: presentedUS)
        if isAttached { surfaceShownForGrid = true }
        drainLeases()
        if !lease.isOpen { noteSurfacePresented() }
    }

    /// Real content reached the canvas (`ViewerController.onPictureReady` when attached to a controller; a headless
    /// session's caller otherwise, once the current grid's first picture is on screen): a presented surface for the
    /// lease, and the current grid has shown a picture (a static desktop's checkpoint may follow).
    public func pictureReady() {
        guard isAttached else { return }
        surfaceShownForGrid = true
        drainLeases()
        if !lease.isOpen { noteSurfacePresented() }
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

    /// Bytes of the bulk stream (`0xDB`), for a session attached with `attach(engine:queue:)`. Any thread; the work
    /// moves to the bulk queue at once.
    public nonisolated func receiveDarkoBulkStream(_ data: Data) {
        bulkBytes(data, generation: shared.withLock { $0.generation })
    }

    /// The bulk stream ended mid-session: any snapshot in progress is dropped. Any thread.
    public nonisolated func darkoBulkStreamDidReset() {
        bulkReset(generation: shared.withLock { $0.generation })
    }

    /// What the audio queue made of the darko stream. Blocks briefly on the audio queue; not for a hot path.
    public nonisolated var streamCounters: StreamCounters {
        let pump = pump
        return audioQueue.sync { pump.counters }
    }

    /// What the bulk queue made of the bulk stream. Blocks briefly on the bulk queue; not for a hot path.
    public nonisolated var bulkCounters: BulkCounters {
        let bulkPump = bulkPump
        return bulkQueue.sync { bulkPump.counters }
    }

    private nonisolated func streamBytes(_ data: Data, arrivalUS: UInt64, generation: UInt64) {
        let pump = pump
        audioQueue.async { pump.feed(data, arrivalUS: arrivalUS, generation: generation) }
    }

    private nonisolated func streamReset(generation: UInt64) {
        let pump = pump
        audioQueue.async { pump.reset(generation: generation) }
    }

    private nonisolated func bulkBytes(_ data: Data, generation: UInt64) {
        let bulkPump = bulkPump
        bulkQueue.async { bulkPump.feed(data, generation: generation) }
    }

    private nonisolated func bulkReset(generation: UInt64) {
        let bulkPump = bulkPump
        bulkQueue.async { bulkPump.reset(generation: generation) }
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

    /// The bulk stream, as the bulk queue saw it.
    public struct BulkCounters: Equatable, Sendable {
        public var bytes = 0
        /// `OVERVIEW_THUMB` chunks that decoded.
        public var chunks = 0
        /// Chunks that broke a bound.
        public var badChunks = 0
        /// Whole snapshots delivered.
        public var thumbnails = 0
        /// Partial snapshots dropped (reset, superseded, timed out, out of order…).
        public var partialsDropped = 0
        /// `MENU_TREE`s (TLV `0x20`) that decoded and went to `onMenuBarTree`, and those that didn't decode.
        public var menuTrees = 0
        public var badMenuTrees = 0
        public var skippedUnknown = 0
        public var resets = 0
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

/// The bulk stream's deframer, the snapshots' assembler and the large menu trees, apart from the audio's. Confined to
/// the session's bulk queue.
private final class BulkPump: @unchecked Sendable {
    private var generation: UInt64 = 0
    private var deframer = DarkoStreamDeframer()
    private var assembler = OverviewThumbAssembler()
    private var deliver: (@Sendable (OverviewThumbAssembler.Thumbnail) -> Void)?
    private var deliverMenu: (@Sendable (DarkoMenuBarTree) -> Void)?
    private var malformedSeen = false
    private var dropsSeen = 0
    var counters = DarkoViewerSession.BulkCounters()

    func begin(generation: UInt64, deliver: @escaping @Sendable (OverviewThumbAssembler.Thumbnail) -> Void,
               deliverMenu: @escaping @Sendable (DarkoMenuBarTree) -> Void) {
        self.generation = generation
        self.deliver = deliver
        self.deliverMenu = deliverMenu
        fresh()
    }

    func end(generation: UInt64) {
        self.generation = generation
        deliver = nil
        deliverMenu = nil
        fresh()
    }

    func reset(generation: UInt64) {
        guard generation == self.generation else { return }
        fresh()
        counters.resets += 1
    }

    func cancelAll(generation: UInt64) {
        guard generation == self.generation else { return }
        assembler.reset()
        countDrops()
    }

    private func fresh() {
        deframer = DarkoStreamDeframer()
        assembler.reset()
        countDrops()
        malformedSeen = false
    }

    private func countDrops() {
        // `drops` keeps the newest 32; count what was added since the last look.
        let total = assembler.drops.count
        if total >= dropsSeen {
            counters.partialsDropped += total - dropsSeen
        } else {
            counters.partialsDropped += total
        }
        dropsSeen = total
    }

    func feed(_ data: Data, generation: UInt64) {
        guard generation == self.generation, let deliver, let deliverMenu else { return }
        counters.bytes += data.count
        deframer.append(data)
        let now = ProcessInfo.processInfo.systemUptime
        while let (type, body) = deframer.next() {
            if type == DarkoStreamType.menuTree.rawValue {
                if let tree = DarkoMenuBarTree.decode(body: body) {
                    counters.menuTrees += 1
                    deliverMenu(tree)
                } else {
                    counters.badMenuTrees += 1
                }
                continue
            }
            guard type == DarkoStreamType.overviewThumb.rawValue else {
                counters.skippedUnknown += 1
                continue
            }
            guard let chunk = OverviewThumbChunk.decode(body: body) else {
                counters.badChunks += 1
                continue
            }
            counters.chunks += 1
            if let thumbnail = assembler.receive(chunk, now: now) {
                counters.thumbnails += 1
                deliver(thumbnail)
            }
        }
        countDrops()
        if deframer.isMalformed, !malformedSeen {
            malformedSeen = true
            counters.malformed += 1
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
