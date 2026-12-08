// DarkoEngine — one Host session's darko-display half: 3-mode fidelity on the engine queue, and the Mac's sound on
// the darko stream (engine blueprint §3–§6); the M2 extras (extras blueprint §1–§4): the input freshness lease,
// Auto-Unlock, All Screens snapshots on the bulk stream, and the per-window Aa bridge; the M3 bridges (M3 blueprint
// §3.2, §4.4): the Mac's menu bar and the Privacy Curtain, whose Apache-2.0 halves (SillMenuMirror,
// SillPrivacyCurtain) stay in the Host app's glue, behind closures here. The Host app's bridge forwards
// Glass Act's `HostSessionExtension` seam here (Apps/Host/HostExtensionPoint.swift); the in-memory tests drive the
// same entry points.

#if os(macOS)
public import Foundation
public import CoreGraphics
public import GlassActCore
public import GlassActTransport
import GlassActWire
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
/// installs `onDarkoExtensionAt` and `onFilterInputAt` (each with its arrival), and re-applies the fidelity knobs (a rebuilt engine starts with
/// upstream's defaults). `DARKO_EXT` from the Viewer arrives there too: `EXT_HELLO` is answered with the Host's
/// (`options.features`, AAC-ELD); `FIDELITY_SET` applies `HostFidelityKnobs` at once (`lossyFirstPaintEnabled`
/// before `videoSuppressed`, whose setter dissolves a live region); `INPUT_STAMP` / `INPUT_RESYNC` /
/// `INPUT_LEASE_ACK` drive the lease gate; the rest go to the main actor. A timer samples the engine and sends `FIDELITY_STATE` on change, debounced
/// (250 ms), and watches the packet path: on a relayed (TURN) path Hybrid and Compressed get
/// `options.relayedCeiling`'s video and tile caps, so a relay's monthly quota isn't spent on Hybrid's unbounded
/// video; Strict Lossless is never capped. The same timer logs, every `audioTelemetrySeconds` (2 s, the Host's
/// telemetry cadence) while the Mac's sound goes, a line of the audio pipeline's counters since the last
/// (`audioTelemetry`: packets out, and silence suppression's held blocks, keepalives, silences and resumes).
///
/// **Input freshness lease** (`DarkoFeatures.inputLease`, Astra's 3-second blackout fix): with the feature in force
/// the session issues `INPUT_LEASE` every `inputLeaseHeartbeatMs` (unchanged desktops included), and every INPUT
/// passes `HostInputLeaseGate` in `HostEngine.onFilterInputAt` before the Host injects it. A stale one is dropped;
/// what this session pressed and the drop leaves held is let go of through `injectSyntheticRelease`, synchronously,
/// on the engine queue. Agent input (kind flag `0x80`) passes untouched. `invalidateInputGeneration(reason:)` starts a
/// new generation (display or window switch, engine rebuild, wake, blackout); each new generation first has the Host
/// drop the input it queued to post and hasn't posted yet (`invalidateQueuedInput`, Glass Act Wave 10B's injector
/// queue), then lets go of what this session holds. An accepted `INPUT_RESYNC` is answered
/// with a fresh lease and then `INPUT_RESYNC_ACK` (the Viewer reopens on it); one whose token aged out gets a new
/// generation's lease and no ack. Inputs, resyncs and the Viewer's echoes are judged at their arrival (the engine's
/// `arrivedUS`, stamped on the transport's queue), never at the moment the engine queue gets to them: a 300–650 ms
/// encode tick ahead of them ages nothing. The heartbeat runs on its own queue, so a slow encode tick never holds it
/// up: once the engine is past its HELLO its lease goes straight to the control stream (the QUIC transport's own
/// send; issue and send under one lock, so leases go in the order they were issued). Each heartbeat first looks at
/// the held-input watchdog: while this session holds a button or key and the Viewer's `INPUT_LEASE_ACK` echoes (or
/// valid stamps) have stopped for the age limit, the engine queue looks again at the same moment, once what arrived
/// before it has been handled there; still overdue, the generation expires and what it held is let go of, through
/// `injectSyntheticRelease`, on the engine queue (where every injection runs, in order). Each refusal counts by its
/// reason (`inputDropReasons`), the Host's 2 s status line carries this interval's (`inputDropFields`, through the
/// app's `HostSessionExtension.inputDropFields`), and a refused click logs `darko: input_drop side=host …` with its
/// stamp's generation, token and age as it happens, at most a few a second (Wave 11).
///
/// **Main actor**: session start and end, the auto-scale veto, capture-target changes, the screen lock, the audio
/// pipeline (`AudioPipeline.follow`, status as `AUDIO_STATE`), `LOCK_STATE` and `UNLOCK_REQUEST`
/// (`unlockService`), `OVERVIEW_REQUEST` (`OverviewThumbnailer`, chunks through `DarkoStreamBulkPacer` on the bulk
/// stream only), `WINDOW_AA_SET` (`onWindowAaSet`, the Host app's resizer), `MENUBAR_REQUEST` / `MENUBAR_INVOKE`
/// (`onMenuBarRequest` / `onMenuBarInvoke`, the Host app's menu mirror) and `CURTAIN_SET` (`onCurtainSet`, the Host
/// app's curtain).
///
/// **Menu bar** (`DarkoFeatures.menuBar`): the session refuses a request or a press itself, before the handler and so
/// before any accessibility call: `notOffered` without the feature or a handler, `notAllowed` for a view-only key or
/// an agent, `locked` while the Mac is locked (presses would still reach apps behind the lock screen), and, for a
/// press, `late` when the input lease is in force and its stamp (taken where the person chose the item) was not fresh
/// by the Host's gate at its arrival, and `changed` when its version or app is not the last tree shown this
/// connection (or was shown before the Mac last locked). The Host app's press handler rechecks it with
/// `canCommitMenuInvoke` right before `AXPress`, where the lease asks for the stamp's generation still in force on a
/// live link (the Host's own walk to the item ages nothing). A handler's answer is dropped if its connection ended meanwhile; if the Mac locked or unlocked
/// meanwhile (the menu epoch moved), only a status-only answer goes, never its tree or note, and a tree already on its
/// way is dropped right before its write. A tree goes inline as `DARKO_EXT 0x61` while it fits in 8 KiB, otherwise as
/// bulk TLV `0x20` through `DarkoStreamBulkPacer.sendNow`, on the pacer's own queue (never the engine's), ahead of any
/// queued thumbnails (`DarkoMenuBarTree.route`).
///
/// **Privacy Curtain** (`DarkoFeatures.privacyCurtain`): `CURTAIN_SET` goes to `onCurtainSet` with the peer, which
/// answers at once or later through `sendCurtainState`; without the feature or a handler it is `disabledOnHost`. The
/// latest state the Host app reported goes again (seq 0) after each `EXT_HELLO`.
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
        /// `regionQuietFloorTicks` for Compressed with `holdVideo`: 215, ~5 s by the engine's wall-time rule
        /// (`videoQuietUSLimit` 2.1 s × 215 / `videoQuietTicksLimit` 90; Wave 10A, was 600, ~14 s by that rule and
        /// ~30 s of ticks at 20 fps, during which still text stayed soft video with no overlay handoff).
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
        /// While the Mac's sound goes, a line of what it sent (`audioTelemetry`) this often: Glass Act's telemetry
        /// cadence (the Host's `bw …` line). 0: none.
        public var audioTelemetrySeconds: Double

        public init(stateDebounceSeconds: Double = 0.25, statePollSeconds: Double = 0.05,
                    captureTargetDebounceSeconds: Double = 0.4, holdVideoQuietFloorTicks: Int = 215,
                    testTone: Bool = false, loopbackRule: AudioSourcePolicy.LoopbackRule = .excludeViewer,
                    viewerBundleIDs: Set<String> = AudioSourcePolicy.defaultViewerBundleIDs(),
                    watchesScreenLock: Bool = true, windowOwnerRetrySeconds: Double = 0.5,
                    features: DarkoFeatures = .all,
                    inputLeaseHeartbeatMs: UInt16 = HostInputLeaseGate.defaultHeartbeatMs,
                    inputLeaseAutoHeartbeat: Bool = true,
                    relayedCeiling: CompressedParams? = DarkoHostSession.relayedDefaultCeiling,
                    lockPollSeconds: Double = 0.5,
                    overviewChunkIntervalSeconds: Double = DarkoStreamBulkPacer.defaultInterval,
                    audioTelemetrySeconds: Double = 2) {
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
            self.audioTelemetrySeconds = audioTelemetrySeconds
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
    /// button (kind 3) this session pressed, past `onFilterInputAt`.
    public typealias SyntheticReleaseInjector = @Sendable (_ kind: UInt8, _ x: Int32, _ y: Int32, _ a: Int32,
                                                           _ b: Int32) -> Void
    /// `HostControls.invalidateQueuedInput` (Glass Act Wave 10B's input injector): on the engine queue, the input
    /// generation changed: input the Host queued to post and hasn't posted yet posts nothing, except a release of
    /// what this session holds; the releases injected after it go in order.
    public typealias QueuedInputInvalidator = @Sendable () -> Void
    /// The link's round trip and jitter, µs (for the lease's adaptive age limit).
    public typealias LinkRTTLookup = @Sendable () -> (rttUS: UInt64, jitterUS: UInt64)?
    /// A display's current mode (default: CoreGraphics, `cgDisplayMode`). Any thread.
    public typealias DisplayModeLookup = @Sendable (_ display: CGDirectDisplayID) -> DisplayMode?

    /// A display's mode: its pixels and its points (a HiDPI mode and its 1× twin differ in points alone).
    public struct DisplayMode: Equatable, Sendable {
        public var pixelWidth: Int
        public var pixelHeight: Int
        public var width: Int
        public var height: Int

        public init(pixelWidth: Int, pixelHeight: Int, width: Int, height: Int) {
            self.pixelWidth = pixelWidth
            self.pixelHeight = pixelHeight
            self.width = width
            self.height = height
        }
    }

    /// What the capture shows, as far as telling a capture-scale change from a switch goes (Wave 10C): the shared
    /// window, the physical and virtual displays (`captureTargetChanged`), and the mode of the display shown (the
    /// virtual one, else the physical one), read when it is asked for. Equal before and after a rebuild, and at the
    /// scale request that brought it: the same screen.
    public struct CaptureSource: Equatable, Sendable {
        public var windowID: UInt32
        public var displayID: CGDirectDisplayID?
        public var virtualDisplayID: CGDirectDisplayID?
        public var mode: DisplayMode?

        public init(windowID: UInt32 = 0, displayID: CGDirectDisplayID? = nil, virtualDisplayID: CGDirectDisplayID? = nil,
                    mode: DisplayMode? = nil) {
            self.windowID = windowID
            self.displayID = displayID
            self.virtualDisplayID = virtualDisplayID
            self.mode = mode
        }
    }

    /// Why an in-session rebuild came, as `configure` tells it (Wave 10C).
    public enum RebuildReason: Equatable, Sendable, CustomStringConvertible {
        /// The capture scale this session asked for (`reconcileCaptureScale`: Compressed's, or back to native).
        case sessionCaptureScale
        /// A Viewer's Scale Down re-fit (a RESIZE at scale).
        case viewerScaleDown
        /// The Host's auto-scale rung, halving the capture or bringing it back to exactly the size it halved.
        case autoScaleRung
        /// Anything else: a display, window, mode or virtual-display change, a request that lapsed or found the
        /// capture showing something else by the rebuild, an unexplained rebuild.
        case other

        public var description: String {
            switch self {
            case .sessionCaptureScale: "this session's capture scale"
            case .viewerScaleDown: "the Viewer's Scale Down"
            case .autoScaleRung: "the auto-scale rung"
            case .other: "another rebuild"
            }
        }
    }

    /// A capture-scale change asked for (`clock`), why, and what the capture showed as it was.
    public struct ScaleRequest: Equatable, Sendable {
        public var atUS: UInt64
        public var reason: RebuildReason
        public var source: CaptureSource

        public init(atUS: UInt64, reason: RebuildReason, source: CaptureSource) {
            self.atUS = atUS
            self.reason = reason
            self.source = source
        }
    }

    /// `DisplayModeLookup` by CoreGraphics (any thread: the Host reads the mode on its engine queue too).
    public static let cgDisplayMode: DisplayModeLookup = { display in
        guard let mode = CGDisplayCopyDisplayMode(display) else { return nil }
        return DisplayMode(pixelWidth: mode.pixelWidth, pixelHeight: mode.pixelHeight, width: mode.width,
                           height: mode.height)
    }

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
        /// `OVERVIEW_REQUEST`s answered `failed` without snapshots (a view-only key, an agent, a single-window
        /// session), at receipt or when the capture was ready.
        public var overviewRequestsRefused = 0
        /// `OVERVIEW_REQUEST`s answered `busy`: the bulk pacer at its byte or entry cap (Fable 1.6).
        public var overviewRequestsBusy = 0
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
        /// In-session rebuilds that only scaled the capture (`keepsInputGeneration`): the generation stood.
        public var inputGenerationsKeptAcrossRescale = 0
        public var relayCeilingChanges = 0
        // M3
        /// Host → Viewer sub-ops (or a newer Viewer's) that came from the Viewer: ignored.
        public var ignoredExtensions = 0
        public var menuBarRequestsReceived = 0
        public var menuBarInvokesReceived = 0
        /// Requests and presses the session answered itself, before the Host app's handler: not offered, not allowed
        /// (a view-only key or an agent), locked, or (a press) a version or app no longer shown.
        public var menuBarRefusals = 0
        /// `MENUBAR_TREE`s written inline (`DARKO_EXT 0x61`, on the engine queue) and on the bulk stream (TLV `0x20`,
        /// `sendNow`, on the pacer's queue).
        public var menuBarTreesInline = 0
        public var menuBarTreesBulk = 0
        /// Trees over the 64 KiB TLV body cap (never one `DarkoMenuBarTree.fitting` makes): dropped.
        public var menuBarTreesUnsendable = 0
        /// Bulk trees the pacer refused at its caps (Fable 1.6): an answer went as a `failed` status instead.
        public var menuBarTreesBusy = 0
        public var menuBarResultsSent = 0
        /// Handler answers that came after their connection ended: dropped.
        public var menuBarLateAnswersDropped = 0
        /// Presses refused `late` because their lease stamp was not fresh by the Host's gate (missing, aged out, of
        /// another generation, or before the resync), at receipt or right before the press. Also in
        /// `menuBarRefusals` when refused at receipt.
        public var menuBarInvokesStale = 0
        /// Handler answers whose menu epoch moved while the handler worked (the Mac locked or unlocked): the tree or
        /// note never went; a status-only stand-in did (`locked`, or `changed`).
        public var menuBarAnswersSuperseded = 0
        /// Trees already on their way to the control or bulk stream when the menu epoch moved: dropped there, before
        /// the write.
        public var menuBarTreesSuppressed = 0
        public var curtainSetsReceived = 0
        public var curtainStatesSent = 0
    }

    /// The lease gate now (nil without the feature).
    public struct InputLeaseStatus: Equatable, Sendable {
        public var generation: UInt16
        public var awaitingResync: Bool
        public var maxAgeMs: UInt16
        /// What a stamped input is admitted at: `maxAgeMs + HostInputLeaseGate.transitHeadroomMs`.
        public var admissionLimitMs: UInt16
        public var heldButtons: [Int]
        public var heldKeys: [Int]
        /// How long the Viewer may go without an echo while this session holds input (the held-input watchdog).
        public var heldInputMaxAgeMs: UInt16
        /// Token ages at admission, the last resync's, and the Viewer's last silence (Host clock).
        public var diagnostics: HostInputLeaseGate.Diagnostics
    }

    public let encodeQueue: DispatchQueue
    public let options: Options
    private let makeAudioSource: AudioSourceMaker?
    private let windowOwner: WindowOwnerLookup
    private let captureIsReduced: CaptureReductionLookup?
    private let displayMode: DisplayModeLookup
    private let clock: @Sendable () -> UInt64
    /// `HostEngine`'s arrival stamps are on `clock` (`arrival(_:)`).
    private let arrivalsOnClock: Bool
    /// The default `clock` (`ContinuousMonotonicClock`, which counts while the Mac sleeps): the engine's arrival
    /// stamps are on the uptime clock and are carried onto it (`arrival(_:)`).
    private let arrivalsFromUptime: Bool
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
        /// The engine takes a motion-scale ceiling (`HostEngine.motionScaleUsable`: the Viewer's reduced-HEVC bit, HEVC
        /// the codec), as the last `apply` past HELLO_OK read it: Compressed's capture scale becomes the motion scale's
        /// ceiling, with no capture rebuild.
        var motionScaleCapable = false
        /// A `FIDELITY_SET` came before HELLO_OK (a dial into Compressed): its capture scale waits for the Viewer's
        /// caps (`pollFidelityState` reconciles it once the engine runs).
        var captureScaleAwaitsHello = false
        /// The Host's auto-scale rung halved the capture.
        var rungHalved = false
        /// `allowsAutoScale` let the rung come down; the next engine at half size confirms it.
        var rungArmed = false
        /// The capture size before the rung halved it.
        var rungFull: (width: Int, height: Int)?
        /// The last capture-scale change asked for: this session's own (`reconcileCaptureScale`), or a Viewer's RESIZE
        /// in Scale Down, with what the capture showed then. The next engine's `configure` takes it (`rebuildReason`);
        /// a window, display or virtual-display switch, or a RESIZE of another mode, drops it.
        var scaleRequest: ScaleRequest?
        /// What capture shows, as `captureTargetChanged` last said (no mode: `captureSourceNow` reads it). The
        /// Host's, so it outlives a connection.
        var captureShows = CaptureSource()
        /// What the capture showed at the last engine's `configure` (`keepsInputGeneration`).
        var engineSource: CaptureSource?
        /// The Host's own scaling has the capture below its full size (`captureIsReduced`), as last read on main:
        /// at each session's start and after each engine's `configure`. The Host's, so it outlives a connection.
        var hostCaptureReduced = false
        var engineWidth = 0
        var engineHeight = 0
        var lastFidelityState: FidelityState?
        var lastAudioState: DarkoAudioState?
        /// Moves at every screen lock change and connection change (never reset): a menu tree or press answer begun
        /// in an older epoch never goes, and one already on its way is dropped right before its write.
        var menuEpoch: UInt64 = 0
        var inputDrops: [HostInputDropReason: Int] = [:]
        /// `inputDrops` and `counters.menuBarInvokesStale` at the last `inputDropFields`, and the immediate drop
        /// line's rate limit (Wave 11).
        var inputDropsReported: [HostInputDropReason: Int] = [:]
        var menuLateReported = 0
        var dropLineLimiter = InputDropLineLimiter()
        var requestScaleChange: (@MainActor @Sendable (Int?) -> Void)?
        var onLog: (@Sendable (String) -> Void)?
        var counters = Counters()
        /// The audio pipeline once made (main makes it; its counters are read on the engine queue). Outlives
        /// connections.
        var audioPipeline: AudioPipeline?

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
            scaleRequest = nil
            engineSource = nil
            lastFidelityState = nil
            lastAudioState = nil
            menuEpoch &+= 1
        }
    }
    private let shared = OSAllocatedUnfairLock(uncheckedState: Shared())

    // MARK: Input lease (any thread, under its own lock)

    /// The input lease, under `leaseLock`: the engine queue (input, resync, echoes, invalidation), the lease queue
    /// (the heartbeat) and main (a menu press's stamp) all use the gate itself, so a check off the engine queue is
    /// never against a stale copy. `shared`'s lock is never taken while this one is held, nor this one under it.
    private struct LeaseState {
        var gate: HostInputLeaseGate?
        /// The connection the gate belongs to.
        var connection: UInt64 = 0
        /// The control stream's own send (the QUIC transport's, any thread): the lease queue's heartbeat goes through
        /// it. Nil: every lease goes through the engine queue.
        var sendControl: (@Sendable (Data) -> Void)?
        /// The engine queue last saw the live engine past its HELLO (`helloSent` or `running`): the lease queue may
        /// send. Off at each engine's `configure` until the engine queue sees it again.
        var engineReady = false
        var linkRTT: LinkRTTLookup?
        /// A resync was accepted and no input has been admitted since: the next one's token age is logged.
        var logsFirstAdmission = false
        /// A heartbeat handed to the engine queue (no direct send yet) and not yet run there.
        var heartbeatQueued = false
        /// A watchdog look handed to the engine queue and not yet run there.
        var watchdogQueued = false
        /// The peer may only watch (a View Only key; main's verdict, `refreshInputViewOnly`): its INPUT is refused
        /// before the gate tracks anything (`HostInputLeaseGate.refuseViewOnly`).
        var inputViewOnly = false
        /// When main last gave its verdict (lease clock), and whether a fresh one is on its way: an INPUT asks again
        /// at most every `viewOnlyRecheckUS`, since the Host app can switch a key to View Only mid-session.
        var viewOnlyCheckedUS: UInt64?
        var viewOnlyRefreshQueued = false
        /// The last link estimate's verdict that was logged (`HostInputLeaseGate.linkTooSlowForLease`).
        var linkTooSlowLogged = false
    }
    /// How often an INPUT asks main again whether the peer may only watch.
    private static let viewOnlyRecheckUS: UInt64 = 250_000
    private let leaseLock = OSAllocatedUnfairLock(uncheckedState: LeaseState())
    /// The heartbeat's own queue: a slow encode tick never holds it up.
    private let leaseQueue = DispatchQueue(label: "darko.engine.host.lease", qos: .userInteractive)

    // MARK: Engine queue

    private weak var engine: HostEngine?
    private var engineConnection: UInt64 = 0
    private var baseRateLimit: RateLimit = .auto
    private var ceilingEncoders: [WeakCeilingEncoder] = []
    private var stateTimer: (any DispatchSourceTimer)?
    private var pendingState: (state: FidelityState, sinceNS: UInt64)?
    /// The audio counters at the last audio line, and when (`reportAudio`).
    private var audioReported: (atNS: UInt64, counters: AudioPipeline.Counters)?
    /// The heartbeat's timer (made and cancelled here; it fires on `leaseQueue`).
    private var leaseTimer: (any DispatchSourceTimer)?
    private var injectRelease: SyntheticReleaseInjector?
    private var invalidateQueued: QueuedInputInvalidator?
    /// Tests: called on the engine queue right after a resync's reply (its lease, and its ack) was handed to the
    /// engine, under the lease lock.
    var resyncReplySentForTests: (@Sendable () -> Void)?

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
    /// Unlock attempts under way, by serial: cancelled when their session ends or is replaced.
    private var unlockTasks: [UInt64: Task<Void, Never>] = [:]
    private var unlockSerial: UInt64 = 0
    /// The lock epoch without an `unlockService` (bumped at each lock).
    private var fallbackLockEpoch: UInt16 = 0
    private var thumbnailerStorage: OverviewThumbnailer?
    private var windowAaCapsStorage: DarkoWindowAaCaps?
    private var lastWindowAaCapsSent: DarkoWindowAaCaps?
    private var windowAaHandler: (@MainActor (DarkoWindowAaSet) async -> DarkoWindowAaState)?
    private var negotiatedHandler: (@MainActor (DarkoFeatures, DarkoPeer) -> Void)?
    private var menuBarRequestHandler: (@MainActor (DarkoMenuBarRequest) async -> DarkoMenuBarTree)?
    private var menuBarInvokeHandler: (@MainActor (DarkoMenuBarInvoke) async -> DarkoMenuBarResult)?
    private var peerViewOnlyCheck: (@MainActor (DarkoPeer) -> Bool)?
    /// The version and app of the last `ok` tree sent this connection, and the menu epoch it went in: a press for
    /// another, or for one shown before the Mac last locked or unlocked, is `changed`.
    private var menuShown: (version: UInt32, appPID: Int32, epoch: UInt64)?
    /// Presses handed to `onMenuBarInvoke` and not yet answered, by token: what `canCommitMenuInvoke` rechecks.
    private var pendingMenuInvokes: [UInt16: PendingMenuInvoke] = [:]
    private var menuInvokeSerial: UInt64 = 0

    private struct PendingMenuInvoke {
        var id: UInt64
        var invoke: DarkoMenuBarInvoke
        var connection: UInt64
        var epoch: UInt64
    }
    private var curtainSetHandler: (@MainActor (DarkoCurtainSet, DarkoPeer) -> DarkoCurtainState?)?
    /// The curtain's state as the Host app last reported it (kept across sessions: it outlives them).
    private var curtainStateStorage: DarkoCurtainState?
    /// A `CURTAIN_STATE` went since the last `EXT_HELLO` (from `onFeaturesNegotiated`, say).
    private var curtainSentSinceHello = false

    private struct CaptureTarget: Equatable {
        var windowID: UInt32 = 0
        var sharedDisplayID: CGDirectDisplayID?
        var virtualDisplayID: CGDirectDisplayID?
        var awaitingWindowSelection = false
    }

    /// `captureIsReduced`: the Host's `HostControls.captureIsReduced` (nil: the Host never scales the capture).
    /// `clock`: monotonic µs for the input lease (default `ContinuousMonotonicClock.nowUS`, which keeps counting while
    /// the Mac sleeps, so a token or a press from before a sleep is as old after it as it really is; Glass Act's
    /// `MonotonicClock` stops). `arrivalsOnClock`: an injected `clock`
    /// on the engine's own arrival clock (`HostEngine.onFilterInputAt`'s `arrivedUS`), so arrivals are judged as
    /// stamped; otherwise an injected clock judges each at the moment the engine queue gets to it (always on with the
    /// default clock). `overviewCapturer`: All Screens' snapshots (default ScreenCaptureKit). `screenRecordingAllowed`:
    /// default `CGPreflightScreenCaptureAccess`. `displayMode`: a display's current mode, for telling a capture-scale
    /// change from a mode switch (default `cgDisplayMode`).
    public init(encodeQueue: DispatchQueue, options: Options = Options(), makeAudioSource: AudioSourceMaker? = nil,
                windowOwner: WindowOwnerLookup? = nil, captureIsReduced: CaptureReductionLookup? = nil,
                clock: (@Sendable () -> UInt64)? = nil, arrivalsOnClock: Bool = false,
                overviewCapturer: (any OverviewCapturing)? = nil,
                screenRecordingAllowed: (@MainActor () -> Bool)? = nil,
                displayMode: DisplayModeLookup? = nil) {
        self.encodeQueue = encodeQueue
        self.options = options
        self.makeAudioSource = makeAudioSource
        self.windowOwner = windowOwner ?? Self.cgWindowOwner
        self.captureIsReduced = captureIsReduced
        self.displayMode = displayMode ?? Self.cgDisplayMode
        self.clock = clock ?? { ContinuousMonotonicClock.nowUS }
        self.arrivalsOnClock = clock == nil || arrivalsOnClock
        arrivalsFromUptime = clock == nil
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
    /// The capture-scale request standing for the next rebuild, if any (`rebuildReason`).
    public var scaleRequestStanding: ScaleRequest? { shared.withLockUnchecked { $0.scaleRequest } }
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

    /// The Host's status line's input drops from this session since the last call (Wave 11,
    /// `HostSessionExtension.inputDropFields`; the Host's engine queue, once a line): INPUT the lease gate refused,
    /// by reason (`in_drop_<HostInputDropReason.logName>=N`), and menu presses refused `late`
    /// (`in_drop_menu_late`); only the non-zero ones, "" when none.
    public func inputDropFields() -> String {
        let (now, before, late, lateBefore) = shared.withLockUnchecked { s in
            defer {
                s.inputDropsReported = s.inputDrops
                s.menuLateReported = s.counters.menuBarInvokesStale
            }
            return (s.inputDrops, s.inputDropsReported, s.counters.menuBarInvokesStale, s.menuLateReported)
        }
        var fields = TelemetryFields()
        for reason in HostInputDropReason.allCases {
            fields.drop(reason.logName, now[reason] ?? 0, before[reason] ?? 0)
        }
        fields.drop("menu_late", late, lateBefore)
        return fields.text
    }
    /// The lease gate now (nil without the feature in force, and between sessions).
    public var inputLeaseStatus: InputLeaseStatus? {
        let connection = shared.withLockUnchecked { $0.connection }
        return leaseLock.withLockUnchecked { l in l.connection == connection ? l.gate.map(Self.status) : nil }
    }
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
        sendExtension(sub: message.sub, payload: message.encodePayload(), connection: connection)
    }

    /// One `DARKO_EXT` already encoded (`sub`, then `payload`), as `sendExtension(_:connection:)`.
    private func sendExtension(sub: UInt8, payload: [UInt8], connection: UInt64) {
        encodeQueue.async { [weak self] in
            guard let self, self.engineConnection == connection, let engine = self.engine else { return }
            engine.sendDarkoExtension(sub: sub, body: payload)
        }
    }

    // MARK: - Engine queue

    /// For each engine the Host builds, on the engine queue before its `start()`. `baseRateLimit`: the Host's own
    /// bandwidth setting (nil: the engine's `rateLimit` as the Host set it). `injectSyntheticRelease`: the Host's
    /// `HostControls.injectSyntheticRelease` (nil: through the engine's `onInput`). `invalidateQueuedInput`: the
    /// Host's `HostControls.invalidateQueuedInput`, called as the lease starts a new generation, before its releases
    /// (nil: nothing). `requestScaleChange`: the Host's `HostControls.setCaptureScale` (main actor; nil = native).
    /// The lease's heartbeat goes straight to `transport`'s control stream from its own queue.
    public func configure(engine: HostEngine, transport: QUICTransport, baseRateLimit: RateLimit? = nil,
                          injectSyntheticRelease: SyntheticReleaseInjector? = nil,
                          invalidateQueuedInput: QueuedInputInvalidator? = nil,
                          requestScaleChange: @escaping @MainActor @Sendable (Int?) -> Void) {
        let rtt: LinkRTTLookup = { [weak transport] in
            guard let r = transport?.transportRTT else { return nil }
            return (r.smoothedUS, r.smoothedUS > r.minUS ? r.smoothedUS - r.minUS : 0)
        }
        configure(engine: engine, darkoStream: transport, peer: DarkoPeer(transport: transport),
                  baseRateLimit: baseRateLimit, linkRTT: rtt,
                  sendControl: { [weak transport] data in transport?.sendControl(data) },
                  injectSyntheticRelease: injectSyntheticRelease, invalidateQueuedInput: invalidateQueuedInput,
                  requestScaleChange: requestScaleChange)
    }

    /// `configure` with any darko stream (tests use a stand-in). `peer` is used only when no `sessionBegan` came
    /// for this stream. `sendControl`: the engine's transport's `sendControl` (any thread), for the lease's
    /// heartbeat off the engine queue; nil: every lease goes through the engine queue.
    public func configure(engine: HostEngine, darkoStream: any DarkoStreamTransport, peer: DarkoPeer = DarkoPeer(),
                          baseRateLimit: RateLimit? = nil, linkRTT: LinkRTTLookup? = nil,
                          sendControl: (@Sendable (Data) -> Void)? = nil,
                          injectSyntheticRelease: SyntheticReleaseInjector? = nil,
                          invalidateQueuedInput: QueuedInputInvalidator? = nil,
                          requestScaleChange: @escaping @MainActor @Sendable (Int?) -> Void) {
        dispatchPrecondition(condition: .onQueue(encodeQueue))
        let width = engine.grid.width, height = engine.grid.height
        let relayed = darkoStream.pathInfo.route == .relayed
        let configuredUS = clock()
        // What this engine's capture shows (its mode read now, on this queue, as the Host builds the engine).
        let sourceNow = captureSourceNow()
        let (connection, adopted, knobs, old, rebuild) = shared.withLockUnchecked {
            s -> (UInt64, Bool, HostFidelityKnobs, (width: Int, height: Int), (reason: RebuildReason, keeps: Bool)) in
            var adopted = false
            let old = (width: s.engineWidth, height: s.engineHeight)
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
            var rungMoved = false
            if s.rungArmed, s.engineWidth > 0, width == (s.engineWidth / 2) & ~1, height == (s.engineHeight / 2) & ~1 {
                s.rungArmed = false
                s.rungHalved = true
                s.rungFull = (s.engineWidth, s.engineHeight)
                rungMoved = true
            } else if s.rungHalved, let full = s.rungFull, width >= full.width, height >= full.height {
                s.rungHalved = false   // recovered (`onLinkRoomForFullResolution`, or a scale back to native)
                s.rungFull = nil
                // The rung's own way back is to exactly the size it halved; anything larger is another picture.
                rungMoved = width == full.width && height == full.height
            }
            let request = s.scaleRequest
            s.scaleRequest = nil
            let reason = Self.rebuildReason(rungMoved: rungMoved, request: request, sourceNow: sourceNow,
                                            configuredUS: configuredUS)
            let keeps = Self.keepsInputGeneration(reason: reason,
                                                  viewerDropsStaleGrid: s.activeFeatures.contains(.leaseAcrossRescale),
                                                  sourceBefore: s.engineSource, sourceNow: sourceNow, old: old,
                                                  new: (width: width, height: height))
            s.engineSource = sourceNow
            s.engineWidth = width
            s.engineHeight = height
            s.counters.enginesConfigured += 1
            return (s.connection, adopted, s.knobs, old, (reason, keeps))
        }
        if adopted {
            installStreamReset(darkoStream)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.adoptedOnMain(connection: connection, peer: peer) }
            }
        }
        injectRelease = injectSyntheticRelease
        invalidateQueued = invalidateQueuedInput
        if engineConnection != connection {
            pendingState = nil
            ceilingEncoders.removeAll()
            stopInputLease(releasing: false)
        } else if leaseLock.withLockUnchecked({ $0.gate != nil }) {
            // An in-session rebuild: every token the old engine's Viewer holds stops counting. The new engine sends
            // the next lease once it is up (the heartbeat; its HELLO's `EXT_HELLO` answer too). The Host has already
            // moved its picture mapping to the new engine's size, so what this session held is let go of at the last
            // pointer carried into the new picture's pixels, never at the old picture's coordinates.
            leaseLock.withLockUnchecked { l in
                l.gate?.remapPointer(fromWidth: old.width, fromHeight: old.height, toWidth: width, toHeight: height)
            }
            if rebuild.keeps {
                keepGenerationAcrossRescale(engine: engine, reason: rebuild.reason)
            } else {
                invalidateOnEncodeQueue(.reconnect, sendLease: false)
            }
        }
        leaseLock.withLockUnchecked { l in
            // Nothing goes from the lease queue until the engine queue has seen this engine past its HELLO.
            l.engineReady = false
            l.sendControl = sendControl
            l.linkRTT = linkRTT
        }
        self.engine = engine
        engineConnection = connection
        self.baseRateLimit = baseRateLimit ?? engine.rateLimit
        engine.extraHelloCaps |= DarkoWire.capsBit
        engine.onDarkoExtensionAt = { [weak self, weak engine] sub, body, arrivedUS in
            guard let self, let engine else { return }
            self.received(sub: sub, body: body, arrivedUS: arrivedUS, engine: engine)
        }
        engine.onFilterInputAt = { [weak self, weak engine] kind, x, y, a, b, arrivedUS in
            guard let self else { return true }
            return self.filterInput(kind: kind, x: x, y: y, a: a, b: b, arrivedUS: arrivedUS, engine: engine)
        }
        let recovery = engine.onLinkRoomForFullResolution
        engine.onLinkRoomForFullResolution = { [weak self] in
            recovery?()
            self?.shared.withLockUnchecked { $0.rungArmed = false }
        }
        // Scale Down's re-fit to the Viewer's window: the same screen at another scale (`keepsInputGeneration`). Any
        // other mode (a display mode switch, a virtual display, back to native) is not, and drops a request standing.
        let resize = engine.onResizeRequested
        engine.onResizeRequested = { [weak self] mode, width, height, scale in
            if mode == Int(GeometryMode.scale) {
                self?.noteScaleRebuildRequested(.viewerScaleDown)
            } else {
                self?.shared.withLockUnchecked { $0.scaleRequest = nil }
            }
            resize?(mode, width, height, scale)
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

    /// When an INPUT or `DARKO_EXT` arrived, on the lease's clock: the engine's stamp on the transport's queue (an
    /// engine queue held up by a slow encode tick ages nothing), or the clock now when its stamps are on another
    /// clock (`arrivalsOnClock` off: an injected test clock).
    private func arrival(_ arrivedUS: UInt64) -> UInt64 {
        let now = clock()
        guard arrivalsOnClock else { return now }
        // The engine stamps on the uptime clock (`MonotonicClock`); the default lease clock counts sleep too.
        let arrived = arrivalsFromUptime
            ? ContinuousMonotonicClock.continuous(fromUptimeUS: arrivedUS, uptimeNowUS: ContinuousMonotonicClock.uptimeUS,
                                                  continuousNowUS: now)
            : arrivedUS
        return min(arrived, now)
    }

    /// One `DARKO_EXT` from the Viewer (engine queue), which arrived at `arrivedUS` (`HostEngine.onDarkoExtensionAt`).
    private func received(sub: UInt8, body: [UInt8], arrivedUS: UInt64, engine: HostEngine) {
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
            leaseLock.withLockUnchecked { $0.gate?.stageStamp(stamp) }
        case .inputResync(let resync):
            resyncReceived(resync, arrivedUS: arrivedUS, engine: engine)
        case .inputLeaseAck(let ack):
            leaseAckReceived(ack, arrivedUS: arrivedUS)
        case .unlockRequest(let request):
            // One owner from here, wiped once answered (`UnlockRequestBox`).
            let box = UnlockRequestBox(request)
            onMain { $0.unlockRequested(box, connection: connection) }
        case .overviewRequest(let request):
            onMain { $0.overviewRequested(request, connection: connection) }
        case .overviewCancel(let cancel):
            shared.withLockUnchecked { s in s.connection == connection ? s.pacer : nil }?.cancel(seq: cancel.seq)
            onMain { $0.overviewCancelled(cancel, connection: connection) }
        case .windowAaSet(let set):
            onMain { $0.windowAaRequested(set, connection: connection) }
        case .menuBarRequest(let request):
            onMain { $0.menuBarRequested(request, connection: connection) }
        case .menuBarInvoke(let invoke):
            // Its stamp is judged at its arrival, on main.
            let receivedUS = arrival(arrivedUS)
            onMain { $0.menuBarInvoked(invoke, connection: connection, receivedUS: receivedUS) }
        case .curtainSet(let set):
            onMain { $0.curtainSetRequested(set, connection: connection) }
        case .fidelityState, .audioState, .lockState, .unlockResult, .overviewState, .windowAaState, .windowAaCaps,
             .inputLease, .inputResyncAck, .menuBarTree, .menuBarResult, .curtainState, .unknown:
            // Host → Viewer messages, or a newer Viewer's: ignored
            shared.withLockUnchecked { $0.counters.ignoredExtensions += 1 }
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
            let ready = Self.isPastHello(engine), issuingUS = clock(), leaseConnection = engineConnection
            let heartbeatMs = options.inputLeaseHeartbeatMs
            let (created, sent) = leaseLock.withLockUnchecked { l -> (Bool, Bool) in
                var created = false
                if l.gate == nil {
                    l.gate = HostInputLeaseGate(heartbeatMs: heartbeatMs)
                    l.connection = leaseConnection
                    l.logsFirstAdmission = false
                    created = true
                }
                l.engineReady = ready
                guard ready, var gate = l.gate else { return (created, false) }
                Self.issueAndSend(&gate, linkRTT: l.linkRTT, nowUS: issuingUS, engine: engine)
                l.gate = gate
                return (created, true)
            }
            if created { say("darko: input lease on (\(heartbeatMs) ms heartbeat)") }
            if sent { shared.withLockUnchecked { $0.counters.inputLeasesSent += 1 } }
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
        // Before HELLO_OK (a dial into Compressed) the Viewer's caps aren't known: whether the capture or only the
        // motion is scaled waits for them (`pollFidelityState`); the video and tile caps apply now.
        guard engine.state == .running else {
            shared.withLockUnchecked { $0.captureScaleAwaitsHello = true }
            return
        }
        shared.withLockUnchecked { $0.captureScaleAwaitsHello = false }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.reconcileCaptureScale(knobs, connection: connection) }
        }
    }

    /// A dial's `FIDELITY_SET` that came before HELLO_OK, once the engine runs (engine queue): the knobs again (the
    /// motion scale's ceiling and whether it's usable now that the caps are in), then the capture scale on main.
    private func reconcileAfterHello(engine: HostEngine) {
        guard engine.state == .running else { return }
        let usable = engine.motionScaleUsable
        let pending = shared.withLockUnchecked { s -> (UInt64, HostFidelityKnobs)? in
            guard s.connection == engineConnection else { return nil }
            // A dial's FIDELITY_SET waiting for the caps, or a Compressed session whose codec now does (or no
            // longer does) take the motion scale (Glass Act's AV1 ready, the link's room): the knobs again.
            let changed = s.knobs.captureScalePct != nil && !s.knobs.restoresNativeCapture && s.motionScaleCapable != usable
            guard s.captureScaleAwaitsHello || changed else { return nil }
            s.captureScaleAwaitsHello = false
            return (s.connection, s.knobs)
        }
        guard let (connection, knobs) = pending else { return }
        apply(knobs, to: engine)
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
        // Wave 10A: Compressed's capture scale is the motion scale's ceiling: the region's HEVC coded at that share
        // of its size, the Viewer scaling it up (the engine honours it only with the Viewer's bit). With the bit,
        // the capture itself stays native (`reconcileCaptureScale`): no engine rebuild, no new geometry for the
        // Viewer, pointer and lossless text at full size.
        // Strictly one or the other: the motion scale's ceiling only where it takes effect (the Viewer's bit, HEVC
        // the codec, past HELLO_OK), and then the capture stays native; otherwise the capture is scaled and the
        // ceiling stays off (both would code a 75 % capture's video at 75 % again: 56 %).
        let motionCapable = engine.state == .running && engine.motionScaleUsable
        engine.motionScaleCeilingPercent = knobs.restoresNativeCapture || !motionCapable ? nil : knobs.captureScalePct
        shared.withLockUnchecked { $0.motionScaleCapable = motionCapable }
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
        timer.setEventHandler { [weak self] in
            self?.pollFidelityState()
            self?.reportAudio()
        }
        timer.resume()
        stateTimer = timer
    }

    /// The debounce (engine queue): a state that differs from the last sent goes once it has held for
    /// `stateDebounceSeconds`.
    private func pollFidelityState() {
        if let engine {
            checkPath(engine: engine)
            reconcileAfterHello(engine: engine)
        }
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

    /// Every `audioTelemetrySeconds` (engine queue, on the state timer): what the Mac's sound sent since the last
    /// line (`audioTelemetry`), while it sends; nothing while it sends nothing.
    private func reportAudio() {
        guard options.audioTelemetrySeconds > 0, let pipeline = shared.withLockUnchecked({ $0.audioPipeline }) else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let counters = pipeline.counters
        guard let last = audioReported else {
            audioReported = (now, counters)
            return
        }
        guard now &- last.atNS >= UInt64(options.audioTelemetrySeconds * 1_000_000_000) else { return }
        audioReported = (now, counters)
        if let line = Self.audioTelemetry(counters, since: last.counters) { say(line) }
    }

    /// One line of the audio pipeline's counters since `before`, in the Host's telemetry style: the packets sent
    /// and, when silence suppression did anything, one field for it: the silent blocks held back, the keepalives
    /// among the packets, and the silences (packets stopped) and resumes (sound back). Nil when nothing was sent or
    /// held back (no sound).
    ///
    ///     darko: audio out 100
    ///     darko: audio out 3 · dtx held 197, keepalives 2, silences 1, resumes 0
    public static func audioTelemetry(_ now: AudioPipeline.Counters, since before: AudioPipeline.Counters) -> String? {
        let out = now.packetsOut - before.packetsOut
        let held = now.packetsSuppressed - before.packetsSuppressed
        let keepalives = now.keepalives - before.keepalives
        let silences = now.silences - before.silences
        let resumes = now.resumes - before.resumes
        guard out > 0 || held > 0 else { return nil }
        var line = "darko: audio out \(out)"
        if held > 0 || keepalives > 0 || silences > 0 || resumes > 0 {
            line += " · dtx held \(held), keepalives \(keepalives), silences \(silences), resumes \(resumes)"
        }
        return line
    }

    private func endOnEncodeQueue() {
        stateTimer?.cancel()
        stateTimer = nil
        pendingState = nil
        audioReported = nil
        stopInputLease(releasing: true)
        leaseLock.withLockUnchecked { l in
            l.engineReady = false
            l.sendControl = nil
            l.linkRTT = nil
        }
        engine = nil
        ceilingEncoders.removeAll()
    }

    private func installStreamReset(_ stream: any DarkoStreamTransport) {
        let (sender, pacer) = shared.withLockUnchecked { ($0.sender, $0.pacer) }
        // On the transport's own queue: the transport is running by now (`sessionBegan` comes at `.ready`).
        if let sender { stream.setOnDarkoStreamReset { [weak sender] in sender?.streamDidReset() } }
        if let pacer { stream.setOnDarkoBulkStreamReset { [weak pacer] in pacer?.streamDidReset() } }
    }

    // MARK: - Input freshness lease (engine queue; the heartbeat on the lease queue)

    /// `HostEngine.onFilterInputAt`: agent input passes untouched; without the lease, everything passes; with it, the
    /// gate decides at the input's arrival (`arrival(_:)`), and a drop injects the releases it hands back,
    /// synchronously, before returning false.
    private func filterInput(kind: UInt8, x: Int32, y: Int32, a: Int32, b: Int32, arrivedUS: UInt64,
                             engine: HostEngine?) -> Bool {
        if kind & DarkoInputKind.agentFlag != 0 {
            shared.withLockUnchecked { $0.counters.agentInputsPassed += 1 }
            return true
        }
        let nowUS = arrival(arrivedUS), clockUS = clock()
        var recheckViewOnly = false
        let isButton = InputDropLine.isButton(kind)
        let verdict = leaseLock.withLockUnchecked { l -> (decision: HostInputDecision, note: String?,
                                                          click: ClickStamp?)? in
            guard var gate = l.gate else { return nil }
            if !l.viewOnlyRefreshQueued,
               l.viewOnlyCheckedUS.map({ clockUS < $0 || clockUS - $0 >= Self.viewOnlyRecheckUS }) ?? true {
                l.viewOnlyRefreshQueued = true
                recheckViewOnly = true
            }
            // A click's stamp as it came, before the gate uses it up (for its immediate line, should it drop).
            let click = isButton ? ClickStamp(gate, nowUS: nowUS) : nil
            // A View Only peer's INPUT never reaches the gate's tracking (no held button or key, however many).
            if l.inputViewOnly {
                let decision = gate.refuseViewOnly()
                l.gate = gate
                return (decision, nil, click)
            }
            let decision = gate.evaluateInput(kind: kind, x: Int(x), y: Int(y), a: Int(a), b: Int(b), nowUS: nowUS)
            l.gate = gate
            guard decision == .allow, l.logsFirstAdmission else { return (decision, nil, click) }
            l.logsFirstAdmission = false
            return (decision, "darko: first input after resync admitted (token "
                + "\(gate.diagnostics.lastAdmittedTokenAgeUS / 1000) ms old, limit \(gate.admissionLimitMs) ms)", click)
        }
        if recheckViewOnly {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.refreshInputViewOnly() }
            }
        }
        guard let verdict else { return true }
        switch verdict.decision {
        case .allow:
            shared.withLockUnchecked { $0.counters.inputsAdmitted += 1 }
            if let note = verdict.note { say(note) }
            return true
        case let .drop(reason, releases):
            let suppressed = shared.withLockUnchecked { s -> Int? in
                s.counters.inputsRefused += 1
                s.inputDrops[reason, default: 0] += 1
                return verdict.click == nil ? nil : s.dropLineLimiter.admit(nowUS: clockUS)
            }
            inject(releases, engine: engine)
            // A click's down or up: its line now (Wave 11), at most a few a second.
            if let suppressed, let click = verdict.click {
                say("darko: input_drop side=host " + InputDropLine.fields(
                    kind: kind, button: HostInputLeaseGate.button(Int(b)), reason: reason.logName,
                    detail: click.detail, suppressed: suppressed))
            }
            return false
        }
    }

    /// A click's stamp as it reached the gate, and the gate then (Wave 11: the immediate drop line's detail): plain
    /// values, read under the lease lock only for a button's down or up.
    private struct ClickStamp {
        var generation: UInt16
        var stamp: DarkoInputStamp?
        var tokenAgeUS: UInt64?
        var admissionLimitMs: UInt16
        var awaitingResync: Bool

        init(_ gate: HostInputLeaseGate, nowUS: UInt64) {
            generation = gate.generation
            stamp = gate.stagedStamp
            tokenAgeUS = stamp.flatMap { gate.tokenAgeUS(generation: $0.generation, token: $0.token, nowUS: nowUS) }
            admissionLimitMs = gate.admissionLimitMs
            awaitingResync = gate.awaitingResync
        }

        /// `gen=5 stamp_gen=5 token=1234 token_age_ms=812 limit_ms=600` (`stamp=none` without one; no age for a token
        /// this generation doesn't remember), and `awaiting_resync=1` while the generation waits for its resync.
        var detail: String {
            var d = "gen=\(generation)"
            if let stamp {
                d += " stamp_gen=\(stamp.generation) token=\(stamp.token)"
                if let tokenAgeUS { d += " token_age_ms=\(tokenAgeUS / 1000)" }
            } else {
                d += " stamp=none"
            }
            d += " limit_ms=\(admissionLimitMs)"
            if awaitingResync { d += " awaiting_resync=1" }
            return d
        }
    }

    /// `INPUT_RESYNC` (engine queue), judged at its arrival: the Viewer holds nothing now, so whatever this session
    /// still has down is let go of; the lease the gate hands back goes at once, issued now (when it is sent), and,
    /// when accepted, the `INPUT_RESYNC_ACK` that reopens the Viewer, right behind it on the ordered stream (no
    /// heartbeat between them: both under the lease lock). A resync whose token aged out gets the new generation's
    /// lease and no ack.
    private func resyncReceived(_ resync: DarkoInputResync, arrivedUS: UInt64, engine: HostEngine) {
        let judgedUS = arrival(arrivedUS), issuingUS = clock(), ready = Self.isPastHello(engine)
        let answered = leaseLock.withLockUnchecked { l -> (outcome: HostInputResyncOutcome, gate: HostInputLeaseGate,
                                                            sent: Bool)? in
            guard var gate = l.gate else { return nil }
            Self.updateLinkEstimate(&gate, l.linkRTT)
            let outcome = gate.acceptResync(resync, nowUS: judgedUS, issuingAtUS: issuingUS)
            l.gate = gate
            l.engineReady = ready
            if outcome.isAccepted { l.logsFirstAdmission = true }
            // Accepted (the Viewer holds nothing) or restarted (a new generation): the input the Host queued and
            // hasn't posted yet is dropped before the reply goes out, and before the releases. The transport and the
            // Host's injector run on separate queues: an old click must not post after the Viewer has been answered
            // (Wave 10B review, Sol).
            switch outcome {
            case .accepted, .restarted: invalidateQueued?()
            case .ignored: break
            }
            guard ready, let lease = outcome.lease else { return (outcome, gate, false) }
            Self.send(lease, engine: engine)
            if let ack = outcome.ack {
                let message = DarkoExtMessage.inputResyncAck(ack)
                engine.sendDarkoExtension(sub: message.sub, body: message.encodePayload())
            }
            resyncReplySentForTests?()
            return (outcome, gate, true)
        }
        guard let (outcome, gate, sent) = answered else { return }
        inject(outcome.syntheticReleases, engine: engine)
        let age = gate.diagnostics.lastResyncTokenAgeUS.map { "token \($0 / 1000) ms old" } ?? "token unknown"
        shared.withLockUnchecked { s in
            if sent { s.counters.inputLeasesSent += 1 }
            if sent, outcome.ack != nil { s.counters.inputResyncAcksSent += 1 }
            if case .accepted = outcome { s.counters.inputResyncsAccepted += 1 }
            if case .restarted = outcome { s.counters.inputResyncsRestarted += 1 }
        }
        if case .accepted = outcome {
            say("darko: input resync accepted (\(age), limit \(gate.admissionLimitMs) ms\(Self.silenceNote(gate)))")
        } else if case .restarted = outcome {
            let limitMs = gate.diagnostics.lastResyncTokenLimitUS.map { $0 / 1000 } ?? UInt64(gate.admissionLimitMs)
            say("darko: input resync refused (\(age), limit \(limitMs) ms, next \(gate.admissionLimitMs) ms)")
            say("darko: input generation \(gate.generation) (stale resync)")
        }
    }

    /// `INPUT_LEASE_ACK` (engine queue), at its arrival: the Viewer's echo, which keeps the held-input watchdog quiet
    /// and a menu press's link live (`canCommitMenuInvoke`).
    private func leaseAckReceived(_ ack: DarkoInputLeaseAck, arrivedUS: UInt64) {
        let nowUS = arrival(arrivedUS)
        let valid = leaseLock.withLockUnchecked { l -> Bool? in
            guard var gate = l.gate else { return nil }
            let valid = gate.noteLeaseAck(ack, nowUS: nowUS)
            l.gate = gate
            return valid
        }
        guard let valid else { return }
        shared.withLockUnchecked { s in
            s.counters.inputLeaseAcksReceived += 1
            if valid { s.counters.inputLeaseAcksValid += 1 }
        }
    }

    /// One heartbeat now (engine queue): the held-input watchdog, then `INPUT_LEASE`. The lease queue's timer beats
    /// every `inputLeaseHeartbeatMs`; with `inputLeaseAutoHeartbeat` off, tests call this themselves.
    public func heartbeatInputLease() {
        dispatchPrecondition(condition: .onQueue(encodeQueue))
        guard let engine else { return }
        leaseOnEncodeQueue(watchdogAtUS: clock(), heartbeat: true, engine: engine)
    }

    /// The lease queue's heartbeat (`leaseTimer`), for `connection`. The held-input watchdog looks first, read-only:
    /// input overdue at `nowUS` goes to the engine queue to be looked at again there at the same moment, once
    /// whatever arrived before it has been handled (an echo held up behind a slow encode tick is no silence), and
    /// acted on there. Then the lease: straight to the control stream once the engine queue has seen the engine past
    /// its HELLO, issued and sent under the lease lock; otherwise through the engine queue, one at a time.
    private func leaseQueueTick(connection: UInt64) {
        let nowUS = clock()
        var slowNote: String?
        let (sent, watchdog, heartbeat) = leaseLock.withLockUnchecked { l -> (Bool, Bool, Bool) in
            guard l.connection == connection, var gate = l.gate else { return (false, false, false) }
            var watchdog = false
            if !l.watchdogQueued, gate.isHeldInputOverdue(nowUS: nowUS) {
                l.watchdogQueued = true
                watchdog = true
            }
            if l.engineReady, let sendControl = l.sendControl {
                Self.updateLinkEstimate(&gate, l.linkRTT)
                slowNote = Self.tooSlowNote(&l, gate)
                let message = DarkoExtMessage.inputLease(gate.issueLease(nowUS: nowUS))
                l.gate = gate
                if let bytes = ControlMessage.darkoExtension(sub: message.sub, body: message.encodePayload())
                    .encodedForSend() {
                    sendControl(Data(bytes))
                    return (true, watchdog, false)
                }
                return (false, watchdog, false)
            }
            guard !l.heartbeatQueued else { return (false, watchdog, false) }
            l.heartbeatQueued = true
            return (false, watchdog, true)
        }
        if let slowNote { say(slowNote) }
        if sent { shared.withLockUnchecked { $0.counters.inputLeasesSent += 1 } }
        guard watchdog || heartbeat else { return }
        encodeQueue.async { [weak self] in
            guard let self else { return }
            guard self.engineConnection == connection, let engine = self.engine else {
                self.leaseLock.withLockUnchecked { l in
                    if watchdog { l.watchdogQueued = false }
                    if heartbeat { l.heartbeatQueued = false }
                }
                return
            }
            self.leaseOnEncodeQueue(watchdogAtUS: watchdog ? nowUS : nil, heartbeat: heartbeat, engine: engine,
                                    clearsQueued: true)
        }
    }

    /// The heartbeat's engine-queue half. `watchdogAtUS`: the held-input watchdog at that moment (what arrived before
    /// it has been handled by now): while this session holds a button or key and the Viewer has echoed nothing fresh
    /// for the age limit, its own up cannot come in time: the generation expires, what this session held is let go
    /// of here, and the new generation's lease goes at once. `heartbeat`: `INPUT_LEASE` (the new generation's, after
    /// an expiry). `clearsQueued`: the lease queue's hop, whose flags this run clears.
    private func leaseOnEncodeQueue(watchdogAtUS: UInt64?, heartbeat: Bool, engine: HostEngine,
                                    clearsQueued: Bool = false) {
        let ready = Self.isPastHello(engine), issuingUS = clock()
        var slowNote: String?
        let tick = leaseLock.withLockUnchecked { l -> (expired: [SyntheticRelease]?, gate: HostInputLeaseGate,
                                                       sent: Bool)? in
            if clearsQueued {
                if watchdogAtUS != nil { l.watchdogQueued = false }
                if heartbeat { l.heartbeatQueued = false }
            }
            guard var gate = l.gate else { return nil }
            l.engineReady = ready
            var expired: [SyntheticRelease]?
            if let at = watchdogAtUS, gate.isHeldInputOverdue(nowUS: at) {
                expired = gate.invalidateGeneration(reason: .blackoutExpired)
            }
            var sent = false
            if ready, heartbeat || expired != nil {
                Self.issueAndSend(&gate, linkRTT: l.linkRTT, nowUS: issuingUS, engine: engine)
                slowNote = Self.tooSlowNote(&l, gate)
                sent = true
            }
            l.gate = gate
            return (expired, gate, sent)
        }
        if let slowNote { say(slowNote) }
        guard let tick else { return }
        shared.withLockUnchecked { s in
            if tick.sent { s.counters.inputLeasesSent += 1 }
            if tick.expired != nil {
                s.counters.heldInputDeadlinesExpired += 1
                s.counters.inputGenerationsInvalidated += 1
            }
        }
        guard let releases = tick.expired else { return }
        invalidateQueued?()  // (the generation's input the Host hasn't posted yet: dropped)
        inject(releases, engine: engine)
        say("darko: input generation \(tick.gate.generation) (held input, Viewer silent past \(tick.gate.heldInputMaxAgeMs) ms)")
    }

    /// How long a capture-scale request stands for the rebuild it brings (`scaleRequest`): the capture's restart takes
    /// a few hundred ms; a request that brought none (already at that scale) lapses.
    public static let scaleRebuildWindowUS: UInt64 = 3_000_000

    /// Why the rebuild configured at `configuredUS` came: the auto-scale rung (`rungMoved`: halved, or back to exactly
    /// the size it halved), else the capture-scale `request` standing, if it was asked for within
    /// `scaleRebuildWindowUS` with the capture showing then what it shows now (`sourceNow`), else `.other`. A request
    /// made before a switch to another display, window or mode never stands for the rebuild the switch brings.
    public static func rebuildReason(rungMoved: Bool, request: ScaleRequest?, sourceNow: CaptureSource,
                                     configuredUS: UInt64) -> RebuildReason {
        if rungMoved { return .autoScaleRung }
        guard let request, configuredUS >= request.atUS, configuredUS - request.atUS <= scaleRebuildWindowUS,
              request.source == sourceNow else { return .other }
        return request.reason
    }

    /// Whether an in-session rebuild keeps the input lease's generation (Wave 10C): a capture-scale change
    /// (`reason`, from `rebuildReason`) with the capture showing what it showed at the last engine (`sourceBefore`,
    /// `sourceNow`: the same window, displays and mode), to a picture of the same shape and another size, for a Viewer
    /// that drops input mapped in a grid it has left (`viewerDropsStaleGrid`: `.leaseAcrossRescale` in force). That is
    /// the same screen, resampled: nothing on it moved, so the Viewer's gate needn't close and resync (a 283 ms
    /// "Resyncing" blackout at every such change). Anything else (a display, window, mode or virtual-display change,
    /// an unexplained rebuild, a Viewer from before the feature, which would send old-grid coordinates under the kept
    /// generation) starts a new generation.
    public static func keepsInputGeneration(reason: RebuildReason, viewerDropsStaleGrid: Bool,
                                            sourceBefore: CaptureSource?, sourceNow: CaptureSource,
                                            old: (width: Int, height: Int), new: (width: Int, height: Int)) -> Bool {
        guard reason != .other, viewerDropsStaleGrid, sourceBefore == sourceNow,
              old.width > 0, old.height > 0, new.width > 0, new.height > 0,
              old.width != new.width || old.height != new.height else { return false }
        let shape = (Double(old.width) * Double(new.height)) / (Double(old.height) * Double(new.width))
        return abs(shape - 1) < 0.01
    }

    /// What the capture shows now (any thread): the target as `captureTargetChanged` last said, and the shown
    /// display's mode read now.
    private func captureSourceNow() -> CaptureSource {
        var source = shared.withLockUnchecked { $0.captureShows }
        if let display = source.virtualDisplayID ?? source.displayID { source.mode = displayMode(display) }
        return source
    }

    /// A capture-scale change was asked for (any thread): the rebuild it brings is a rescale of what the capture
    /// shows now.
    private func noteScaleRebuildRequested(_ reason: RebuildReason) {
        let source = captureSourceNow()
        let now = clock()
        shared.withLockUnchecked { $0.scaleRequest = ScaleRequest(atUS: now, reason: reason, source: source) }
    }

    /// A pure capture-scale rebuild (`keepsInputGeneration`, engine queue): the generation stands, so the Viewer's
    /// gate stays open. What this session held is let go of at the pointer carried into the new picture (already
    /// remapped), as at an invalidation: the Viewer's own release for it would be mapped in the old picture's pixels,
    /// and now comes as an orphan, refused. Input the Viewer maps in the old picture meanwhile never reaches the Mac:
    /// the new engine takes none before its HELLO_OK, and the Viewer (`.leaseAcrossRescale`) drops a move or a press
    /// mapped in a grid its engine has left, at recognition (`ViewerController.inputGridIsCurrent`) and again right
    /// before the send (`dropsInputMappedInLeftGrid`), after which a HELLO_OK may already have gone.
    private func keepGenerationAcrossRescale(engine: HostEngine, reason: RebuildReason) {
        let done = leaseLock.withLockUnchecked { l -> (releases: [SyntheticRelease], generation: UInt16)? in
            guard var gate = l.gate else { return nil }
            let releases = gate.releaseAll()
            l.gate = gate
            return (releases, gate.generation)
        }
        guard let done else { return }
        shared.withLockUnchecked { $0.counters.inputGenerationsKeptAcrossRescale += 1 }
        // The wire lease stays open, but input the Host queued in the old grid and hasn't posted yet is dropped
        // before the releases (Wave 10B review, Sol).
        invalidateQueued?()
        inject(done.releases, engine: engine)
        say("darko: input generation \(done.generation) kept across a capture-scale change (\(reason))")
    }

    /// Every token outstanding stops counting (display or window switch, engine rebuild, wake, blackout): what this
    /// session holds is let go of, and a new generation's lease goes at once. Any thread; the work runs on the
    /// engine queue. Without the lease in force, nothing.
    public func invalidateInputGeneration(reason: HostInputLeaseGate.InvalidationReason) {
        encodeQueue.async { [weak self] in self?.invalidateOnEncodeQueue(reason, sendLease: true) }
    }

    private func invalidateOnEncodeQueue(_ reason: HostInputLeaseGate.InvalidationReason, sendLease: Bool) {
        let engine = engine
        let ready = engine.map(Self.isPastHello) ?? false, issuingUS = clock()
        let done = leaseLock.withLockUnchecked { l -> (releases: [SyntheticRelease], generation: UInt16, sent: Bool)? in
            guard var gate = l.gate else { return nil }
            let releases = gate.invalidateGeneration(reason: reason)
            var sent = false
            if sendLease, ready, let engine {
                Self.issueAndSend(&gate, linkRTT: l.linkRTT, nowUS: issuingUS, engine: engine)
                sent = true
            }
            l.gate = gate
            return (releases, gate.generation, sent)
        }
        guard let done else { return }
        shared.withLockUnchecked { s in
            s.counters.inputGenerationsInvalidated += 1
            if done.sent { s.counters.inputLeasesSent += 1 }
        }
        invalidateQueued?()  // (the old generation's input the Host hasn't posted yet: dropped)
        inject(done.releases, engine: engine)
        say("darko: input generation \(done.generation) (\(reason))")
    }

    /// The engine is past its HELLO: a `DARKO_EXT` may go (engine queue).
    private static func isPastHello(_ engine: HostEngine) -> Bool {
        engine.state == .helloSent || engine.state == .running
    }

    /// A change in whether the link is too slow for the lease even at the highest age limit (under the lease lock):
    /// the line to log, once per change.
    private static func tooSlowNote(_ l: inout LeaseState, _ gate: HostInputLeaseGate) -> String? {
        guard gate.linkTooSlowForLease != l.linkTooSlowLogged else { return nil }
        l.linkTooSlowLogged = gate.linkTooSlowForLease
        return gate.linkTooSlowForLease
            ? "darko: link too slow for remote input (age limit at its \(gate.maxAgeMs) ms ceiling)"
            : "darko: link fast enough for remote input again (age limit \(gate.maxAgeMs) ms)"
    }

    /// The link's estimate, for the leases issued from now on (under the lease lock).
    private static func updateLinkEstimate(_ gate: inout HostInputLeaseGate, _ linkRTT: LinkRTTLookup?) {
        if let link = linkRTT?() { gate.updateLinkEstimate(rttUS: link.rttUS, jitterUS: link.jitterUS) }
    }

    /// The next lease, issued at `nowUS` and sent through `engine` (engine queue, under the lease lock: leases go in
    /// the order they were issued, whichever queue sends them).
    private static func issueAndSend(_ gate: inout HostInputLeaseGate, linkRTT: LinkRTTLookup?, nowUS: UInt64,
                                     engine: HostEngine) {
        updateLinkEstimate(&gate, linkRTT)
        send(gate.issueLease(nowUS: nowUS), engine: engine)
    }

    private static func send(_ lease: DarkoInputLease, engine: HostEngine) {
        let message = DarkoExtMessage.inputLease(lease)
        engine.sendDarkoExtension(sub: message.sub, body: message.encodePayload())
    }

    /// The heartbeat's timer, on the lease queue (engine queue).
    private func startLeaseTimer() {
        guard options.inputLeaseAutoHeartbeat, leaseTimer == nil,
              let heartbeatMs = leaseLock.withLockUnchecked({ $0.gate?.heartbeatMs }) else { return }
        let ms = Int(heartbeatMs)
        let timer = DispatchSource.makeTimerSource(queue: leaseQueue)
        timer.schedule(deadline: .now() + .milliseconds(ms), repeating: .milliseconds(ms), leeway: .milliseconds(5))
        let connection = engineConnection
        timer.setEventHandler { [weak self] in self?.leaseQueueTick(connection: connection) }
        timer.resume()
        leaseTimer = timer
    }

    /// The lease ends (session end, a new connection, or a Viewer without it): with `releasing`, whatever this
    /// session holds is let go (engine queue).
    private func stopInputLease(releasing: Bool) {
        leaseTimer?.cancel()
        leaseTimer = nil
        let releases = leaseLock.withLockUnchecked { l -> [SyntheticRelease] in
            var releases: [SyntheticRelease] = []
            if releasing, var gate = l.gate { releases = gate.releaseAll() }
            l.gate = nil
            l.logsFirstAdmission = false
            l.heartbeatQueued = false
            l.watchdogQueued = false
            return releases
        }
        inject(releases, engine: engine)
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

    /// The lease gate of `connection`, as it is now (any thread; nil without the lease, or for another connection).
    private func leaseGate(for connection: UInt64) -> HostInputLeaseGate? {
        leaseLock.withLockUnchecked { l in l.connection == connection ? l.gate : nil }
    }

    /// "; after N ms of Viewer silence" when the Viewer's last silence ended within a second of this resync.
    private static func silenceNote(_ gate: HostInputLeaseGate) -> String {
        let d = gate.diagnostics
        guard let start = d.lastSilenceStartUS, let end = d.lastSilenceEndUS, let resync = d.lastResyncAtUS,
              end <= resync, resync - end <= 1_000_000 else { return "" }
        return "; after \((end - start) / 1000) ms of Viewer silence"
    }

    private static func status(_ gate: HostInputLeaseGate) -> InputLeaseStatus {
        InputLeaseStatus(generation: gate.generation, awaitingResync: gate.awaitingResync, maxAgeMs: gate.maxAgeMs,
                         admissionLimitMs: gate.admissionLimitMs, heldButtons: gate.heldButtons,
                         heldKeys: gate.heldKeys, heldInputMaxAgeMs: gate.heldInputMaxAgeMs,
                         diagnostics: gate.diagnostics)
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
        cancelUnlocks()
        self.peer = peer
        refreshInputViewOnly()
        sessionActive = true
        appliedCaptureScale = nil
        nativeScaleRequestedForSession = false
        refreshHostCaptureReduced()
        decision = nil
        epoch = 0
        audioStateStorage = nil
        lastLockState = nil
        lastWindowAaCapsSent = nil
        menuShown = nil
        pendingMenuInvokes.removeAll()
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
        cancelUnlocks()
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
        menuShown = nil
        pendingMenuInvokes.removeAll()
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
        let shows = CaptureSource(windowID: windowID, displayID: sharedDisplayID, virtualDisplayID: virtualDisplayID)
        shared.withLockUnchecked { s in
            // Another window or display: a capture-scale request made before it is not for the rebuild it brings.
            if s.captureShows != shows { s.scaleRequest = nil }
            s.captureShows = shows
        }
        refreshInputViewOnly()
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
        // No menu tree or press answer begun before this goes now, and none already on its way is written.
        shared.withLockUnchecked { $0.menuEpoch &+= 1 }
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
        shared.withLockUnchecked { $0.audioPipeline = p }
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

    /// The Viewer's `EXT_HELLO` was answered (main): the states that follow it, `onFeaturesNegotiated`, then the
    /// curtain's state unless that handler sent one.
    @MainActor
    private func viewerSaidHello(connection: UInt64) {
        guard sessionActive, shared.withLockUnchecked({ $0.connection }) == connection else { return }
        refreshInputViewOnly()
        publishAudioState()
        lastLockState = nil
        publishLockState()
        lastWindowAaCapsSent = nil
        publishWindowAaCaps()
        curtainSentSinceHello = false
        if let negotiatedHandler {
            negotiatedHandler(shared.withLockUnchecked { $0.activeFeatures }, peer)
            guard isCurrent(connection) else { return }
        }
        publishCurtainStateAfterHello(connection: connection)
    }

    /// After each `EXT_HELLO` answer (main): the features in force this connection and its peer, before the
    /// session sends the curtain's state. The Host app's curtain may call `sendCurtainState` here with a fresh one.
    @MainActor
    public var onFeaturesNegotiated: (@MainActor (DarkoFeatures, DarkoPeer) -> Void)? {
        get { negotiatedHandler }
        set { negotiatedHandler = newValue }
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
        let (current, rung, reduced, request, motionCapable) = shared.withLockUnchecked {
            ($0.connection, $0.rungHalved, $0.hostCaptureReduced, $0.requestScaleChange, $0.motionScaleCapable)
        }
        guard current == connection, let request else { return }
        // (With the Viewer's reduced-HEVC bit, Compressed scales the motion, not the capture: `apply`.)
        let want = knobs.restoresNativeCapture || motionCapable ? nil : knobs.captureScalePct
        if knobs.restoresNativeCapture {
            guard !nativeScaleRequestedForSession || rung || reduced || appliedCaptureScale != nil else { return }
            nativeScaleRequestedForSession = true
        } else {
            guard want != appliedCaptureScale else { return }
        }
        appliedCaptureScale = want
        let source = captureSourceNow()
        let requestedUS = clock()
        shared.withLockUnchecked { s in
            s.captureScaled = want != nil
            s.scaleRequest = ScaleRequest(atUS: requestedUS, reason: .sessionCaptureScale, source: source)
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

    /// One `UNLOCK_REQUEST` (main). Its password is wiped once answered, and never logged, nor its length. Never on
    /// a relayed path (`unavailable`): a password is typed only for a Viewer reached directly. The attempt is
    /// tracked: the session's end or replacement cancels it, and it types nothing once its session may no longer
    /// unlock (`unlockStillAllowed`, asked through the typing gate's wait and right before typing).
    @MainActor
    private func unlockRequested(_ box: UnlockRequestBox, connection: UInt64) {
        guard isCurrent(connection) else { return box.wipe() }
        let id = box.request.requestID, requestEpoch = box.request.epoch
        guard liveConnection(with: .autoUnlock) == connection, !isRelayedNow(), let service = unlockServiceStorage
        else {
            box.wipe()
            sendUnlockResult(DarkoUnlockResult(requestID: id, epoch: requestEpoch, result: .unavailable),
                             connection: connection)
            return
        }
        say("darko: unlock request \(id) for lock \(requestEpoch)")
        let peer = peer
        unlockSerial &+= 1
        let serial = unlockSerial
        unlockTasks[serial] = Task { @MainActor [weak self] in
            await service.handle(box, peer: peer, stillAllowed: { [weak self] in
                self?.unlockStillAllowed(connection: connection, peer: peer) ?? false
            }, report: { result in
                self?.sendUnlockResult(result, connection: connection)
            })
            guard let self else { return }
            self.unlockTasks[serial] = nil
            self.publishLockState()
        }
    }

    /// An unlock for `connection` may still type (main): its session is the live one with Auto-Unlock in force, on
    /// a direct path, for a peer that may unlock (not a view-only key, nor an agent).
    @MainActor
    private func unlockStillAllowed(connection: UInt64, peer: DarkoPeer) -> Bool {
        guard isCurrent(connection), liveConnection(with: .autoUnlock) == connection, !isRelayedNow() else {
            return false
        }
        return !isRestrictedPeer(peer)
    }

    /// The connection's packet path is relayed (TURN), as last sampled or as its stream says now (main).
    @MainActor
    private func isRelayedNow() -> Bool {
        let (relayed, stream) = shared.withLockUnchecked { s in (s.relayed, s.stream) }
        return relayed || stream?.pathInfo.route == .relayed
    }

    /// Main's View Only verdict for the session's peer, handed to the engine queue's input filter (main): its INPUT is
    /// refused before the lease gate tracks a button or key. On a change to View Only, whatever this session still
    /// held is let go of at once (the Host app can switch a key mid-press). Agents are not refused here: their input
    /// carries the agent flag and never meets the gate.
    @MainActor
    private func refreshInputViewOnly() {
        let viewOnly = peer.isViewOnly || (peerViewOnlyCheck?(peer) ?? false)
        let now = clock()
        let became = leaseLock.withLockUnchecked { l -> Bool in
            let became = viewOnly && !l.inputViewOnly
            l.inputViewOnly = viewOnly
            l.viewOnlyCheckedUS = now
            l.viewOnlyRefreshQueued = false
            return became
        }
        guard became else { return }
        encodeQueue.async { [weak self] in
            guard let self else { return }
            let releases = self.leaseLock.withLockUnchecked { l -> [SyntheticRelease] in
                guard l.inputViewOnly, var gate = l.gate else { return [] }
                let releases = gate.releaseAll()
                l.gate = gate
                return releases
            }
            self.inject(releases, engine: self.engine)
        }
    }

    /// A view-only key or an agent (main): never the Mac's lock screen, All Screens' snapshots or a window's Aa.
    @MainActor
    private func isRestrictedPeer(_ peer: DarkoPeer) -> Bool {
        peer.isViewOnly || peer.isAgent || (peerViewOnlyCheck?(peer) ?? false)
    }

    /// Unlock attempts under way end (main): their session ended or was replaced.
    @MainActor
    private func cancelUnlocks() {
        for task in unlockTasks.values { task.cancel() }
        unlockTasks.removeAll()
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

    /// One `OVERVIEW_REQUEST` (main). Snapshots of every screen are only for a Viewer that may see them: a view-only
    /// key, an agent, or a session sharing one window (or still choosing one) is `failed`, without capturing; the
    /// same holds again when a capture is ready, before anything is queued.
    @MainActor
    private func overviewRequested(_ request: DarkoOverviewRequest, connection: UInt64) {
        guard isCurrent(connection) else { return }
        guard liveConnection(with: .overview) == connection else {
            sendOverviewState(DarkoOverviewState(seq: request.seq, displayID: request.displayID, status: .notOffered),
                              connection: connection)
            return
        }
        guard overviewAllowed() else {
            shared.withLockUnchecked { $0.counters.overviewRequestsRefused += 1 }
            sendOverviewState(DarkoOverviewState(seq: request.seq, displayID: request.displayID, status: .failed),
                              connection: connection)
            return
        }
        thumbnailer.request(request) { [weak self] seq, displayID, status, chunks in
            guard let self, self.isCurrent(connection) else { return }
            var status = status
            if status == .sending, !self.overviewAllowed() {
                // The peer or the shared target changed while the capture ran: never these snapshots.
                self.shared.withLockUnchecked { $0.counters.overviewRequestsRefused += 1 }
                status = .failed
            }
            if status == .sending {
                // The chunks go on the bulk stream only, paced; never on the audio's darko stream. Queued before
                // `sending` is said: a pacer at its caps (Fable 1.6) answers `busy`, and a newer snapshot of the same
                // screen replaces one still waiting.
                let pacer = self.shared.withLockUnchecked { s in s.connection == connection ? s.pacer : nil }
                switch pacer?.enqueue(chunks, coalesceKey: Self.overviewCoalesceKey(displayID)) {
                case .queued?, .coalesced?, .empty?: break
                case .busy?:
                    self.shared.withLockUnchecked { $0.counters.overviewRequestsBusy += 1 }
                    status = .busy
                case .closed?, nil: status = .failed
                }
            }
            self.sendOverviewState(DarkoOverviewState(seq: seq, displayID: displayID, status: status,
                                                      totalBytes: status == .sending ? chunks.first?.totalBytes ?? 0
                                                          : 0), connection: connection)
        }
    }

    /// The pacer's coalescing key for one screen's snapshot: a newer one replaces an older one still waiting.
    static func overviewCoalesceKey(_ displayID: UInt32) -> String { "overview:\(displayID)" }

    /// All Screens may show this session's peer every screen (main): not a view-only key or an agent, and not a
    /// session sharing one window (nor one still choosing it).
    @MainActor
    private func overviewAllowed() -> Bool {
        !isRestrictedPeer(peer) && target.windowID == 0 && !target.awaitingWindowSelection
    }

    /// `OVERVIEW_CANCEL` (main): the round stops, and whatever of it the pacer still holds goes too (the engine
    /// queue cancelled it at receipt; a capture that finished on main since may have queued more).
    @MainActor
    private func overviewCancelled(_ cancel: DarkoOverviewCancel, connection: UInt64) {
        guard isCurrent(connection) else { return }
        thumbnailerStorage?.cancel(seq: cancel.seq)
        shared.withLockUnchecked { s in s.connection == connection ? s.pacer : nil }?.cancel(seq: cancel.seq)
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

    /// One `WINDOW_AA_SET` (main): a view-only key or an agent never resizes a window (`refused`); a window that
    /// isn't the one shared is `notShared`; otherwise the Host app's resizer answers.
    @MainActor
    private func windowAaRequested(_ set: DarkoWindowAaSet, connection: UInt64) {
        guard isCurrent(connection), liveConnection(with: .windowAa) == connection else { return }
        func answer(_ status: WindowAaStatus) {
            sendWindowAaState(DarkoWindowAaState(seq: set.seq, windowID: set.windowID, status: status,
                                                 appliedAaX100: 0, actualWidth: 0, actualHeight: 0),
                              connection: connection)
        }
        guard !isRestrictedPeer(peer) else { return answer(.refused) }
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

    // MARK: - Mac menu bar (main)

    /// Live View Only verdict for the active peer (main). Glass Act holds per-key View Only approvals in
    /// `AgentAccess`, which can also change mid-session (`setViewerViewOnly`), so the Host app wires this to
    /// `agentAccess.admit(agentInput: false) != nil`. Checked on receipt, before `AXPress` (`canCommitMenuInvoke`),
    /// and before unsolicited top-level pushes (`pushMenuBarTop`).
    @MainActor
    public var isPeerViewOnly: (@MainActor (DarkoPeer) -> Bool)? {
        get { peerViewOnlyCheck }
        set {
            peerViewOnlyCheck = newValue
            refreshInputViewOnly()
        }
    }

    /// The Host app's menu mirror (`SillMenuMirror`, behind the app's glue): one `MENUBAR_REQUEST` in (the top level,
    /// which subscribes or unsubscribes, or one menu's items), the `MENUBAR_TREE` that answers it out, its token set
    /// to the request's (`DarkoMenuBarTree.fitting` keeps it within 60 KiB). Nil: every request is `notOffered`.
    /// Asked only once the session's own refusals passed (feature, peer, lock). If the Mac locks or unlocks while it
    /// works, its tree never goes: a status-only answer does (`locked`, or `changed` once unlocked again).
    @MainActor
    public var onMenuBarRequest: (@MainActor (DarkoMenuBarRequest) async -> DarkoMenuBarTree)? {
        get { menuBarRequestHandler }
        set { menuBarRequestHandler = newValue }
    }

    /// The Host app's press: one `MENUBAR_INVOKE` in, its `MENUBAR_RESULT` out, with the invoke's token and version.
    /// Nil: every press is `notOffered`. Asked only once the session's own refusals passed (feature, peer, lock, the
    /// lease stamp's freshness, and the version and app of the last tree shown). Immediately before it presses
    /// (`AXPress`, after its own walk to the item), it calls `canCommitMenuInvoke(_:)` and presses only on nil,
    /// answering that outcome otherwise. If the Mac locks or unlocks while it works, its note never goes: a press it
    /// made is still answered as made, any other answer becomes `locked` (or `changed`).
    @MainActor
    public var onMenuBarInvoke: (@MainActor (DarkoMenuBarInvoke) async -> DarkoMenuBarResult)? {
        get { menuBarInvokeHandler }
        set { menuBarInvokeHandler = newValue }
    }

    /// Whether the press `invoke` may be made now (main): nil when it may, otherwise the outcome to answer in its
    /// place. `onMenuBarInvoke` calls this immediately before `AXPress`; the session runs the same checks when the
    /// press arrives, before the handler. In order:
    /// - `late`: not a press in flight on the live connection (that connection ended or was replaced, or the press
    ///   was never handed to the handler);
    /// - `notOffered`, `notAllowed`, `locked`: the menu bar no longer in force, a view-only key or an agent, the Mac
    ///   locked;
    /// - `changed`: the Mac locked or unlocked since the press arrived;
    /// - `late`: with the input lease in force, its stamp's generation (`leaseGeneration`, taken where the person
    ///   chose the item; the stamp itself was fresh at its arrival) is no longer the gate's, or awaits the Viewer's
    ///   resync, or the link went silent: no echo from the Viewer within the age limit. The Host's own walk to the
    ///   item ages nothing on a live link, but a press chosen before a blackout is never made after it;
    /// - `changed`: its version or app is not the last tree shown.
    @MainActor
    public func canCommitMenuInvoke(_ invoke: DarkoMenuBarInvoke) -> DarkoMenuOutcome? {
        guard let pending = pendingMenuInvokes[invoke.token], pending.invoke == invoke else { return .late }
        return menuInvokeRefusal(invoke, connection: pending.connection, epoch: pending.epoch, lease: .commit)
    }

    /// The top level changed (a new target app, a new version): sent unasked, token 0, to a Viewer with the menu bar
    /// in force that may see it (not a view-only key or an agent; not while the Mac is locked). False when not sent,
    /// or when `tree` isn't a top level.
    @MainActor
    @discardableResult
    public func pushMenuBarTop(_ tree: DarkoMenuBarTree) -> Bool {
        guard tree.kind == .top, let connection = liveConnection(with: .menuBar),
              menuBarRefusal(connection: connection, handled: true) == nil else { return false }
        var push = tree
        push.token = 0
        return sendMenuBarTree(push, connection: connection)
    }

    /// The session's own refusal of a request or press on `connection` (main), before any handler, in the order the
    /// blueprint checks them: not in force (or no handler), a view-only key or an agent, the Mac locked; and, for an
    /// answer that comes back from a handler, the menu epoch moved (`changed`).
    private enum MenuBarRefusal {
        case notOffered, notAllowed, locked, changed

        var status: DarkoMenuStatus {
            switch self {
            case .notOffered: .notOffered
            case .notAllowed: .notAllowed
            case .locked: .locked
            case .changed: .changed
            }
        }

        var outcome: DarkoMenuOutcome {
            switch self {
            case .notOffered: .notOffered
            case .notAllowed: .notAllowed
            case .locked: .locked
            case .changed: .changed
            }
        }
    }

    @MainActor
    private func menuBarRefusal(connection: UInt64, handled: Bool) -> MenuBarRefusal? {
        guard liveConnection(with: .menuBar) == connection, handled else { return .notOffered }
        if isRestrictedPeer(peer) { return .notAllowed }
        if screenLocked { return .locked }
        return nil
    }

    /// The menu epoch now (main; it moves at every lock change and connection change).
    @MainActor
    private var menuEpoch: UInt64 { shared.withLockUnchecked { $0.menuEpoch } }

    /// What a handler's answer, begun in `epoch` on `connection` (still current), must give way to (main): the
    /// session's refusals as they stand now, or `changed` when the Mac locked and unlocked meanwhile. Nil: it goes.
    @MainActor
    private func menuAnswerSuperseded(connection: UInt64, epoch: UInt64) -> MenuBarRefusal? {
        if let refusal = menuBarRefusal(connection: connection, handled: true) { return refusal }
        return menuEpoch == epoch ? nil : .changed
    }

    /// A press's lease check: at receipt, its stamp fresh at its arrival (`atUS`, on the lease's clock); right
    /// before the press, its generation still the gate's and the link live.
    private enum MenuLeaseCheck {
        case receipt(atUS: UInt64)
        case commit
    }

    /// Every check on a press, at receipt (`epoch` now) and right before it is made (`canCommitMenuInvoke`), in
    /// that method's order (main). Nil: it may be made.
    @MainActor
    private func menuInvokeRefusal(_ invoke: DarkoMenuBarInvoke, connection: UInt64, epoch: UInt64,
                                   lease check: MenuLeaseCheck) -> DarkoMenuOutcome? {
        guard isCurrent(connection) else { return .late }
        if let refusal = menuBarRefusal(connection: connection, handled: menuBarInvokeHandler != nil) {
            return refusal.outcome
        }
        if menuEpoch != epoch { return .changed }
        guard menuInvokeLeaseHolds(invoke, connection: connection, check: check) else {
            shared.withLockUnchecked { $0.counters.menuBarInvokesStale += 1 }
            return .late
        }
        if let shown = menuShown,
           shown.version != invoke.version || shown.appPID != invoke.appPID || shown.epoch != epoch {
            return .changed
        }
        return nil
    }

    /// The press's lease stamp against the Host's gate as it is now (main). Always true without the lease in force;
    /// with it, false while there is no gate for this connection, and otherwise `check`'s: at receipt, a stamp the
    /// gate would admit for an INPUT that arrived with it (`isLeaseFresh` at the arrival); right before the press, a
    /// generation still in force on a live link (`isLeaseLive` now).
    @MainActor
    private func menuInvokeLeaseHolds(_ invoke: DarkoMenuBarInvoke, connection: UInt64,
                                      check: MenuLeaseCheck) -> Bool {
        guard shared.withLockUnchecked({ $0.activeFeatures.contains(.inputLease) }) else { return true }
        guard let gate = leaseGate(for: connection) else { return false }
        switch check {
        case .receipt(let atUS):
            return gate.isLeaseFresh(generation: invoke.leaseGeneration, token: invoke.leaseToken, nowUS: atUS)
        case .commit:
            return gate.isLeaseLive(generation: invoke.leaseGeneration, nowUS: clock())
        }
    }

    @MainActor
    private func menuBarRequested(_ request: DarkoMenuBarRequest, connection: UInt64) {
        guard isCurrent(connection) else { return }
        shared.withLockUnchecked { $0.counters.menuBarRequestsReceived += 1 }
        let handler = menuBarRequestHandler
        if let refusal = menuBarRefusal(connection: connection, handled: handler != nil) {
            shared.withLockUnchecked { $0.counters.menuBarRefusals += 1 }
            sendMenuBarTree(.answer(to: request, status: refusal.status), connection: connection)
            return
        }
        guard let handler else { return }
        let epoch = menuEpoch
        Task { @MainActor [weak self] in
            var tree = await handler(request)
            tree.token = request.token
            guard let self else { return }
            guard self.isCurrent(connection) else {
                self.shared.withLockUnchecked { $0.counters.menuBarLateAnswersDropped += 1 }
                return
            }
            if let refusal = self.menuAnswerSuperseded(connection: connection, epoch: epoch) {
                // The Mac locked (or locked and unlocked) while the menu was read: never that tree.
                self.shared.withLockUnchecked { $0.counters.menuBarAnswersSuperseded += 1 }
                self.sendMenuBarTree(.answer(to: request, status: refusal.status), connection: connection)
                return
            }
            self.sendMenuBarTree(tree, connection: connection)
        }
    }

    /// One `MENUBAR_INVOKE` (main), which arrived at `receivedUS` (the lease's clock).
    @MainActor
    private func menuBarInvoked(_ invoke: DarkoMenuBarInvoke, connection: UInt64, receivedUS: UInt64) {
        guard isCurrent(connection) else { return }
        shared.withLockUnchecked { $0.counters.menuBarInvokesReceived += 1 }
        let epoch = menuEpoch
        if let outcome = menuInvokeRefusal(invoke, connection: connection, epoch: epoch,
                                           lease: .receipt(atUS: receivedUS)) {
            shared.withLockUnchecked { $0.counters.menuBarRefusals += 1 }
            sendMenuBarResult(DarkoMenuBarResult(answering: invoke, outcome: outcome), connection: connection)
            return
        }
        guard let handler = menuBarInvokeHandler else { return }
        menuInvokeSerial &+= 1
        let id = menuInvokeSerial
        pendingMenuInvokes[invoke.token] = PendingMenuInvoke(id: id, invoke: invoke, connection: connection,
                                                             epoch: epoch)
        Task { @MainActor [weak self] in
            var result = await handler(invoke)
            guard let self else { return }
            if self.pendingMenuInvokes[invoke.token]?.id == id { self.pendingMenuInvokes[invoke.token] = nil }
            result.token = invoke.token
            result.version = invoke.version
            guard self.isCurrent(connection) else {
                self.shared.withLockUnchecked { $0.counters.menuBarLateAnswersDropped += 1 }
                return
            }
            if let refusal = self.menuAnswerSuperseded(connection: connection, epoch: epoch) {
                // The Mac locked (or locked and unlocked) meanwhile: a press made is still answered as made (the
                // handler checked `canCommitMenuInvoke` right before it), anything else as the refusal; never a note.
                self.shared.withLockUnchecked { $0.counters.menuBarAnswersSuperseded += 1 }
                let outcome = result.outcome.pressedItem ? result.outcome : refusal.outcome
                result = DarkoMenuBarResult(answering: invoke, outcome: outcome)
            }
            self.sendMenuBarResult(result, connection: connection)
        }
    }

    /// One tree to the Viewer of `connection` (main), by `DarkoMenuBarTree.route()`: inline on the control stream
    /// while it fits in 8 KiB, else whole on the bulk stream at once (`sendNow`, on the pacer's own queue: never the
    /// engine's), never behind the thumbnails. Either way it is dropped right before its write if the menu epoch has
    /// moved since (the Mac locked, or the connection changed). An `ok` tree's version and app become what a press
    /// must name. False when not sent.
    @MainActor
    @discardableResult
    private func sendMenuBarTree(_ tree: DarkoMenuBarTree, connection: UInt64) -> Bool {
        guard let route = tree.route() else {
            shared.withLockUnchecked { $0.counters.menuBarTreesUnsendable += 1 }
            say("darko: menu tree \(tree.token) over the 64 KiB body cap (\(tree.encodedLength) B) dropped")
            return false
        }
        let epoch = menuEpoch
        switch route {
        case .control(let payload):
            if tree.status == .ok { menuShown = (tree.version, tree.appPID, epoch) }
            encodeQueue.async { [weak self] in
                guard let self, self.engineConnection == connection, let engine = self.engine,
                      self.menuTreeMayBeWritten(epoch: epoch, counting: \.menuBarTreesInline) else { return }
                engine.sendDarkoExtension(sub: DarkoWire.Sub.menuBarTree, body: payload)
            }
            return true
        case .bulk(let tlv):
            let pacer = shared.withLockUnchecked { s in s.connection == connection ? s.pacer : nil }
            // A newer top level supersedes one still on its way (the Viewer takes only the newest); a menu answers
            // one request's token, so it never replaces another.
            let outcome = pacer?.sendNow(tlv, coalesceKey: tree.kind == .top ? "menu:top" : nil, unless: { [weak self] in
                !(self?.menuTreeMayBeWritten(epoch: epoch, counting: \.menuBarTreesBulk) ?? false)
            })
            if outcome?.accepted == true, tree.status == .ok { menuShown = (tree.version, tree.appPID, epoch) }
            guard outcome == .busy else { return outcome?.accepted ?? false }
            // The bulk stream's backlog is at its caps (Fable 1.6): an answer the Viewer waits for says so, inline.
            shared.withLockUnchecked { $0.counters.menuBarTreesBusy += 1 }
            if tree.token != 0, let busy = DarkoMenuBarTree(token: tree.token, version: tree.version,
                                                            appPID: tree.appPID, status: .failed, path: tree.path,
                                                            note: "busy") {
                return sendMenuBarTree(busy, connection: connection)
            }
            return false
        }
    }

    /// Right before a tree's write (the engine's or the pacer's queue): true, counted in `counter`, while the menu
    /// epoch is still `epoch`; false, counted suppressed, once it has moved.
    private func menuTreeMayBeWritten(epoch: UInt64, counting counter: WritableKeyPath<Counters, Int>) -> Bool {
        shared.withLockUnchecked { s in
            guard s.menuEpoch == epoch else {
                s.counters.menuBarTreesSuppressed += 1
                return false
            }
            s.counters[keyPath: counter] += 1
            return true
        }
    }

    @MainActor
    private func sendMenuBarResult(_ result: DarkoMenuBarResult, connection: UInt64) {
        shared.withLockUnchecked { $0.counters.menuBarResultsSent += 1 }
        sendExtension(.menuBarResult(result), connection: connection)
    }

    // MARK: - Privacy Curtain (main)

    /// The Host app's curtain (`HostCurtain`, over SillPrivacyCurtain's `CurtainPolicy`): one `CURTAIN_SET` and the
    /// session's peer in (a view-only key or an agent may not curtain: `CurtainPolicy.State.set(peerAllowed:)`), and
    /// out either the `CURTAIN_STATE` that answers it at once (sent with the request's `seq`, and kept as the
    /// curtain's state) or nil when the answer follows through `sendCurtainState` (once the capture exclusion is
    /// confirmed, say). Return it or send it, not both. Nil, or the feature not in force: every request is answered
    /// `disabledOnHost`, inactive.
    @MainActor
    public var onCurtainSet: (@MainActor (DarkoCurtainSet, DarkoPeer) -> DarkoCurtainState?)? {
        get { curtainSetHandler }
        set { curtainSetHandler = newValue }
    }

    /// The curtain's state, each time it changes, with a session or without (main). Kept as the curtain's state:
    /// sent now with `.privacyCurtain` in force, and again (seq 0) after each `EXT_HELLO`.
    @MainActor
    public func sendCurtainState(_ state: DarkoCurtainState) {
        curtainStateStorage = state
        guard let connection = liveConnection(with: .privacyCurtain) else { return }
        sendCurtainStateMessage(state, connection: connection)
    }

    /// The curtain's state as the Host app last reported it (`sendCurtainState`, `onCurtainSet`); nil: never.
    @MainActor
    public var curtainState: DarkoCurtainState? { curtainStateStorage }

    @MainActor
    private func curtainSetRequested(_ set: DarkoCurtainSet, connection: UInt64) {
        guard isCurrent(connection) else { return }
        shared.withLockUnchecked { $0.counters.curtainSetsReceived += 1 }
        guard liveConnection(with: .privacyCurtain) == connection, let handler = curtainSetHandler else {
            sendCurtainStateMessage(DarkoCurtainState(seq: set.seq, active: false, status: .disabledOnHost),
                                    connection: connection)
            return
        }
        guard var state = handler(set, peer) else { return }
        state.seq = set.seq
        curtainStateStorage = state
        guard isCurrent(connection) else { return }
        sendCurtainStateMessage(state, connection: connection)
    }

    /// After `EXT_HELLO` (main), unless `onFeaturesNegotiated` sent one: the curtain's state as last reported, unasked
    /// (seq 0); never reported, `off` (`disabledOnHost` without a handler).
    @MainActor
    private func publishCurtainStateAfterHello(connection: UInt64) {
        guard !curtainSentSinceHello, liveConnection(with: .privacyCurtain) == connection else { return }
        var state = curtainStateStorage
            ?? DarkoCurtainState(active: false, status: curtainSetHandler == nil ? .disabledOnHost : .off)
        state.seq = 0
        sendCurtainStateMessage(state, connection: connection)
    }

    @MainActor
    private func sendCurtainStateMessage(_ state: DarkoCurtainState, connection: UInt64) {
        curtainSentSinceHello = true
        shared.withLockUnchecked { $0.counters.curtainStatesSent += 1 }
        sendExtension(.curtainState(state), connection: connection)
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
