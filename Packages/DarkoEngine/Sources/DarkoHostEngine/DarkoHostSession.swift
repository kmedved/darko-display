// DarkoEngine — one Host session's darko-display half: 3-mode fidelity on the engine queue, the Mac's sound on the darko
// stream, the input freshness lease, Auto-Unlock, All Screens snapshots on the bulk stream, stopping an agent, opening
// an app, typing composed text and the Viewer as the Mac's microphone, and the bridges to the Host app's per-window Aa,
// menu mirror and Privacy Curtain, whose Apache-2.0 halves stay behind closures here. The Host app's bridge forwards
// Glass Act's `HostSessionExtension` seam here (Apps/Host/HostExtensionPoint.swift).

#if os(macOS)
public import Foundation
public import CoreGraphics
public import GlassActCore
public import GlassActTransport
import GlassActWire
public import DarkoCore
import DarkoAudioWire
import DarkoAudioHost
import ApplicationServices
import Carbon
import os

/// The Host side of one session at a time, across every engine the Host builds for it. The features in force are the
/// intersection of the Viewer's `EXT_HELLO` and `options.features`; messages of a feature not in force are ignored, or
/// refused where the Viewer waits for an answer.
///
/// The Host app may bring an `INPUT_STAMP` and the INPUT behind it on its own input queue instead of the engine queue
/// (Glass Act's `HostInputRouter`, by `HostEngine.inputExtensionOrder`; never both at once): that path touches only
/// what is under the two locks, and its releases are injected from there.
///
/// Three queues own the state:
/// - the **engine queue** (the Host's `encodeQueue`): `configure` for each engine before its `start()`, every
///   `DARKO_EXT` and INPUT from the Viewer, the fidelity knobs and `FIDELITY_STATE`, and every injection of the input
///   lease, in order;
/// - the **lease queue**: the `INPUT_LEASE` heartbeat, so a slow encode tick never holds it up;
/// - the **main actor**: session start and end, the capture target, the screen lock, the sound, and the answers of
///   Auto-Unlock, All Screens, per-window Aa, the menu bar, the curtain, the session controls (agents, apps, composed
///   text) and the remote mic (its sound goes on from the engine queue).
///
/// What they share is under `shared`'s lock, the lease under `leaseLock`; neither is ever taken while holding the other.
/// Leases are issued and sent under `leaseLock`, so they go in the order they were issued.
public final class DarkoHostSession: @unchecked Sendable {   // state under `shared`'s lock, or confined as marked
    struct Options: Sendable {
        /// `FIDELITY_STATE` is sent once a changed state has held this long (exact↔inexact flapping is filtered).
        var stateDebounceSeconds = 0.25
        /// How often the engine is sampled for `FIDELITY_STATE` (and the packet path for the relay ceiling).
        var statePollSeconds = 0.05
        /// A capture-target change is acted on once it has held this long (the Host sets the window, display and
        /// filter in either order; a display switch settles in a few hundred ms). `AUDIO_SET` waits for it too, and
        /// at a session's start for at most this long, so the sound's first source is the settled one.
        var captureTargetDebounceSeconds = 0.4
        /// `regionQuietFloorTicks` for Compressed with `holdVideo`: ~5 s by the engine's wall-time rule
        /// (`videoQuietUSLimit` 2.1 s × 215 / `videoQuietTicksLimit` 90).
        var holdVideoQuietFloorTicks = 215
        /// While a shared window's app is unknown (no sound, `AudioSourcePolicy` rule 5), its owner is looked up
        /// again this often.
        var windowOwnerRetrySeconds = 0.5
        /// What this Host offers in its `EXT_HELLO`; the features in force are this and the Viewer's.
        var features = DarkoFeatures.all.union(.pausesInputLease)
        /// `INPUT_LEASE`'s interval.
        var inputLeaseHeartbeatMs = HostInputLeaseGate.defaultHeartbeatMs
        /// Issue `INPUT_LEASE` on a timer (off: only through `heartbeatInputLease()`, for deterministic tests).
        var inputLeaseAutoHeartbeat = true
        /// The video and tile caps on a relayed (TURN) path, in Hybrid and Compressed (nil: none): a relay's monthly
        /// quota isn't spent on Hybrid's unbounded video. Strict is never capped.
        var relayedCeiling: CompressedParams? = .default
        /// While the screen is locked, `LOCK_STATE` readiness is looked at this often.
        var lockPollSeconds = 0.5
        /// With composed text in force, whether a password field has the keyboard is looked at this often.
        var secureInputPollSeconds = 0.5
        /// While the Viewer is the Mac's microphone, whether its sound still comes, and it still may, is looked at this
        /// often.
        var remoteMicPollSeconds = 0.1
        /// An offered copy the Viewer doesn't take is let go of after this long.
        var fileOfferSeconds = 60.0
        /// One `OVERVIEW_THUMB` chunk per this interval on the bulk stream.
        var overviewChunkIntervalSeconds = DarkoStreamBulkPacer.defaultInterval
    }

    /// Builds the audio source for a key (default: ScreenCaptureKit). Tests inject their own. `queue` is the
    /// pipeline's, where the source must deliver.
    typealias AudioSourceMaker = @MainActor @Sendable (_ key: AudioKey, _ decision: AudioSourceDecision,
                                                       _ queue: DispatchQueue) async -> AudioPipeline.Made
    /// The app owning a window (default: CGWindowList).
    public typealias WindowOwnerLookup = @Sendable (_ windowID: UInt32) -> (pid: pid_t, name: String)?
    /// Whether the Host's own scaling has the capture below its full size (`HostControls.captureIsReduced`).
    public typealias CaptureReductionLookup = @MainActor @Sendable () -> Bool
    /// `HostControls.injectSyntheticRelease`: on the engine queue, synchronously, lets go of one key (kind 6) or
    /// button (kind 3) this session pressed, past `onFilterInputAt`.
    public typealias SyntheticReleaseInjector = @Sendable (_ kind: UInt8, _ x: Int32, _ y: Int32, _ a: Int32,
                                                           _ b: Int32) -> Void
    /// The link's round trip and jitter, µs (for the lease's adaptive age limit).
    typealias LinkRTTLookup = @Sendable () -> (rttUS: UInt64, jitterUS: UInt64)?
    /// A display's current mode (default: CoreGraphics, `cgDisplayMode`). Any thread.
    typealias DisplayModeLookup = @Sendable (_ display: CGDirectDisplayID) -> DisplayMode?

    /// Where a remote mic session's packets go, numbered from `seq` on (the engine queue).
    public typealias RemoteMicSink = @Sendable (_ sessionID: UInt32, _ seq: UInt32, _ packets: [Data]) -> Void

    /// Whether a password field has the Mac's keyboard (default: `IsSecureEventInputEnabled`, any process's).
    typealias SecureInputLookup = @Sendable () -> Bool

    /// A display's mode: its pixels and its points (a HiDPI mode and its 1× twin differ in points alone).
    struct DisplayMode: Equatable, Sendable {
        var pixelWidth: Int
        var pixelHeight: Int
        var width: Int
        var height: Int
    }

    /// What the capture shows, as far as telling a capture-scale change from a switch goes: the shared window, the
    /// physical and virtual displays (`captureTargetChanged`), and the mode of the display shown (the virtual one, else
    /// the physical one), read when it is asked for. Equal before and after a rebuild, and at the scale request that
    /// brought it: the same screen.
    struct CaptureSource: Equatable, Sendable {
        var windowID: UInt32 = 0
        var displayID: CGDirectDisplayID?
        var virtualDisplayID: CGDirectDisplayID?
        var mode: DisplayMode?
    }

    /// Why an in-session rebuild came, as `configure` tells it.
    enum RebuildReason: Equatable, Sendable, CustomStringConvertible {
        /// The capture scale this session asked for (`reconcileCaptureScale`: Compressed's, or back to native).
        case sessionCaptureScale
        /// A Viewer's Scale Down re-fit (a RESIZE at scale).
        case viewerScaleDown
        /// The Host's auto-scale rung, halving the capture or bringing it back to exactly the size it halved.
        case autoScaleRung
        /// Anything else: a display, window, mode or virtual-display change, a request that lapsed or found the
        /// capture showing something else by the rebuild, an unexplained rebuild.
        case other

        var description: String {
            switch self {
            case .sessionCaptureScale: "this session's capture scale"
            case .viewerScaleDown: "the Viewer's Scale Down"
            case .autoScaleRung: "the auto-scale rung"
            case .other: "another rebuild"
            }
        }
    }

    /// A capture-scale change asked for (`clock`), why, and what the capture showed as it was.
    struct ScaleRequest: Equatable, Sendable {
        var atUS: UInt64
        var reason: RebuildReason
        var source: CaptureSource
    }

    /// `DisplayModeLookup` by CoreGraphics (any thread: the Host reads the mode on its engine queue too).
    static let cgDisplayMode: DisplayModeLookup = { display in
        guard let mode = CGDisplayCopyDisplayMode(display) else { return nil }
        return DisplayMode(pixelWidth: mode.pixelWidth, pixelHeight: mode.pixelHeight, width: mode.width,
                           height: mode.height)
    }

    /// `WindowOwnerLookup` by the window server.
    public static let cgWindowOwner: WindowOwnerLookup = { windowID in
        guard windowID != 0,
              let list = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(windowID)) as? [[String: Any]],
              let info = list.first,
              let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value else { return nil }
        return (pid, info[kCGWindowOwnerName as String] as? String ?? "")
    }

    private let encodeQueue: DispatchQueue
    private let options: Options
    private let makeAudioSource: AudioSourceMaker?
    private let windowOwner: WindowOwnerLookup
    private let captureIsReduced: CaptureReductionLookup?
    private let displayMode: DisplayModeLookup
    private let isSecureInput: SecureInputLookup
    private let clock: @Sendable () -> UInt64
    /// `HostEngine`'s arrival stamps are on `clock` (`arrival(_:)`).
    private let arrivalsOnClock: Bool
    /// The default `clock` (`ContinuousMonotonicClock`, which counts while the Mac sleeps): the engine's arrival
    /// stamps are on the uptime clock and are carried onto it (`arrival(_:)`).
    private let arrivalsFromUptime: Bool
    private static let log = Logger(subsystem: "darko.engine", category: "host")

    // MARK: Shared state (any thread, under the lock)

    private struct Shared {
        /// Bumped at every session start and end (main): work queued for an older session is dropped.
        var connection: UInt64 = 0
        var stream: (any DarkoStreamTransport)?
        var peer = DarkoPeer()
        var isPeerViewOnly: (@Sendable (DarkoPeer) -> Bool)?
        var screenLocked = false
        var onAgentControl: (@Sendable (DarkoAgentAction) -> Void)?
        var onHumanText: (@Sendable (String, Bool) -> Bool)?
        /// Every explicit window or display pick, in control-stream order.
        var shareSelection: UInt64 = 0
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
        /// Moves at every screen lock change and connection change (main; never reset): a menu tree or press answer
        /// begun in an older epoch never goes, and one already on its way is dropped right before its write.
        var menuEpoch: UInt64 = 0
        var inputDrops: [HostInputDropReason: Int] = [:]
        /// Presses refused `late` because their lease stamp was not fresh by the Host's gate.
        var menuLate = 0
        /// `inputDrops` and `menuLate` at the last `inputDropFields`, and the immediate drop line's rate limit.
        var inputDropsReported: [HostInputDropReason: Int] = [:]
        var menuLateReported = 0
        var dropLineLimiter = InputDropLineLimiter()
        var requestScaleChange: (@MainActor @Sendable (Int?) -> Void)?
        /// The Host's `injectSyntheticRelease`, as the live engine's `configure` gave it.
        var injectRelease: SyntheticReleaseInjector?
        var onLog: (@Sendable (String) -> Void)?
        /// The remote mic session on, as its sound needs it.
        var remoteMic: RemoteMicLive?

        mutating func resetConnection() {
            remoteMic = nil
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
    private struct RemoteMicLive {
        var connection: UInt64
        var sessionID: UInt32
        var sink: RemoteMicSink
        /// When its sound last came (`clock`), or it began.
        var heardUS: UInt64
        /// Maximum quiet gap before the session expires permanently.
        var leaseUS: UInt64
    }
    private let shared = OSAllocatedUnfairLock(uncheckedState: Shared())

    // MARK: Input lease (any thread, under its own lock)

    /// The engine queue (input, resync, echoes, invalidation), the lease queue (the heartbeat) and main (a menu press's
    /// stamp) all use the gate itself, so a check off the engine queue is never against a stale copy.
    private struct LeaseState {
        /// Taken out while it is changed (`take()`, put back before the lock goes), so its token history is never copied.
        var gate: HostInputLeaseGate?
        /// The connection the gate belongs to.
        var connection: UInt64 = 0
        /// The control stream's own send (the QUIC transport's, any thread), for the lease queue's heartbeat.
        var sendControl: (@Sendable (Data) -> Void)?
        /// The engine queue saw the live engine past its HELLO (each engine's `EXT_HELLO` answer): the lease queue may
        /// send. Off from each engine's `configure`.
        var engineReady = false
        var suspended = false
        var linkRTT: LinkRTTLookup?
        /// A resync was accepted and no input has been admitted since: the next one's token age is logged.
        var logsFirstAdmission = false
        /// A watchdog look handed to the engine queue and not yet run there.
        var watchdogQueuedAtUS: UInt64?
        /// The Viewer let something go during that look and was refused: it won't say so again.
        var releaseRefusedMeanwhile = false
        /// Clicks and keys let through: a paste that took a while goes only where the person was when they asked.
        var presses: UInt64 = 0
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
    private let leaseQueue = DispatchQueue(label: "darko.engine.host.lease", qos: .userInteractive)

    // MARK: Engine queue

    private weak var engine: HostEngine?
    private var engineConnection: UInt64 = 0
    private var baseRateLimit: RateLimit = .auto
    private var stateTimer: (any DispatchSourceTimer)?
    private var pendingState: (state: FidelityState, sinceNS: UInt64)?
    /// The heartbeat's timer (made and cancelled here; it fires on `leaseQueue`).
    private var leaseTimer: (any DispatchSourceTimer)?

    // MARK: Main actor

    private struct CaptureTarget: Equatable {
        var windowID: UInt32 = 0
        var sharedDisplayID: CGDirectDisplayID?
        var virtualDisplayID: CGDirectDisplayID?
        var awaitingWindowSelection = false
    }

    private struct PendingMenuInvoke {
        var id: UInt64
        var invoke: DarkoMenuBarInvoke
        var connection: UInt64
        var epoch: UInt64
    }

    private var screenLocked: Bool { shared.withLockUnchecked { $0.screenLocked } }
    private var target = CaptureTarget()
    private var peer: DarkoPeer { shared.withLockUnchecked { $0.peer } }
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
    /// The sound's epoch: its last `AUDIO_FORMAT`'s.
    private var epoch: UInt16 = 0
    private var lastLockState: DarkoLockState?
    private var lockPoll: Task<Void, Never>?
    /// Unlock attempts under way, by serial: cancelled when their session ends or is replaced.
    private var unlockTasks: [UInt64: Task<Void, Never>] = [:]
    private var unlockSerial: UInt64 = 0
    /// The lock epoch without an `unlockService` (bumped at each lock).
    private var fallbackLockEpoch: UInt16 = 0
    private var windowAaCaps: DarkoWindowAaCaps?
    private var lastWindowAaCapsSent: DarkoWindowAaCaps?
    /// The version and app of the last `ok` tree sent this connection, and the menu epoch it went in: a press for
    /// another, or for one shown before the Mac last locked or unlocked, is `changed`.
    private var menuShown: (version: UInt32, appPID: Int32, epoch: UInt64)?
    /// Presses handed to `onMenuBarInvoke` and not yet answered, by token: what `canCommitMenuInvoke` rechecks.
    private var pendingMenuInvokes: [UInt16: PendingMenuInvoke] = [:]
    private var menuInvokeSerial: UInt64 = 0
    private var agentStatus: DarkoAgentStatus?
    private var lastAgentStatusSent: DarkoAgentStatus?
    /// The `APP_LAUNCH` under way: a newer one, the lock and the session's end cancel it.
    private var appLaunchTask: Task<Void, Never>?
    private var appLaunchSerial: UInt64 = 0
    private var lastSecureInputSent: Bool?
    private var secureInputPoll: Task<Void, Never>?
    private struct IncomingFile {
        let offer: DarkoFileOffer
        let key = UUID()
        let connection: UInt64
        var queued: UInt64 = 0
        var written: UInt64 = 0
    }

    public static var receivedFilesFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("DarkoDrop", isDirectory: true)
    }

    private let fileDropStore: HostFileDropStore
    @MainActor private var incomingFile: IncomingFile?
    @MainActor private var savedFiles: [UInt32: (url: URL, kind: DarkoFileOffer.Kind)] = [:]
    /// Sent again after each `EXT_HELLO`: one sent while an engine is being rebuilt goes nowhere, and the Viewer waits
    /// for it.
    @MainActor private var lastFileState: DarkoFileState?

    /// The item offered to the Viewer (Get from Mac), and how much of it has gone.
    private struct OutgoingFile {
        let id: UInt32
        let key: UUID
        let connection: UInt64
        let changeCount: Int
        let size: UInt64
        var sending = false
        /// A read (or the last look at the file) is under way.
        var reading = false
        var sent: UInt64 = 0
        var acknowledged: UInt64 = 0
    }

    private let fileFetchSource = HostFileFetchSource()
    @MainActor private var outgoingFile: OutgoingFile?
    @MainActor private var outgoingFileID: UInt32 = 0
    @MainActor private var outgoingFileExpiry: Task<Void, Never>?
    /// The newest request whose item is still being opened.
    @MainActor private var openingFile: UUID?
    /// As `lastFileState`.
    @MainActor private var lastFileCopied: DarkoFileCopied?
    @MainActor private var lastFileGetState: DarkoFileGetState?

    /// The remote mic: the session on, what the Host app last said of the Mac's side, and what the Viewer was told.
    private var remoteMic: DarkoRemoteMicStart?
    private var remoteMicWatch: Task<Void, Never>?
    private var remoteMicCaps: DarkoRemoteMicCaps?
    private var lastRemoteMicCapsSent: DarkoRemoteMicCaps?
    /// A `CURTAIN_STATE` went since the last `EXT_HELLO` (from `onFeaturesNegotiated`, say).
    private var curtainSentSinceHello = false

    /// The `AUDIO_STATE` last sent to the Viewer.
    @MainActor public private(set) var audioState: DarkoAudioState?
    /// The curtain's state as the Host app last reported it (`sendCurtainState`, `onCurtainSet`; nil: never). Kept
    /// across sessions: it outlives them.
    @MainActor private(set) var curtainState: DarkoCurtainState?
    @MainActor private(set) lazy var pipeline = makePipeline()
    /// All Screens' capture rounds.
    @MainActor public let thumbnailer: OverviewThumbnailer

    // MARK: Hooks (main actor)

    /// The Host's Auto-Unlock (nil: `LOCK_STATE` still says locked or not, but never `canUnlock`, and every
    /// `UNLOCK_REQUEST` is `unavailable`). Set once at launch (`DarkoHostExtension.hostDidLaunch`).
    @MainActor public var unlockService: HostUnlockService? { didSet { publishLockState() } }

    /// After each `EXT_HELLO` answer: the features in force this connection and its peer, before the session sends the
    /// curtain's state. The Host app's curtain may call `sendCurtainState` here with a fresh one.
    @MainActor public var onFeaturesNegotiated: (@MainActor (DarkoFeatures, DarkoPeer) -> Void)?

    /// Live View Only verdict for the active peer. Glass Act holds per-key View Only approvals in `AgentAccess`, which
    /// can also change mid-session (`setViewerViewOnly`), so the Host app wires this to
    /// `agentAccess.admit(agentInput: false) != nil`. Asked on receipt, before `AXPress` (`canCommitMenuInvoke`), and
    /// before unsolicited top-level pushes (`pushMenuBarTop`).
    @MainActor public var isPeerViewOnly: (@Sendable (DarkoPeer) -> Bool)? {
        get { shared.withLockUnchecked { $0.isPeerViewOnly } }
        set {
            shared.withLockUnchecked { $0.isPeerViewOnly = newValue }
            refreshInputViewOnly()
        }
    }

    /// The Host app's resizer (`SillWindowResize`): one `WINDOW_AA_SET` for the shared window in, the window's state
    /// after it out (`WINDOW_AA_STATE`, sent as returned, with the request's `seq`). Nil: every request is `refused`. A
    /// request for a window that isn't the one shared is `notShared` without asking.
    @MainActor public var onWindowAaSet: (@MainActor (DarkoWindowAaSet) async -> DarkoWindowAaState)?

    /// The Host app's menu mirror (`SillMenuMirror`): one `MENUBAR_REQUEST` in (the top level, which subscribes or
    /// unsubscribes, or one menu's items), the `MENUBAR_TREE` that answers it out, its token set to the request's
    /// (`DarkoMenuBarTree.fitting` keeps it within 60 KiB). Nil: every request is `notOffered`. Asked only once the
    /// session's own refusals passed (feature, peer, lock), so before any accessibility call. If the Mac locks or
    /// unlocks while it works, its tree never goes: a status-only answer does (`locked`, or `changed` once unlocked
    /// again).
    @MainActor public var onMenuBarRequest: (@MainActor (DarkoMenuBarRequest) async -> DarkoMenuBarTree)?

    /// The Host app's press: one `MENUBAR_INVOKE` in, its `MENUBAR_RESULT` out, with the invoke's token and version.
    /// Nil: every press is `notOffered`. Asked only once the session's own refusals passed (feature, peer, lock, the
    /// lease stamp's freshness, and the version and app of the last tree shown). Immediately before it presses
    /// (`AXPress`, after its own walk to the item), it calls `canCommitMenuInvoke(_:)` and presses only on nil,
    /// answering that outcome otherwise. If the Mac locks or unlocks while it works, its note never goes: a press it
    /// made is still answered as made, any other answer becomes `locked` (or `changed`).
    @MainActor public var onMenuBarInvoke: (@MainActor (DarkoMenuBarInvoke) async -> DarkoMenuBarResult)?

    /// The Host app's curtain (`HostCurtain`, over SillPrivacyCurtain's `CurtainPolicy`): one `CURTAIN_SET` and the
    /// session's peer in (a view-only key or an agent may not curtain: `CurtainPolicy.State.set(peerAllowed:)`), and
    /// out either the `CURTAIN_STATE` that answers it at once (sent with the request's `seq`, and kept as
    /// `curtainState`) or nil when the answer follows through `sendCurtainState` (once the capture exclusion is
    /// confirmed, say). Return it or send it, not both. Nil, or the feature not in force: every request is answered
    /// `disabledOnHost`, inactive.
    @MainActor public var onCurtainSet: (@MainActor (DarkoCurtainSet, DarkoPeer) -> DarkoCurtainState?)?

    /// The Host app's agent switch: one `AGENT_CONTROL` from a person who may control the Mac (a view-only key or an
    /// agent is refused before it). It reports what came of it through `sendAgentStatus`.
    @MainActor public var onAgentControl: (@Sendable (DarkoAgentAction) -> Void)? {
        get { shared.withLockUnchecked { $0.onAgentControl } }
        set { shared.withLockUnchecked { $0.onAgentControl = newValue } }
    }

    /// The Mac's installed apps, for `APP_LIST` (nil: they couldn't be read). Asked only once the session's own
    /// refusals passed (feature, peer, lock).
    @MainActor public var onAppListRequest: (@MainActor () async -> [DarkoAppEntry]?)?

    /// The Host app's launcher: one `APP_LAUNCH` in, its result out (sent with the launch's token), after the
    /// session's own refusals. Check the second argument before sharing its window: a later selection takes over.
    @MainActor public var onAppLaunch: (@MainActor (DarkoAppLaunch, @MainActor () -> Bool) async -> DarkoAppLaunchResult)?

    /// Types composed text, then Return if asked (`HostControls.postHumanText`), on the engine queue, between two
    /// inputs. False: nothing typed (no Accessibility). Asked only once every refusal of `HUMAN_TEXT_SEND` passed. Set
    /// at launch.
    @MainActor public var onHumanText: (@Sendable (_ text: String, _ pressReturn: Bool) -> Bool)? {
        get { shared.withLockUnchecked { $0.onHumanText } }
        set { shared.withLockUnchecked { $0.onHumanText = newValue } }
    }

    /// The Host app's microphone: one start in, once the session's own refusals passed (feature, peer, lock, codec);
    /// `active` when the Mac's apps hear it from now on, or why not, and a note for the person.
    @MainActor public var onRemoteMicStart: (@MainActor (DarkoRemoteMicStart)
                                                 -> (status: DarkoRemoteMicStatus, note: String))?
    /// That session's sound. Set at launch.
    @MainActor public var onRemoteMicAudio: RemoteMicSink?
    /// That session is over, whoever ended it: silence, and the Mac's own microphone again, before this returns.
    @MainActor public var onRemoteMicStop: (@MainActor () -> Void)?

    @MainActor public var onFileAction: (@MainActor (DarkoFilePasteboardContent, DarkoFileAction.Action)
                                                    -> DarkoFileActionResult.Status)?

    /// What is copied on this Mac, read only when the Viewer asks (Get from Mac), and the clipboard's change count.
    @MainActor public var copiedItem: (@MainActor () -> DarkoCopiedItem)?
    @MainActor public var copiedChangeCount: (@MainActor () -> Int)?

    /// Clears incomplete files left by a previous Host process.
    public func recoverFileDropAtLaunch() { fileDropStore.recoverAtLaunch() }

    // MARK: Init

    /// The Host app's session. `encodeQueue`: its engine queue. `captureIsReduced`: its `HostControls.captureIsReduced`.
    @MainActor
    public convenience init(encodeQueue: DispatchQueue, windowOwner: @escaping WindowOwnerLookup,
                            captureIsReduced: @escaping CaptureReductionLookup) {
        self.init(encodeQueue: encodeQueue, options: Options(), windowOwner: windowOwner,
                  captureIsReduced: captureIsReduced)
    }

    /// `captureIsReduced`: nil, the Host never scales the capture. `clock`: monotonic µs for the input lease (default
    /// `ContinuousMonotonicClock.nowUS`, which keeps counting while the Mac sleeps, so a token or a press from before a
    /// sleep is as old after it as it really is; Glass Act's `MonotonicClock` stops). `arrivalsOnClock`: an injected
    /// `clock` on the engine's own arrival clock (`HostEngine.onFilterInputAt`'s `arrivedUS`), so arrivals are judged
    /// as stamped; otherwise an injected clock judges each at the moment the engine queue gets to it (always on with
    /// the default clock).
    @MainActor
    init(encodeQueue: DispatchQueue, options: Options, makeAudioSource: AudioSourceMaker? = nil,
         windowOwner: @escaping WindowOwnerLookup = DarkoHostSession.cgWindowOwner,
         captureIsReduced: CaptureReductionLookup? = nil,
         clock: (@Sendable () -> UInt64)? = nil, arrivalsOnClock: Bool = false,
         overviewCapturer: any OverviewCapturing = ScreenCaptureOverviewCapturer(),
         screenRecordingAllowed: @escaping @MainActor () -> Bool = { CGPreflightScreenCaptureAccess() },
         displayMode: @escaping DisplayModeLookup = DarkoHostSession.cgDisplayMode,
         isSecureInput: @escaping SecureInputLookup = { IsSecureEventInputEnabled() },
         fileDropFolder: URL = DarkoHostSession.receivedFilesFolder) {
        fileDropStore = HostFileDropStore(folder: fileDropFolder)
        self.encodeQueue = encodeQueue
        self.options = options
        self.makeAudioSource = makeAudioSource
        self.windowOwner = windowOwner
        self.captureIsReduced = captureIsReduced
        self.displayMode = displayMode
        self.isSecureInput = isSecureInput
        self.clock = clock ?? { ContinuousMonotonicClock.nowUS }
        self.arrivalsOnClock = clock == nil || arrivalsOnClock
        arrivalsFromUptime = clock == nil
        thumbnailer = OverviewThumbnailer(capturer: overviewCapturer, screenRecordingAllowed: screenRecordingAllowed)
        thumbnailer.isLocked = { [weak self] in self?.screenLocked ?? false }
        thumbnailer.excludedDisplayIDs = { [weak self] in
            guard let self else { return [] }
            // Never Glass Act's virtual display, nor the Aa stage.
            return Set([self.target.virtualDisplayID, self.windowAaCaps?.stageDisplayID].compactMap(\.self))
        }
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
    var knobs: HostFidelityKnobs { shared.withLockUnchecked { $0.knobs } }
    /// The Viewer spoke darko-display's extension this session (`EXT_HELLO` or any valid sub-op).
    public var viewerSpeaksDarko: Bool { shared.withLockUnchecked { $0.viewerSpeaksDarko } }
    var viewerHello: DarkoExtHello? { shared.withLockUnchecked { $0.viewerHello } }
    /// The features in force: the Viewer's `EXT_HELLO` and `options.features` (none before its `EXT_HELLO`).
    var activeFeatures: DarkoFeatures { shared.withLockUnchecked { $0.activeFeatures } }
    /// The capture-scale request standing for the next rebuild, if any (`rebuildReason`).
    var scaleRequestStanding: ScaleRequest? { shared.withLockUnchecked { $0.scaleRequest } }
    /// The connection's packet path is relayed, so `options.relayedCeiling` caps Hybrid and Compressed.
    public var isRelayedPath: Bool { shared.withLockUnchecked { $0.relayed } }
    /// The last `FIDELITY_STATE` sent.
    public var lastSentFidelityState: FidelityState? { shared.withLockUnchecked { $0.lastFidelityState } }
    /// A halved or scaled capture is in force, this session's or one the Host reports (so the picture is not
    /// exact).
    var isCaptureScaled: Bool {
        shared.withLockUnchecked { $0.captureScaled || $0.rungHalved || $0.hostCaptureReduced }
    }
    /// INPUT the lease gate dropped, by reason (all sessions).
    var inputDropReasons: [HostInputDropReason: Int] { shared.withLockUnchecked { $0.inputDrops } }

    /// The Host's status line's input drops from this session since the last call
    /// (`HostSessionExtension.inputDropFields`; the Host's engine queue, once a line): INPUT the lease gate refused,
    /// by reason (`in_drop_<HostInputDropReason.rawValue>=N`), and menu presses refused `late`
    /// (`in_drop_menu_late`); only the non-zero ones, "" when none.
    public func inputDropFields() -> String {
        let (now, before, late, lateBefore) = shared.withLockUnchecked { s in
            defer {
                s.inputDropsReported = s.inputDrops
                s.menuLateReported = s.menuLate
            }
            return (s.inputDrops, s.inputDropsReported, s.menuLate, s.menuLateReported)
        }
        var fields = TelemetryFields()
        for reason in HostInputDropReason.allCases {
            fields.drop(reason.rawValue, now[reason] ?? 0, before[reason] ?? 0)
        }
        fields.drop("menu_late", late, lateBefore)
        return fields.text
    }

    /// The lease gate now (nil without the feature in force, and between sessions).
    public var inputLeaseStatus: HostInputLeaseGate? { leaseGate(for: shared.withLockUnchecked { $0.connection }) }

    /// Every line this session logs (also to os.Logger, subsystem "darko.engine"). Any thread. Never a password, nor
    /// its length.
    public var onLog: (@Sendable (String) -> Void)? {
        get { shared.withLockUnchecked { $0.onLog } }
        set { shared.withLockUnchecked { $0.onLog = newValue } }
    }

    private func say(_ line: String) {
        Self.log.info("\(line, privacy: .public)")
        onLog?(line)
    }

    /// The knobs for `set`, capped by `ceiling` on a relayed path in Hybrid and Compressed (each cap the stricter of
    /// the two). Strict Lossless is never capped: the person chose exact pixels over the relay's quota.
    static func knobs(for set: DarkoFidelitySet, relayed: Bool, ceiling: CompressedParams?) -> HostFidelityKnobs {
        var k = HostFidelityKnobs.knobs(for: set)
        guard relayed, let ceiling, set.mode != .strictLossless else { return k }
        if ceiling.maxVideoKbps > 0 { k.encoderCeilingKbps = min(k.encoderCeilingKbps ?? .max, ceiling.maxVideoKbps) }
        if ceiling.maxTileKbps > 0 { k.tileCapKbps = min(k.tileCapKbps ?? .max, ceiling.maxTileKbps) }
        return k
    }

    /// `message` to the Viewer through the engine of `connection` (any thread; the send runs on the engine queue).
    private func sendExtension(_ message: DarkoExtMessage, connection: UInt64) {
        encodeQueue.async { [weak self] in
            guard let self, self.engineConnection == connection, let engine = self.engine else { return }
            Self.send(message, engine: engine)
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

    // MARK: - Engine queue

    /// For each engine the Host builds, on the engine queue before its `start()`. `baseRateLimit`: the Host's own
    /// bandwidth setting (nil: the engine's `rateLimit` as the Host set it). `injectSyntheticRelease`: the Host's
    /// `HostControls.injectSyntheticRelease` (nil: through the engine's `onInput`). `requestScaleChange`: its
    /// `HostControls.setCaptureScale` (main actor; nil = native). The lease's heartbeat goes straight to `transport`'s
    /// control stream from its own queue.
    public func configure(engine: HostEngine, transport: QUICTransport, baseRateLimit: RateLimit? = nil,
                          injectSyntheticRelease: SyntheticReleaseInjector? = nil,
                          requestScaleChange: @escaping @MainActor @Sendable (Int?) -> Void) {
        let rtt: LinkRTTLookup = { [weak transport] in
            guard let r = transport?.transportRTT else { return nil }
            return (r.smoothedUS, r.smoothedUS > r.minUS ? r.smoothedUS - r.minUS : 0)
        }
        configure(engine: engine, darkoStream: transport, baseRateLimit: baseRateLimit, linkRTT: rtt,
                  sendControl: { [weak transport] data in transport?.sendControl(data) },
                  injectSyntheticRelease: injectSyntheticRelease, requestScaleChange: requestScaleChange)
    }

    /// `configure` with any darko stream (tests use a stand-in): nothing unless it is the live session's (its
    /// `sessionEnded` may have run since the Host queued this rebuild). `sendControl`: the engine's transport's
    /// `sendControl` (any thread), for the lease's heartbeat off the engine queue; nil: no heartbeat of its own.
    func configure(engine: HostEngine, darkoStream: any DarkoStreamTransport,
                   baseRateLimit: RateLimit? = nil, linkRTT: LinkRTTLookup? = nil,
                   sendControl: (@Sendable (Data) -> Void)? = nil,
                   injectSyntheticRelease: SyntheticReleaseInjector? = nil,
                   requestScaleChange: @escaping @MainActor @Sendable (Int?) -> Void) {
        dispatchPrecondition(condition: .onQueue(encodeQueue))
        let width = engine.grid.width, height = engine.grid.height
        let relayed = darkoStream.pathInfo.route == .relayed
        let configuredUS = clock()
        // What this engine's capture shows (its mode read now, on this queue, as the Host builds the engine).
        let sourceNow = captureSourceNow()
        let live = shared.withLockUnchecked {
            s -> (UInt64, HostFidelityKnobs, (width: Int, height: Int), (reason: RebuildReason, keeps: Bool))? in
            guard s.stream === darkoStream else { return nil }
            let old = (width: s.engineWidth, height: s.engineHeight)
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
            return (s.connection, s.knobs, old, (reason, keeps))
        }
        guard let (connection, knobs, old, rebuild) = live else { return }
        shared.withLockUnchecked { $0.injectRelease = injectSyntheticRelease }
        if engineConnection != connection {
            pendingState = nil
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
            // A rebuilt engine starts unpaused. A Viewer still paused will repeat its hint after the new HELLO.
            l.suspended = false
            l.sendControl = sendControl
            l.linkRTT = linkRTT
        }
        self.engine = engine
        engineConnection = connection
        self.baseRateLimit = baseRateLimit ?? engine.rateLimit
        engine.extraHelloCaps |= DarkoWire.capsBit
        // Neither a lease's echo nor the microphone's sound changes what an INPUT behind it does (the gate takes an
        // echo late: `HostInputLeaseGate.noteEcho` never moves back), and both come many times a second.
        engine.inputExtensionOrder = InputExtensionOrder(qualifier: DarkoInputStamp.sub,
                                                         unordered: [DarkoInputLeaseAck.sub, DarkoRemoteMicAudio.sub])
        engine.onDarkoExtensionAt = { [weak self, weak engine] sub, body, arrivedUS in
            guard let self, let engine else { return }
            self.received(sub: sub, body: body, arrivedUS: arrivedUS, engine: engine)
        }
        engine.onFilterInputAt = { [weak self, weak engine] kind, x, y, a, b, arrivedUS in
            guard let self else { return true }
            return self.filterInput(kind: kind, x: x, y: y, a: a, b: b, arrivedUS: arrivedUS, engine: engine)
        }
        let windowSelect = engine.onWindowSelect
        engine.onWindowSelect = { [weak self] id in
            if id != 0 { self?.noteShareSelection(connection) }
            windowSelect?(id)
        }
        let displaySelect = engine.onDisplaySelect
        engine.onDisplaySelect = { [weak self] id, place, x, y in
            if id != 0 { self?.noteShareSelection(connection) }
            displaySelect?(id, place, x, y)
        }
        let windowControl = engine.onWindowControl
        engine.onWindowControl = { [weak self] action, width, height in
            if action == WindowAction.endSession { self?.noteShareSelection(connection) }
            windowControl?(action, width, height)
        }
        let pauseCapture = engine.onPausedChanged
        engine.onPausedChanged = { [weak self, weak engine] paused in
            self?.viewerPausedContent(paused, engine: engine)
            pauseCapture?(paused)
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
        if captureIsReduced != nil { onMain { $0.refreshHostCaptureReduced() } }
    }

    /// The Host's own bandwidth setting changed in session (Options › Bandwidth). Any thread; the work runs on the
    /// engine queue. The Host sets the live engine's `rateLimit` to its new setting itself, which drops Compressed's
    /// tile cap: this puts back the stricter of the two, and keeps the new base for the knobs applied after. Call it
    /// once the Host's own engine update is queued, so it lands after.
    public func baseRateLimitChanged(_ base: RateLimit) {
        encodeQueue.async { [weak self] in
            guard let self else { return }
            self.baseRateLimit = base
            guard let engine = self.engine else { return }
            let tileCapKbps = self.shared.withLockUnchecked { $0.knobs.tileCapKbps }
            engine.rateLimit = Self.rateLimit(base: base, tileCapKbps: tileCapKbps)
        }
    }

    /// `base` combined with a tile cap: the stricter of the two (kbit/s → bytes/s).
    static func rateLimit(base: RateLimit, tileCapKbps: UInt32?) -> RateLimit {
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

    /// One `DARKO_EXT` from the Viewer, which arrived at `arrivedUS` (`HostEngine.onDarkoExtensionAt`). Engine queue;
    /// an `INPUT_STAMP` maybe the Host's input queue.
    private func received(sub: UInt8, body: [UInt8], arrivedUS: UInt64, engine: HostEngine) {
        guard let message = DarkoExtMessage.decode(sub: sub, payload: body[...]) else {
            if sub == DarkoFileChunk.sub {
                let connection = shared.withLockUnchecked { $0.connection }
                onMain { host in
                    if host.incomingFile?.connection == connection { host.endFileDrop(.failed) }
                }
                return
            }
            let isUnlock = sub == DarkoUnlockRequest.sub
            // An UNLOCK_REQUEST's length would tell the password's: never logged.
            say(isUnlock ? "darko: malformed UNLOCK_REQUEST dropped"
                         : "darko: malformed DARKO_EXT sub \(sub) (\(body.count) B) dropped")
            return
        }
        let connection = shared.withLockUnchecked { $0.connection }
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
        case .agentControl(let control):
            agentControlReceived(control, connection: engineConnection)
        case .appListRequest(let request):
            onMain { $0.appListRequested(request, connection: connection) }
        case .appLaunch(let launch):
            guard connection == engineConnection else { return }
            let selection = shared.withLockUnchecked { $0.shareSelection }
            onMain { $0.appLaunchRequested(launch, connection: connection, selection: selection) }
        case .humanTextSend(let send):
            humanTextReceived(send, connection: engineConnection, receivedUS: arrival(arrivedUS), engine: engine)
        case .remoteMicStart(let start):
            let receivedUS = arrival(arrivedUS)
            onMain { $0.remoteMicStartRequested(start, connection: connection, receivedUS: receivedUS) }
        case .remoteMicAudio(let audio):
            remoteMicHeard(audio, atUS: arrival(arrivedUS), connection: connection)
        case .remoteMicStop(let stop):
            // Nothing behind it on this ordered stream is heard, however long main takes.
            shared.withLockUnchecked { s in if s.remoteMic?.sessionID == stop.sessionID { s.remoteMic = nil } }
            onMain { $0.remoteMicStopRequested(stop, connection: connection) }
        case .fileOffer(let offer):
            let receivedUS = arrival(arrivedUS)
            onMain { $0.fileOffered(offer, connection: connection, receivedUS: receivedUS) }
        case .fileChunk(let chunk):
            onMain { $0.fileChunkArrived(chunk, connection: connection) }
        case .fileCancel(let cancel):
            onMain { host in
                guard host.incomingFile?.connection == connection, host.incomingFile?.offer.id == cancel.id
                else { return }
                host.endFileDrop(.cancelled)
            }
        case .fileAction(let action):
            let receivedUS = arrival(arrivedUS)
            let presses = leaseLock.withLockUnchecked { $0.presses }
            onMain { $0.fileActionRequested(action, connection: connection, receivedUS: receivedUS, presses: presses) }
        case .fileCopiedRequest(let request):
            let receivedUS = arrival(arrivedUS)
            onMain { $0.copiedFileRequested(request, connection: connection, receivedUS: receivedUS) }
        case .fileGet(let get):
            let receivedUS = arrival(arrivedUS)
            onMain { $0.fileGetRequested(get, connection: connection, receivedUS: receivedUS) }
        case .fileGetAck(let ack):
            onMain { $0.fileGetAcknowledged(ack, connection: connection) }
        case .fileGetCancel(let cancel):
            onMain { host in
                guard host.outgoingFile?.connection == connection, host.outgoingFile?.id == cancel.id else { return }
                host.endFileFetch(nil)
            }
        case .fidelityState, .audioState, .lockState, .unlockResult, .overviewState, .windowAaState, .windowAaCaps,
             .inputLease, .inputResyncAck, .menuBarTree, .menuBarResult, .curtainState, .agentStatus, .appList,
             .appLaunchResult, .humanTextResult, .secureInputState, .remoteMicCaps, .remoteMicState,
             .fileState, .fileActionResult, .fileCopied, .fileGetState, .unknown:
            break   // Host → Viewer messages, or a newer Viewer's
        }
    }

    private func noteShareSelection(_ connection: UInt64) {
        shared.withLockUnchecked { s in
            if s.connection == connection { s.shareSelection &+= 1 }
        }
    }

    /// These two actions must finish in their control-stream turn, before a following input in the same read.
    /// Their checks use the live session state and never need to wait for the main thread.
    private func agentControlReceived(_ control: DarkoAgentControl, connection: UInt64) {
        let (peer, viewOnly, handler) = shared.withLockUnchecked { s in
            (s.peer, s.isPeerViewOnly, s.connection == connection && s.activeFeatures.contains(.agentControl)
                ? s.onAgentControl : nil)
        }
        if let handler, !peer.isAgent, !peer.isViewOnly, viewOnly?(peer) != true {
            say("darko: agent \(control.action) from the viewer")
            handler(control.action)
        }
        onMain {
            guard $0.liveConnection(with: .agentControl) == connection else { return }
            $0.lastAgentStatusSent = nil
            $0.publishAgentStatus()
        }
    }

    private func humanTextReceived(_ send: DarkoHumanTextSend, connection: UInt64, receivedUS: UInt64,
                                   engine: HostEngine) {
        let (features, peer, viewOnly, locked, handler) = shared.withLockUnchecked { s in
            (s.activeFeatures, s.peer, s.isPeerViewOnly, s.screenLocked, s.connection == connection ? s.onHumanText : nil)
        }
        let status: DarkoHumanTextStatus
        if !features.contains(.humanText) || handler == nil {
            status = .notOffered
        } else if peer.isAgent || peer.isViewOnly || viewOnly?(peer) == true {
            status = .notAllowed
        } else if locked {
            status = .locked
        } else if !send.isTypable {
            status = .invalidText
        } else if features.contains(.inputLease), !leaseLock.withLockUnchecked({ l in
            guard l.connection == connection, l.watchdogQueuedAtUS == nil, let gate = l.gate else { return false }
            return gate.isLeaseFresh(generation: send.leaseGeneration, token: send.leaseToken, nowUS: receivedUS)
                && gate.isLeaseLive(generation: send.leaseGeneration, nowUS: clock())
        }) {
            say("darko: composed text refused: its input lease is stale")
            status = .late
        } else if isSecureInput() {
            status = .secureField
        } else if handler?(send.text, send.pressReturn) == true {
            status = .ok
        } else {
            status = AXIsProcessTrusted() ? .failed : .noAccessibility
        }
        Self.send(.humanTextResult(DarkoHumanTextResult(seq: send.seq, status: status)), engine: engine)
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
        Self.send(.extHello(DarkoExtHello(features: options.features, codecs: [DarkoWire.Codec.aacELD])), engine: engine)
        if active.contains(.inputLease) {
            let ready = Self.isPastHello(engine), nowUS = clock(), leaseConnection = engineConnection
            let heartbeatMs = options.inputLeaseHeartbeatMs
            let created = leaseLock.withLockUnchecked { l -> Bool in
                let created = l.gate == nil
                var gate = l.gate.take() ?? HostInputLeaseGate(heartbeatMs: heartbeatMs)
                defer { l.gate = gate }
                if created {
                    l.connection = leaseConnection
                    l.logsFirstAdmission = false
                }
                l.engineReady = ready
                if ready, !l.suspended { Self.issueAndSend(&gate, linkRTT: l.linkRTT, nowUS: nowUS, engine: engine) }
                return created
            }
            if created { say("darko: input lease on (\(heartbeatMs) ms heartbeat)") }
            startLeaseTimer()
        } else {
            stopInputLease(releasing: true)
        }
        onMain { $0.viewerSaidHello(connection: connection) }
    }

    /// `FIDELITY_SET` (engine queue): the knobs at once, the state at once, the capture scale on main. Compressed
    /// always caps (`CompressedParams.filled`), whatever the Viewer sent.
    private func applyFidelity(_ request: DarkoFidelitySet, engine: HostEngine) {
        let set = request.mode == .compressed
            ? DarkoFidelitySet(mode: .compressed, params: request.params.filled)
            : DarkoFidelitySet(mode: request.mode)
        let ceiling = options.relayedCeiling
        let (connection, knobs) = shared.withLockUnchecked { s -> (UInt64, HostFidelityKnobs) in
            s.viewerSpeaksDarko = true
            s.fidelity = set
            s.knobs = Self.knobs(for: set, relayed: s.relayed, ceiling: ceiling)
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
        onMain { $0.reconcileCaptureScale(knobs, connection: connection) }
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
        onMain { $0.reconcileCaptureScale(knobs, connection: connection) }
    }

    /// The mode's knobs onto `engine` (engine queue). `lossyFirstPaintEnabled` goes first: `videoSuppressed`'s
    /// setter dissolves a live region at once, and nothing may paint lossy after it.
    private func apply(_ knobs: HostFidelityKnobs, to engine: HostEngine) {
        engine.lossyFirstPaintEnabled = knobs.lossyFirstPaintEnabled
        if engine.videoSuppressed != knobs.videoSuppressed { engine.videoSuppressed = knobs.videoSuppressed }
        engine.overlayHandoff = knobs.overlayHandoff
        engine.regionQuietFloorTicks = knobs.holdVideo ? options.holdVideoQuietFloorTicks : nil
        // Compressed's capture scale is the motion scale's ceiling: the region's HEVC coded at that share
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
        engine.videoBitrateCeiling = knobs.encoderCeilingKbps.map { Int($0) * 1000 }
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
            return true
        }
        if send { Self.send(.fidelityState(state), engine: engine) }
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

    private func endOnEncodeQueue() {
        stateTimer?.cancel()
        stateTimer = nil
        pendingState = nil
        stopInputLease(releasing: true)
        leaseLock.withLockUnchecked { l in
            l.engineReady = false
            l.sendControl = nil
            l.linkRTT = nil
        }
        engine = nil
    }

    /// `REMOTE_MIC_AUDIO` (engine queue), which arrived `atUS`: on to the Host app without a stop at main. Dropped
    /// without `.remoteMic` and `.inputLease` in force, without a fresh lease stamp, or without a matching live session.
    /// Expiration is checked atomically before accepting the packet so a late packet can never silently revive a
    /// session whose lease already elapsed before the watchdog polled.
    private func remoteMicHeard(_ audio: DarkoRemoteMicAudio, atUS: UInt64, connection: UInt64) {
        guard shared.withLockUnchecked({ $0.activeFeatures.contains([.remoteMic, .inputLease]) }),
              leaseGate(for: connection)?.isLeaseFresh(generation: audio.leaseGeneration, token: audio.leaseToken,
                                                       nowUS: atUS) == true else { return }
        enum Action { case deliver(RemoteMicSink), expired, ignore }
        let action = shared.withLockUnchecked { s -> Action in
            guard var live = s.remoteMic, live.connection == connection, live.sessionID == audio.sessionID else {
                return .ignore
            }
            if atUS > live.heardUS, atUS - live.heardUS > live.leaseUS {
                s.remoteMic = nil
                return .expired
            }
            live.heardUS = max(live.heardUS, atUS)
            s.remoteMic = live
            return .deliver(live.sink)
        }
        switch action {
        case .deliver(let sink):
            sink(audio.sessionID, audio.seq, audio.packets.map { Data($0) })
        case .expired:
            let sessionID = audio.sessionID
            onMain { $0.expireRemoteMicIfCurrent(connection: connection, sessionID: sessionID) }
        case .ignore:
            break
        }
    }

    // MARK: - Input freshness lease (engine queue; the heartbeat on the lease queue)

    /// `HostEngine.onFilterInputAt` (engine queue, or the Host's input queue): agent input passes untouched; without
    /// the lease, everything passes; with it, the gate decides at the input's arrival (`arrival(_:)`), and a drop
    /// injects the releases it hands back, synchronously, before returning false.
    private func filterInput(kind: UInt8, x: Int32, y: Int32, a: Int32, b: Int32, arrivedUS: UInt64,
                             engine: HostEngine?) -> Bool {
        guard kind & DarkoInputKind.agentFlag == 0 else { return true }
        let nowUS = arrival(arrivedUS), clockUS = clock()
        var recheckViewOnly = false
        let isButton = InputDropLine.isButton(kind)
        let verdict = leaseLock.withLockUnchecked { l -> (decision: HostInputDecision, note: String?,
                                                          click: HostInputLeaseGate?)? in
            guard var gate = l.gate.take() else { return nil }
            defer { l.gate = gate }
            if !l.viewOnlyRefreshQueued,
               l.viewOnlyCheckedUS.map({ clockUS < $0 || clockUS - $0 >= Self.viewOnlyRecheckUS }) ?? true {
                l.viewOnlyRefreshQueued = true
                recheckViewOnly = true
            }
            // The gate as a click found it, before the click's stamp is used up (for its line, should it drop).
            let click = isButton ? gate : nil
            // A View Only peer's INPUT never reaches the gate's tracking (no held button or key, however many).
            if l.inputViewOnly { return (gate.refuseViewOnly(), nil, click) }
            // Once the held-input watchdog has seen this generation overdue, no late fast-path input may
            // refresh the echo timestamp and cancel the queued expiry.
            if l.watchdogQueuedAtUS != nil {
                if DarkoInputKind.isRelease(kind) || DarkoInputKind.base(kind) == DarkoInputKind.phasedScroll {
                    l.releaseRefusedMeanwhile = true
                }
                return (.drop(.expired, syntheticReleases: []), nil, click)
            }
            let decision = gate.evaluateInput(kind: kind, x: Int(x), y: Int(y), a: Int(a), b: Int(b), nowUS: nowUS)
            if decision == .allow, kind == DarkoInputKind.buttonDown || kind == DarkoInputKind.keyDown {
                l.presses &+= 1
            }
            guard decision == .allow, l.logsFirstAdmission else { return (decision, nil, click) }
            l.logsFirstAdmission = false
            return (decision, "darko: first input after resync admitted (token "
                + "\(gate.diagnostics.lastAdmittedTokenAgeUS / 1000) ms old, limit \(gate.admissionLimitMs) ms)", click)
        }
        if recheckViewOnly { onMain { $0.refreshInputViewOnly() } }
        guard let verdict else { return true }
        switch verdict.decision {
        case .allow:
            if let note = verdict.note { say(note) }
            return true
        case let .drop(reason, releases):
            let suppressed = shared.withLockUnchecked { s -> Int? in
                s.inputDrops[reason, default: 0] += 1
                return verdict.click == nil ? nil : s.dropLineLimiter.admit(nowUS: clockUS)
            }
            inject(releases, engine: engine)
            // A click's down or up: its line now, at most a few a second.
            if let suppressed, let click = verdict.click {
                say("darko: input_drop side=host " + InputDropLine.fields(
                    kind: kind, button: HostInputLeaseGate.button(Int(b)), reason: reason.rawValue,
                    detail: Self.dropDetail(click, nowUS: nowUS), suppressed: suppressed))
            }
            return false
        }
    }

    /// What `gate` knew of the click behind its staged stamp: `gen=5 stamp_gen=5 token=1234 token_age_ms=812
    /// limit_ms=600` (`stamp=none` without one; no age for a token this generation doesn't remember), and
    /// `awaiting_resync=1` while the generation waits for its resync.
    private static func dropDetail(_ gate: HostInputLeaseGate, nowUS: UInt64) -> String {
        var d = "gen=\(gate.generation)"
        if let stamp = gate.stagedStamp {
            d += " stamp_gen=\(stamp.generation) token=\(stamp.token)"
            if let ageUS = gate.tokenAgeUS(generation: stamp.generation, token: stamp.token, nowUS: nowUS) {
                d += " token_age_ms=\(ageUS / 1000)"
            }
        } else {
            d += " stamp=none"
        }
        d += " limit_ms=\(gate.admissionLimitMs)"
        if gate.awaitingResync { d += " awaiting_resync=1" }
        return d
    }

    /// `INPUT_RESYNC` (engine queue), judged at its arrival: the Viewer holds nothing now, so whatever this session
    /// still has down is let go of; the lease the gate hands back goes at once, issued now (when it is sent), and,
    /// when accepted, the `INPUT_RESYNC_ACK` that reopens the Viewer, right behind it on the ordered stream (no
    /// heartbeat between them: both under the lease lock). A resync whose token aged out gets the new generation's
    /// lease and no ack.
    private func resyncReceived(_ resync: DarkoInputResync, arrivedUS: UInt64, engine: HostEngine) {
        let judgedUS = arrival(arrivedUS), issuingUS = clock(), ready = Self.isPastHello(engine)
        let answered = leaseLock.withLockUnchecked { l -> (HostInputResyncOutcome, HostInputLeaseGate)? in
            guard !l.suspended, var gate = l.gate.take() else { return nil }
            defer { l.gate = gate }
            Self.updateLinkEstimate(&gate, l.linkRTT)
            let outcome = gate.acceptResync(resync, nowUS: judgedUS, issuingAtUS: issuingUS)
            l.engineReady = ready
            if outcome.ack != nil { l.logsFirstAdmission = true }
            guard ready, let lease = outcome.lease else { return (outcome, gate) }
            Self.send(.inputLease(lease), engine: engine)
            if let ack = outcome.ack { Self.send(.inputResyncAck(ack), engine: engine) }
            return (outcome, gate)
        }
        guard let (outcome, gate) = answered else { return }
        inject(outcome.syntheticReleases, engine: engine)
        guard outcome.lease != nil else { return }
        let age = gate.diagnostics.lastResyncTokenAgeUS.map { "token \($0 / 1000) ms old" } ?? "token unknown"
        if outcome.ack != nil {
            say("darko: input resync accepted (\(age), limit \(gate.admissionLimitMs) ms\(Self.silenceNote(gate)))")
        } else {
            let limitMs = gate.diagnostics.lastResyncTokenLimitUS.map { $0 / 1000 } ?? UInt64(gate.admissionLimitMs)
            say("darko: input resync refused (\(age), limit \(limitMs) ms, next \(gate.admissionLimitMs) ms)")
            say("darko: input generation \(gate.generation) (stale resync)")
        }
    }

    /// `INPUT_LEASE_ACK` (engine queue), at its arrival: the Viewer's echo, which keeps the held-input watchdog quiet
    /// and a menu press's link live (`canCommitMenuInvoke`).
    private func leaseAckReceived(_ ack: DarkoInputLeaseAck, arrivedUS: UInt64) {
        let nowUS = arrival(arrivedUS)
        leaseLock.withLockUnchecked { l in
            // An echo already in flight at the watchdog's first look can still keep a drag alive.
            if let atUS = l.watchdogQueuedAtUS, nowUS > atUS { return }
            _ = l.gate?.noteLeaseAck(ack, nowUS: nowUS)
        }
    }

    /// The lease queue's heartbeat (`leaseTimer`), for `connection`. The held-input watchdog looks first, read-only:
    /// input overdue at `nowUS` goes to the engine queue to be looked at again there at the same moment, once
    /// whatever arrived before it has been handled (an echo held up behind a slow encode tick is no silence), and
    /// acted on there. Then the lease, straight to the control stream once the engine queue has seen the engine past
    /// its HELLO: issued and sent under the lease lock, so leases go in the order they were issued.
    private func leaseQueueTick(connection: UInt64) {
        let nowUS = clock()
        let (overdue, slowNote) = leaseLock.withLockUnchecked { l -> (Bool, String?) in
            guard l.connection == connection, !l.suspended, var gate = l.gate.take() else { return (false, nil) }
            defer { l.gate = gate }
            let overdue = l.watchdogQueuedAtUS == nil && gate.isHeldInputOverdue(nowUS: nowUS)
            if overdue { l.watchdogQueuedAtUS = nowUS }
            guard l.engineReady, let sendControl = l.sendControl else { return (overdue, nil) }
            Self.updateLinkEstimate(&gate, l.linkRTT)
            let slowNote = Self.tooSlowNote(&l, gate)
            let message = DarkoExtMessage.inputLease(gate.issueLease(nowUS: nowUS))
            if let bytes = ControlMessage.darkoExtension(sub: message.sub, body: message.encodePayload())
                .encodedForSend() { sendControl(Data(bytes)) }
            return (overdue, slowNote)
        }
        if let slowNote { say(slowNote) }
        guard overdue else { return }
        encodeQueue.async { [weak self] in
            guard let self, self.engineConnection == connection else { return }
            self.expireOverdueHeldInput(atUS: nowUS, queuedFor: connection)
        }
    }

    /// The held-input watchdog's own half (engine queue), as of `atUS` (what arrived before it has been handled by
    /// now): while this session holds a button or key and the Viewer has echoed nothing fresh for the age limit, its
    /// own up cannot come in time: the generation expires, what this session held is let go of here, and the new
    /// generation's lease goes at once. True when it did.
    @discardableResult
    private func expireOverdueHeldInput(atUS: UInt64, queuedFor connection: UInt64? = nil) -> Bool {
        invalidateOnEncodeQueue(nil, sendLease: true, overdueAtUS: atUS, queuedFor: connection)
    }

    /// One heartbeat by hand (engine queue): the held-input watchdog, then `INPUT_LEASE` through the engine. For tests,
    /// with `inputLeaseAutoHeartbeat` off.
    func heartbeatInputLease() {
        dispatchPrecondition(condition: .onQueue(encodeQueue))
        guard let engine, Self.isPastHello(engine), !expireOverdueHeldInput(atUS: clock()) else { return }
        let nowUS = clock()
        leaseLock.withLockUnchecked { l in
            guard !l.suspended, var gate = l.gate.take() else { return }
            defer { l.gate = gate }
            Self.issueAndSend(&gate, linkRTT: l.linkRTT, nowUS: nowUS, engine: engine)
        }
    }

    /// How long a capture-scale request stands for the rebuild it brings (`scaleRequest`): the capture's restart takes
    /// a few hundred ms; a request that brought none (already at that scale) lapses.
    static let scaleRebuildWindowUS: UInt64 = 3_000_000

    /// Why the rebuild configured at `configuredUS` came: the auto-scale rung (`rungMoved`: halved, or back to exactly
    /// the size it halved), else the capture-scale `request` standing, if it was asked for within
    /// `scaleRebuildWindowUS` with the capture showing then what it shows now (`sourceNow`), else `.other`. A request
    /// made before a switch to another display, window or mode never stands for the rebuild the switch brings.
    static func rebuildReason(rungMoved: Bool, request: ScaleRequest?, sourceNow: CaptureSource,
                              configuredUS: UInt64) -> RebuildReason {
        if rungMoved { return .autoScaleRung }
        guard let request, configuredUS >= request.atUS, configuredUS - request.atUS <= scaleRebuildWindowUS,
              request.source == sourceNow else { return .other }
        return request.reason
    }

    /// Whether an in-session rebuild keeps the input lease's generation: a capture-scale change (`reason`, from
    /// `rebuildReason`) with the capture showing what it showed at the last engine (`sourceBefore`,
    /// `sourceNow`: the same window, displays and mode), to a picture of the same shape and another size, for a Viewer
    /// that drops input mapped in a grid it has left (`viewerDropsStaleGrid`: `.leaseAcrossRescale` in force). That is
    /// the same screen, resampled: nothing on it moved, so the Viewer's gate needn't close and resync (a 283 ms
    /// "Resyncing" blackout at every such change). Anything else (a display, window, mode or virtual-display change,
    /// an unexplained rebuild, a Viewer from before the feature, which would send old-grid coordinates under the kept
    /// generation) starts a new generation.
    static func keepsInputGeneration(reason: RebuildReason, viewerDropsStaleGrid: Bool,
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
            guard let releases = l.gate?.releaseAll(), let generation = l.gate?.generation else { return nil }
            return (releases, generation)
        }
        guard let done else { return }
        inject(done.releases, engine: engine)
        say("darko: input generation \(done.generation) kept across a capture-scale change (\(reason))")
    }

    /// Every token outstanding stops counting (display or window switch, engine rebuild, wake): what this session
    /// holds is let go of, and a new generation's lease goes at once. Any thread; the work runs on the engine queue.
    /// Without the lease in force, nothing.
    public func invalidateInputGeneration(reason: HostInputLeaseGate.InvalidationReason) {
        encodeQueue.async { [weak self] in self?.invalidateOnEncodeQueue(reason, sendLease: true) }
    }

    /// The one way a generation ends (engine queue): invalidated first, then what it held is let go of. `reason` nil:
    /// the held-input watchdog's.
    @discardableResult
    private func invalidateOnEncodeQueue(_ reason: HostInputLeaseGate.InvalidationReason?, sendLease: Bool,
                                         overdueAtUS: UInt64? = nil, queuedFor connection: UInt64? = nil) -> Bool {
        let engine = engine
        let ready = engine.map(Self.isPastHello) ?? false, nowUS = clock()
        let done = leaseLock.withLockUnchecked { l -> (releases: [SyntheticRelease], gate: HostInputLeaseGate)? in
            var releaseRefused = false
            if let connection {
                guard l.connection == connection, l.watchdogQueuedAtUS == overdueAtUS else { return nil }
                // Clear the latch and check or invalidate under the same lock: no late input in between.
                l.watchdogQueuedAtUS = nil
                releaseRefused = l.releaseRefusedMeanwhile
                l.releaseRefusedMeanwhile = false
            }
            guard var gate = l.gate.take() else { return nil }
            defer { l.gate = gate }
            if let overdueAtUS, !releaseRefused, !gate.isHeldInputOverdue(nowUS: overdueAtUS) { return nil }
            if case .viewerPaused? = reason {
                l.suspended = true
                l.watchdogQueuedAtUS = nil
                l.releaseRefusedMeanwhile = false
            }
            let releases = gate.invalidateGeneration()
            if sendLease, ready, !l.suspended, let engine {
                Self.issueAndSend(&gate, linkRTT: l.linkRTT, nowUS: nowUS, engine: engine)
            }
            return (releases, gate)
        }
        guard let (releases, gate) = done else { return false }
        inject(releases, engine: engine)
        let why = reason.map { "\($0)" } ?? "held input, Viewer silent past \(gate.heldInputMaxAgeMs) ms"
        say("darko: input generation \(gate.generation) (\(why))")
        return true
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
        send(.inputLease(gate.issueLease(nowUS: nowUS)), engine: engine)
    }

    /// `message` to the Viewer through `engine` (engine queue).
    private static func send(_ message: DarkoExtMessage, engine: HostEngine) {
        engine.sendDarkoExtension(sub: message.sub, body: message.encodePayload())
    }

    /// A Viewer that explicitly opted in cannot send input while its picture is paused. Release anything held and
    /// invalidate every outstanding stamp before the timer stops. A resume starts with a fresh lease and resync.
    private func viewerPausedContent(_ paused: Bool, engine: HostEngine?) {
        guard let engine, self.engine === engine,
              shared.withLockUnchecked({ $0.activeFeatures.contains([.inputLease, .pausesInputLease]) }) else { return }
        if paused {
            invalidateOnEncodeQueue(.viewerPaused, sendLease: false)
            leaseTimer?.cancel()
            leaseTimer = nil
        } else {
            let nowUS = clock()
            leaseLock.withLockUnchecked { l in
                guard var gate = l.gate.take() else { return }
                l.suspended = false
                Self.issueAndSend(&gate, linkRTT: l.linkRTT, nowUS: nowUS, engine: engine)
                l.gate = gate
            }
            startLeaseTimer()
        }
    }

    /// The heartbeat's timer, on the lease queue (engine queue).
    private func startLeaseTimer() {
        guard options.inputLeaseAutoHeartbeat, leaseTimer == nil,
              let heartbeatMs = leaseLock.withLockUnchecked({ $0.suspended ? nil : $0.gate?.heartbeatMs }) else { return }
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
            let releases = releasing ? l.gate?.releaseAll() ?? [] : []
            l.gate = nil
            l.suspended = false
            l.logsFirstAdmission = false
            l.watchdogQueuedAtUS = nil
            l.releaseRefusedMeanwhile = false
            return releases
        }
        inject(releases, engine: engine)
    }

    /// The releases, in order, as the Host would inject the Viewer's own (engine queue, or a dropped INPUT's own
    /// queue; synchronously, under neither lock).
    private func inject(_ releases: [SyntheticRelease], engine: HostEngine?) {
        guard !releases.isEmpty else { return }
        let injectRelease = shared.withLockUnchecked { $0.injectRelease }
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
}

// MARK: - Main actor

@MainActor
extension DarkoHostSession {
    /// A Viewer's transport was adopted, before it starts (main).
    public func sessionBegan(transport: QUICTransport) {
        sessionBegan(darkoStream: transport, peer: DarkoPeer(certificate: transport.peerCertificate))
    }

    /// `sessionBegan` with any darko stream.
    func sessionBegan(darkoStream: any DarkoStreamTransport, peer: DarkoPeer) {
        if sessionActive { sessionEnded() }
        let sender = AudioStreamSender(stream: darkoStream)
        let relayed = darkoStream.pathInfo.route == .relayed
        let connection = shared.withLockUnchecked { s -> UInt64 in
            s.connection &+= 1
            s.resetConnection()
            s.stream = darkoStream
            s.peer = peer
            s.sender = sender
            s.relayed = relayed
            s.knobs = Self.knobs(for: s.fidelity, relayed: relayed, ceiling: options.relayedCeiling)
            return s.connection
        }
        let pacer = DarkoStreamBulkPacer(interval: options.overviewChunkIntervalSeconds,
                                         send: { [weak darkoStream] in darkoStream?.sendDarkoBulkStream($0) },
                                         onAbort: { [weak self] seq, displayID in
                                             self?.sendExtension(.overviewState(DarkoOverviewState(
                                                 seq: seq, displayID: displayID, status: .failed)),
                                                                 connection: connection)
                                         })
        shared.withLockUnchecked { $0.pacer = pacer }
        // On the transport's own queue: the transport is running by now (`sessionBegan` comes at `.ready`).
        darkoStream.setOnDarkoStreamReset { [weak sender] in sender?.streamDidReset() }
        darkoStream.setOnDarkoBulkStreamReset { [weak self, weak pacer] in
            pacer?.streamDidReset()
            self?.onMain { host in
                if host.outgoingFile?.connection == connection, host.outgoingFile?.sending == true {
                    host.endFileFetch(.failed)
                }
            }
        }
        refreshInputViewOnly()
        sessionActive = true
        appliedCaptureScale = nil
        nativeScaleRequestedForSession = false
        refreshHostCaptureReduced()
        decision = nil
        epoch = 0
        audioState = nil
        lastLockState = nil
        lastWindowAaCapsSent = nil
        menuShown = nil
        pendingMenuInvokes.removeAll()
        pipeline.sink = sender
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
        say("darko: session began (\(peer.isAgent ? "agent" : "viewer"))")
    }

    /// That session ended (main): no more sound, nothing more sent, the engine released.
    public func sessionEnded() {
        guard sessionActive else { return }
        endFileDrop(.cancelled, reply: false)
        savedFiles.removeAll()
        lastFileState = nil
        endFileFetch(nil)
        openingFile = nil
        lastFileCopied = nil
        lastFileGetState = nil
        endRemoteMic(.off)
        lastRemoteMicCapsSent = nil
        sessionActive = false
        let (sender, pacer) = shared.withLockUnchecked { s -> (AudioStreamSender?, DarkoStreamBulkPacer?) in
            let ended = (s.sender, s.pacer)
            s.connection &+= 1
            s.resetConnection()
            return ended
        }
        sender?.close()
        pacer?.close()
        thumbnailer.reset()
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
        stopSecureInputPoll()
        appLaunchTask?.cancel()
        appLaunchTask = nil
        lastLockState = nil
        lastWindowAaCapsSent = nil
        menuShown = nil
        pendingMenuInvokes.removeAll()
        appliedCaptureScale = nil
        nativeScaleRequestedForSession = false
        decision = nil
        pipeline.sink = nil
        pipeline.follow(.none, reason: "the session ended", make: { _ in .failed("the session ended") })
        encodeQueue.async { [weak self] in self?.endOnEncodeQueue() }
        say("darko: session ended")
    }

    /// May link pressure halve the capture now (§4.9)? Never in Strict Lossless. The Host asks right before it
    /// halves, so a yes arms the rung's detection (the next engine at half size).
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

    /// The screen locked or unlocked (main), as the Host app's `ScreenLockMonitor` reports it.
    public func screenLockChanged(_ locked: Bool) {
        guard locked != screenLocked else { return }
        // No menu tree or press answer begun before this goes now, and none already on its way is written.
        shared.withLockUnchecked {
            $0.screenLocked = locked
            $0.menuEpoch &+= 1
        }
        if locked {
            fallbackLockEpoch = fallbackLockEpoch == .max ? 1 : fallbackLockEpoch + 1
            appLaunchTask?.cancel()
        }
        unlockService?.lockChanged(locked: locked)
        reevaluateAudio()
        publishLockState()
        if locked {
            endRemoteMic(.locked)
            endFileDrop(.locked)
            endFileFetch(.locked)
        }
        publishRemoteMicCaps()
    }

    private func makePipeline() -> AudioPipeline {
        let p = AudioPipeline()
        p.onStatus = { [weak self] _ in self?.publishAudioState() }
        p.onRetry = { [weak self] in self?.reevaluateAudio() }
        p.onFormat = { @Sendable [weak self] format in self?.onMain { $0.formatStarted(epoch: format.epoch) } }
        p.onLog = { @Sendable [weak self] line in self?.onLog?(line) }
        return p
    }

    /// The Viewer's `EXT_HELLO` was answered (main): the states that follow it, `onFeaturesNegotiated`, then the
    /// curtain's state unless that handler sent one.
    private func viewerSaidHello(connection: UInt64) {
        guard sessionActive, shared.withLockUnchecked({ $0.connection }) == connection else { return }
        if !activeFeatures.contains([.remoteMic, .inputLease]) { endRemoteMic(.disabledOnHost) }
        if !activeFeatures.contains([.fileDrop, .inputLease]) { endFileDrop(.notOffered) }
        if let lastFileState { sendFileState(lastFileState, connection: connection) }
        if !activeFeatures.contains([.fileFetch, .inputLease]) { endFileFetch(.notOffered) }
        if let lastFileCopied { sendExtension(.fileCopied(lastFileCopied), connection: connection) }
        if let lastFileGetState { sendExtension(.fileGetState(lastFileGetState), connection: connection) }
        lastRemoteMicCapsSent = nil
        refreshInputViewOnly()   // (the remote mic's caps go with it)
        publishAudioState()
        lastLockState = nil
        publishLockState()
        lastWindowAaCapsSent = nil
        publishWindowAaCaps()
        lastAgentStatusSent = nil
        publishAgentStatus()
        lastSecureInputSent = nil
        publishSecureInput()
        curtainSentSinceHello = false
        onFeaturesNegotiated?(activeFeatures, peer)
        guard isCurrent(connection) else { return }
        publishCurtainStateAfterHello(connection: connection)
    }

    private func audioRequested(connection: UInt64) {
        guard shared.withLockUnchecked({ $0.connection }) == connection else { return }
        // The target settling (or the session's first grace) evaluates it: one source, not two in a row.
        guard !targetPending, !awaitingFirstTarget else { return }
        reevaluateAudio()
    }

    private func formatStarted(epoch: UInt16) {
        guard sessionActive else { return }
        self.epoch = epoch
        publishAudioState()
    }

    /// The source the sound should be of now (main): `AudioSourcePolicy` over what the Viewer asked for, the
    /// capture target, the lock and the peer; the pipeline keeps a source that is already right.
    private func reevaluateAudio() {
        guard sessionActive else { return }
        let (request, darko) = shared.withLockUnchecked { ($0.audioRequest, $0.viewerSpeaksDarko) }
        guard let request, darko else { return }   // no AUDIO_SET yet: nothing asked for
        let owner = target.windowID != 0 ? windowOwner(target.windowID) : nil
        let inputs = AudioSourceInputs(enabled: request.enabled, requestSource: request.source,
                                       windowID: target.windowID, appPID: owner?.pid, appName: owner?.name,
                                       sharedDisplayID: target.sharedDisplayID,
                                       virtualDisplayID: target.virtualDisplayID, isScreenLocked: screenLocked,
                                       isAgentPeer: peer.isAgent,
                                       awaitingWindowSelection: target.awaitingWindowSelection)
        let d = AudioSourcePolicy.decide(inputs)
        decision = d
        pipeline.follow(d.key ?? .none, reason: d.reason, make: sourceMaker(for: d))
        publishAudioState()
        retryWindowOwnerIfUnknown(d)
    }

    /// No sound while the shared window's app is unknown (never the whole Mac's): look its owner up again shortly,
    /// until it is known or the target, the request or the session changes (main).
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

    private func sourceMaker(for decision: AudioSourceDecision) -> @MainActor (AudioKey) async -> AudioPipeline.Made {
        let custom = makeAudioSource
        let queue = pipeline.queue
        return { key in
            if let custom { return await custom(key, decision, queue) }
            return await Self.defaultSource(key, decision: decision, queue: queue)
        }
    }

    /// ScreenCaptureKit for the desktop and an app.
    private nonisolated static func defaultSource(_ key: AudioKey, decision: AudioSourceDecision,
                                                  queue: DispatchQueue) async -> AudioPipeline.Made {
        do {
            switch key {
            case .none:
                return .failed("no source")
            case .desktop(let display):
                let built = try await AudioCaptureFilter.desktop(excludingBundleIDs: decision.excludedBundleIDs,
                                                                 avoiding: decision.avoidingDisplayIDs,
                                                                 preferring: display == 0 ? nil : display)
                return .source(AudioCapture(filter: built.filter, queue: queue),
                               line: "Audio: capturing the whole Mac’s sound (built on display \(built.displayID)).")
            case .app(let pid, let display, let name):
                let built = try await AudioCaptureFilter.app(pid: pid, displayID: display == 0 ? nil : display,
                                                             avoiding: decision.avoidingDisplayIDs)
                return .source(AudioCapture(filter: built.filter, queue: queue),
                               line: "Audio: capturing \(name)’s sound, all its windows (display \(built.displayID)).")
            }
        } catch {
            return .failed(AudioPipeline.describe(error))
        }
    }

    /// `AUDIO_STATE` from the decision and the pipeline's status (main), sent when it changed.
    private func publishAudioState() {
        guard sessionActive, let d = decision else { return }
        let state: DarkoAudioState
        if !d.hasSound {
            state = DarkoAudioState(status: d.status, source: .desktop, epoch: epoch, problem: d.problem)
        } else if let status = pipeline.status {
            state = DarkoAudioState(status: status.capturing ? .capturing : (status.problem == nil ? .starting : .failed),
                                    source: AudioCaptureSource(rawValue: status.kind.rawValue) ?? .desktop,
                                    epoch: epoch, label: status.source, problem: status.problem ?? "")
        } else {
            let key = d.key ?? .none
            let source: AudioCaptureSource = if case .app = key { .app } else { .desktop }
            state = DarkoAudioState(status: .starting, source: source, epoch: epoch, label: AudioPipeline.shown(key))
        }
        sendAudioState(state)
    }

    private func sendAudioState(_ state: DarkoAudioState) {
        let connection = shared.withLockUnchecked { s -> UInt64? in
            guard s.viewerSpeaksDarko, s.lastAudioState != state else { return nil }
            s.lastAudioState = state
            return s.connection
        }
        guard let connection else { return }
        audioState = state
        sendExtension(.audioState(state), connection: connection)
    }

    /// The capture scale the mode wants (main): Strict brings a halved or scaled capture back to native,
    /// Compressed asks for its scale, Hybrid undoes a scale this session asked for.
    ///
    /// Strict asks for native at least once a session, whatever this session saw: a rung or scale an earlier
    /// session left survives a reconnect within the Host's disconnect grace, and `setCaptureScale(nil)` clears it
    /// (on a native capture it does nothing).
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
    private func refreshHostCaptureReduced() {
        guard let captureIsReduced else { return }
        let reduced = captureIsReduced()
        shared.withLockUnchecked { $0.hostCaptureReduced = reduced }
    }

    /// The session's connection, if a session is up and its Viewer speaks darko with `feature` in force (main).
    private func liveConnection(with feature: DarkoFeatures) -> UInt64? {
        guard sessionActive else { return nil }
        return shared.withLockUnchecked { s in
            s.viewerSpeaksDarko && s.activeFeatures.contains(feature) ? s.connection : nil
        }
    }

    private func isCurrent(_ connection: UInt64) -> Bool {
        sessionActive && shared.withLockUnchecked { $0.connection } == connection
    }

    // MARK: - Auto-Unlock (main)

    private func currentLockState() -> DarkoLockState {
        if let unlockService { return unlockService.lockState(for: peer) }
        return DarkoLockState(epoch: fallbackLockEpoch, state: screenLocked ? .locked : .unlocked, canUnlock: false,
                              reason: .disabledOnHost)
    }

    /// `LOCK_STATE` when it changed (main): after `EXT_HELLO`, at each lock change, after each unlock attempt, and
    /// while locked every `lockPollSeconds` (the password field's readiness, the rate limiter's cooldown).
    private func publishLockState() {
        guard let connection = liveConnection(with: .autoUnlock) else {
            stopLockPoll()
            return
        }
        let state = currentLockState()
        if state.state == .unlocked { stopLockPoll() } else { startLockPoll() }
        guard state != lastLockState else { return }
        lastLockState = state
        sendExtension(.lockState(state), connection: connection)
    }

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

    private func stopLockPoll() {
        lockPoll?.cancel()
        lockPoll = nil
    }

    /// One `UNLOCK_REQUEST` (main). Its password is wiped once answered, and never logged, nor its length. Never on
    /// a relayed path (`unavailable`): a password is typed only for a Viewer reached directly. The attempt is
    /// tracked: the session's end or replacement cancels it, and it types nothing once its session may no longer
    /// unlock (`unlockStillAllowed`, asked through the typing gate's wait and right before typing).
    private func unlockRequested(_ box: UnlockRequestBox, connection: UInt64) {
        guard isCurrent(connection) else { return box.wipe() }
        let id = box.request.requestID, requestEpoch = box.request.epoch
        guard liveConnection(with: .autoUnlock) == connection, !isRelayedNow(), let service = unlockService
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
    private func unlockStillAllowed(connection: UInt64, peer: DarkoPeer) -> Bool {
        guard isCurrent(connection), liveConnection(with: .autoUnlock) == connection, !isRelayedNow() else {
            return false
        }
        return !isRestrictedPeer(peer)
    }

    /// The connection's packet path is relayed (TURN), as last sampled or as its stream says now (main).
    private func isRelayedNow() -> Bool {
        let (relayed, stream) = shared.withLockUnchecked { s in (s.relayed, s.stream) }
        return relayed || stream?.pathInfo.route == .relayed
    }

    /// The Host app's approvals changed (main): a peer made View Only loses what only a person who may control the Mac
    /// has, at once.
    public func peerAccessChanged() { refreshInputViewOnly() }

    /// Main's View Only verdict for the session's peer, handed to the engine queue's input filter (main): its INPUT is
    /// refused before the lease gate tracks a button or key. On a change to View Only, whatever this session still
    /// held is let go of at once (the Host app can switch a key mid-press). Agents are not refused here: their input
    /// carries the agent flag and never meets the gate.
    private func refreshInputViewOnly() {
        let viewOnly = peer.isViewOnly || (isPeerViewOnly?(peer) ?? false)
        let now = clock()
        let became = leaseLock.withLockUnchecked { l -> Bool in
            let became = viewOnly && !l.inputViewOnly
            l.inputViewOnly = viewOnly
            l.viewOnlyCheckedUS = now
            l.viewOnlyRefreshQueued = false
            return became
        }
        checkRemoteMicPeer()
        if viewOnly {
            endFileDrop(.notAllowed)
            endFileFetch(.notAllowed)
        }
        guard became else { return }
        encodeQueue.async { [weak self] in
            guard let self else { return }
            let releases = self.leaseLock.withLockUnchecked { l in l.inputViewOnly ? l.gate?.releaseAll() ?? [] : [] }
            self.inject(releases, engine: self.engine)
        }
    }

    /// A view-only key or an agent (main): never the Mac's lock screen, All Screens' snapshots or a window's Aa.
    private func isRestrictedPeer(_ peer: DarkoPeer) -> Bool {
        peer.isViewOnly || peer.isAgent || (isPeerViewOnly?(peer) ?? false)
    }

    /// Unlock attempts under way end (main): their session ended or was replaced.
    private func cancelUnlocks() {
        for task in unlockTasks.values { task.cancel() }
        unlockTasks.removeAll()
    }

    private func sendUnlockResult(_ result: DarkoUnlockResult, connection: UInt64) {
        guard isCurrent(connection) else { return }
        say("darko: unlock request \(result.requestID): \(result.result)")
        sendExtension(.unlockResult(result), connection: connection)
    }

    // MARK: - All Screens (main)

    /// One `OVERVIEW_REQUEST` (main). Snapshots of every screen are only for a Viewer that may see them: a view-only
    /// key, an agent, or a session sharing one window (or still choosing one) is `failed`, without capturing; the
    /// same holds again when a capture is ready, before anything is queued.
    private func overviewRequested(_ request: DarkoOverviewRequest, connection: UInt64) {
        guard isCurrent(connection) else { return }
        guard liveConnection(with: .overview) == connection else {
            sendExtension(.overviewState(DarkoOverviewState(seq: request.seq, displayID: request.displayID,
                                                            status: .notOffered)), connection: connection)
            return
        }
        guard overviewAllowed() else {
            sendExtension(.overviewState(DarkoOverviewState(seq: request.seq, displayID: request.displayID,
                                                            status: .failed)), connection: connection)
            return
        }
        thumbnailer.request(request) { [weak self] seq, displayID, status, chunks in
            guard let self, self.isCurrent(connection) else { return }
            // The peer or the shared target may have changed while the capture ran: never these snapshots then.
            let status = status == .sending && !self.overviewAllowed() ? .failed : status
            // The chunks go on the bulk stream only, paced; never on the audio's darko stream.
            if status == .sending { self.shared.withLockUnchecked { $0.pacer }?.enqueue(chunks) }
            let bytes = status == .sending ? chunks.first?.totalBytes ?? 0 : 0
            self.sendExtension(.overviewState(DarkoOverviewState(seq: seq, displayID: displayID, status: status,
                                                                 totalBytes: bytes)), connection: connection)
        }
    }

    /// All Screens may show this session's peer every screen (main): not a view-only key or an agent, and not a
    /// session sharing one window (nor one still choosing it).
    private func overviewAllowed() -> Bool {
        !isRestrictedPeer(peer) && target.windowID == 0 && !target.awaitingWindowSelection
    }

    /// `OVERVIEW_CANCEL` (main): the round stops, and whatever of it the pacer still holds goes too (the engine
    /// queue cancelled it at receipt; a capture that finished on main since may have queued more).
    private func overviewCancelled(_ cancel: DarkoOverviewCancel, connection: UInt64) {
        guard isCurrent(connection) else { return }
        thumbnailer.cancel(seq: cancel.seq)
        shared.withLockUnchecked { s in s.connection == connection ? s.pacer : nil }?.cancel(seq: cancel.seq)
    }

    // MARK: - Per-window Aa (main)

    /// The Host's per-window Aa capabilities (Accessibility, the stage display): sent after each `EXT_HELLO`, and
    /// now if they changed. Main.
    public func sendWindowAaCaps(_ caps: DarkoWindowAaCaps) {
        windowAaCaps = caps
        publishWindowAaCaps()
    }

    /// A `WINDOW_AA_STATE` the Host app has to report on its own (a restore that was pending finished, say). Main.
    public func sendWindowAaState(_ state: DarkoWindowAaState) {
        guard let connection = liveConnection(with: .windowAa) else { return }
        sendExtension(.windowAaState(state), connection: connection)
    }

    private func publishWindowAaCaps() {
        guard let connection = liveConnection(with: .windowAa), let caps = windowAaCaps,
              caps != lastWindowAaCapsSent else { return }
        lastWindowAaCapsSent = caps
        sendExtension(.windowAaCaps(caps), connection: connection)
    }

    /// One `WINDOW_AA_SET` (main): a view-only key or an agent never resizes a window (`refused`); a window that
    /// isn't the one shared is `notShared`; otherwise the Host app's resizer answers.
    private func windowAaRequested(_ set: DarkoWindowAaSet, connection: UInt64) {
        guard isCurrent(connection), liveConnection(with: .windowAa) == connection else { return }
        func answer(_ status: WindowAaStatus) {
            sendExtension(.windowAaState(DarkoWindowAaState(seq: set.seq, windowID: set.windowID, status: status,
                                                            appliedAaX100: 0, actualWidth: 0, actualHeight: 0)),
                          connection: connection)
        }
        guard !isRestrictedPeer(peer) else { return answer(.refused) }
        guard target.windowID != 0, set.windowID == target.windowID else { return answer(.notShared) }
        guard let handler = onWindowAaSet else { return answer(.refused) }
        Task { @MainActor [weak self] in
            var state = await handler(set)
            state.seq = set.seq
            guard let self, self.isCurrent(connection) else { return }
            self.sendExtension(.windowAaState(state), connection: connection)
        }
    }

    // MARK: - Mac menu bar (main)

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
    public func canCommitMenuInvoke(_ invoke: DarkoMenuBarInvoke) -> DarkoMenuOutcome? {
        guard let pending = pendingMenuInvokes[invoke.token], pending.invoke == invoke else { return .late }
        return menuInvokeRefusal(invoke, connection: pending.connection, epoch: pending.epoch, lease: .commit)
    }

    /// The top level changed (a new target app, a new version): sent unasked, token 0, to a Viewer with the menu bar
    /// in force that may see it (not a view-only key or an agent; not while the Mac is locked). False when not sent,
    /// or when `tree` isn't a top level.
    @discardableResult
    public func pushMenuBarTop(_ tree: DarkoMenuBarTree) -> Bool {
        guard tree.kind == .top, let connection = liveConnection(with: .menuBar),
              menuBarRefusal(connection: connection, handled: true) == nil else { return false }
        var push = tree
        push.token = 0
        return sendMenuBarTree(push, connection: connection)
    }

    /// The session's own refusal of a request or press on `connection`, before any handler, in this order: not in force
    /// (or no handler), a view-only key or an agent, the Mac locked.
    private func menuBarRefusal(connection: UInt64, handled: Bool) -> DarkoMenuOutcome? {
        guard liveConnection(with: .menuBar) == connection, handled else { return .notOffered }
        if isRestrictedPeer(peer) { return .notAllowed }
        if screenLocked { return .locked }
        return nil
    }

    /// The refusal of a press, as a tree's.
    private static func status(_ refusal: DarkoMenuOutcome) -> DarkoMenuStatus {
        switch refusal {
        case .notOffered: .notOffered
        case .notAllowed: .notAllowed
        case .locked: .locked
        default: .changed
        }
    }

    /// The menu epoch now (main; it moves at every lock change and connection change).
    private var menuEpoch: UInt64 { shared.withLockUnchecked { $0.menuEpoch } }

    /// What a handler's answer, begun in `epoch` on `connection` (still current), must give way to (main): the
    /// session's refusals as they stand now, or `changed` when the Mac locked and unlocked meanwhile. Nil: it goes.
    private func menuAnswerSuperseded(connection: UInt64, epoch: UInt64) -> DarkoMenuOutcome? {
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
    private func menuInvokeRefusal(_ invoke: DarkoMenuBarInvoke, connection: UInt64, epoch: UInt64,
                                   lease check: MenuLeaseCheck) -> DarkoMenuOutcome? {
        guard isCurrent(connection) else { return .late }
        if let refusal = menuBarRefusal(connection: connection, handled: onMenuBarInvoke != nil) { return refusal }
        if menuEpoch != epoch { return .changed }
        guard menuInvokeLeaseHolds(invoke, connection: connection, check: check) else {
            shared.withLockUnchecked { $0.menuLate += 1 }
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

    private func menuBarRequested(_ request: DarkoMenuBarRequest, connection: UInt64) {
        guard isCurrent(connection) else { return }
        let handler = onMenuBarRequest
        if let refusal = menuBarRefusal(connection: connection, handled: handler != nil) {
            sendMenuBarTree(.answer(to: request, status: Self.status(refusal)), connection: connection)
            return
        }
        guard let handler else { return }
        let epoch = menuEpoch
        Task { @MainActor [weak self] in
            var tree = await handler(request)
            tree.token = request.token
            guard let self, self.isCurrent(connection) else { return }
            if let refusal = self.menuAnswerSuperseded(connection: connection, epoch: epoch) {
                // The Mac locked (or locked and unlocked) while the menu was read: never that tree.
                self.sendMenuBarTree(.answer(to: request, status: Self.status(refusal)), connection: connection)
                return
            }
            self.sendMenuBarTree(tree, connection: connection)
        }
    }

    /// One `MENUBAR_INVOKE` (main), which arrived at `receivedUS` (the lease's clock).
    private func menuBarInvoked(_ invoke: DarkoMenuBarInvoke, connection: UInt64, receivedUS: UInt64) {
        guard isCurrent(connection) else { return }
        let epoch = menuEpoch
        if let outcome = menuInvokeRefusal(invoke, connection: connection, epoch: epoch,
                                           lease: .receipt(atUS: receivedUS)) {
            sendExtension(.menuBarResult(DarkoMenuBarResult(answering: invoke, outcome: outcome)),
                          connection: connection)
            return
        }
        guard let handler = onMenuBarInvoke else { return }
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
            guard self.isCurrent(connection) else { return }
            if let refusal = self.menuAnswerSuperseded(connection: connection, epoch: epoch) {
                // The Mac locked (or locked and unlocked) meanwhile: a press made is still answered as made (the
                // handler checked `canCommitMenuInvoke` right before it), anything else as the refusal; never a note.
                let outcome = result.outcome.pressedItem ? result.outcome : refusal
                result = DarkoMenuBarResult(answering: invoke, outcome: outcome)
            }
            self.sendExtension(.menuBarResult(result), connection: connection)
        }
    }

    /// One tree to the Viewer of `connection` (main; the current one), by `DarkoMenuBarTree.route()`: inline on the
    /// control stream while it fits in 8 KiB, else whole on the bulk stream at once, never behind the thumbnails. An
    /// inline one is dropped right before its write if the menu epoch has moved since (the Mac locked, or the
    /// connection changed). An `ok` tree's version and app become what a press must name. False when not sent.
    @discardableResult
    private func sendMenuBarTree(_ tree: DarkoMenuBarTree, connection: UInt64) -> Bool {
        guard let route = tree.route() else {
            say("darko: menu tree \(tree.token) over the 64 KiB body cap (\(tree.encodedLength) B) dropped")
            return false
        }
        let epoch = menuEpoch
        if tree.status == .ok { menuShown = (tree.version, tree.appPID, epoch) }
        switch route {
        case .control(let payload):
            encodeQueue.async { [weak self] in
                guard let self, self.engineConnection == connection, let engine = self.engine,
                      self.shared.withLockUnchecked({ $0.menuEpoch }) == epoch else { return }
                engine.sendDarkoExtension(sub: DarkoMenuBarTree.sub, body: payload)
            }
        case .bulk(let tlv):
            // On main, as every move of the menu epoch is: nothing can lock or replace this connection before the write.
            shared.withLockUnchecked { $0.pacer }?.sendNow(tlv)
        }
        return true
    }

    // MARK: - Privacy Curtain (main)

    /// The curtain's state, each time it changes, with a session or without (main). Kept as the curtain's state:
    /// sent now with `.privacyCurtain` in force, and again (seq 0) after each `EXT_HELLO`.
    public func sendCurtainState(_ state: DarkoCurtainState) {
        curtainState = state
        guard let connection = liveConnection(with: .privacyCurtain) else { return }
        sendCurtainStateMessage(state, connection: connection)
    }

    private func curtainSetRequested(_ set: DarkoCurtainSet, connection: UInt64) {
        guard isCurrent(connection) else { return }
        guard liveConnection(with: .privacyCurtain) == connection, let handler = onCurtainSet else {
            sendCurtainStateMessage(DarkoCurtainState(seq: set.seq, active: false, status: .disabledOnHost),
                                    connection: connection)
            return
        }
        guard var state = handler(set, peer) else { return }
        state.seq = set.seq
        curtainState = state
        guard isCurrent(connection) else { return }
        sendCurtainStateMessage(state, connection: connection)
    }

    /// After `EXT_HELLO` (main), unless `onFeaturesNegotiated` sent one: the curtain's state as last reported, unasked
    /// (seq 0); never reported, `off` (`disabledOnHost` without a handler).
    private func publishCurtainStateAfterHello(connection: UInt64) {
        guard !curtainSentSinceHello, liveConnection(with: .privacyCurtain) == connection else { return }
        var state = curtainState
            ?? DarkoCurtainState(active: false, status: onCurtainSet == nil ? .disabledOnHost : .off)
        state.seq = 0
        sendCurtainStateMessage(state, connection: connection)
    }

    private func sendCurtainStateMessage(_ state: DarkoCurtainState, connection: UInt64) {
        curtainSentSinceHello = true
        sendExtension(.curtainState(state), connection: connection)
    }

    // MARK: - Session controls: refusals (main)

    private enum ControlRefusal {
        case notOffered, notAllowed, locked

        /// As the answer's own status.
        func status<S>(_ notOffered: S, _ notAllowed: S, _ locked: S) -> S {
            switch self {
            case .notOffered: notOffered
            case .notAllowed: notAllowed
            case .locked: locked
            }
        }
    }

    /// The session's own refusal of a request on `connection`, before any handler, in this order: `feature` not in
    /// force (or no handler), a view-only key or an agent, the Mac locked.
    private func controlRefusal(_ feature: DarkoFeatures, connection: UInt64, handled: Bool) -> ControlRefusal? {
        guard liveConnection(with: feature) == connection, handled else { return .notOffered }
        if isRestrictedPeer(peer) { return .notAllowed }
        return screenLocked ? .locked : nil
    }

    // MARK: - Agents (main)

    /// The Host's agent policy (its `agentAccess`), at each change: sent with `.agentControl` in force, and again after
    /// each `EXT_HELLO`. `canStop` is the session's own: a person who may control the Mac.
    public func sendAgentStatus(_ status: DarkoAgentStatus) {
        agentStatus = status
        publishAgentStatus()
    }

    private func publishAgentStatus() {
        guard let connection = liveConnection(with: .agentControl), var status = agentStatus else { return }
        if isRestrictedPeer(peer) || onAgentControl == nil {
            status.flags.remove(.canStop)
        } else {
            status.flags.insert(.canStop)
        }
        guard status != lastAgentStatusSent else { return }
        lastAgentStatusSent = status
        sendExtension(.agentStatus(status), connection: connection)
    }

    // MARK: - Apps (main)

    /// One `APP_LIST_REQUEST` (main). A list read across a lock never goes: its answer says so.
    private func appListRequested(_ request: DarkoAppListRequest, connection: UInt64) {
        guard isCurrent(connection) else { return }
        let handler = onAppListRequest
        func refusal() -> DarkoAppListStatus? {
            controlRefusal(.appLaunch, connection: connection, handled: handler != nil)?
                .status(.notOffered, .notAllowed, .locked)
        }
        if let refusal = refusal() {
            return sendAppList(DarkoAppList(token: request.token, status: refusal), connection)
        }
        guard let handler else { return }
        Task { @MainActor [weak self] in
            let apps = await handler()
            guard let self, self.isCurrent(connection) else { return }
            let status = refusal() ?? (apps == nil ? .failed : .ok)
            let list = DarkoAppList(token: request.token, status: status, apps: status == .ok ? apps ?? [] : [])
            if status == .ok, let apps, list.apps.count < apps.count {
                self.say("darko: \(apps.count - list.apps.count) of \(apps.count) apps left out of the list (60 KiB)")
            }
            self.sendAppList(list, connection)
        }
    }

    /// One list to the Viewer of `connection` (the current one): inline while it fits in 8 KiB, else whole on the bulk
    /// stream at once, as a menu tree goes (`sendMenuBarTree`).
    private func sendAppList(_ list: DarkoAppList, _ connection: UInt64) {
        switch list.route() {
        case .control?: sendExtension(.appList(list), connection: connection)
        case .bulk(let tlv)?: shared.withLockUnchecked { $0.pacer }?.sendNow(tlv)
        case nil: say("darko: app list \(list.token) over the 64 KiB body cap dropped")
        }
    }

    /// One `APP_LAUNCH` (main): the newest one is the one that counts. The one it overtakes answers `busy`; one the
    /// lock overtakes answers `locked`, naming nothing.
    private func appLaunchRequested(_ launch: DarkoAppLaunch, connection: UInt64, selection: UInt64) {
        guard isCurrent(connection) else { return }
        let handler = onAppLaunch
        func refusal() -> DarkoAppLaunchStatus? {
            controlRefusal(.appLaunch, connection: connection, handled: handler != nil)?
                .status(.notOffered, .notAllowed, .locked)
        }
        if let refusal = refusal() {
            return sendExtension(.appLaunchResult(DarkoAppLaunchResult(token: launch.token, status: refusal)),
                                 connection: connection)
        }
        guard let handler else { return }
        appLaunchTask?.cancel()
        appLaunchSerial &+= 1
        let serial = appLaunchSerial, epoch = menuEpoch
        appLaunchTask = Task { @MainActor [weak self] in
            var result = await handler(launch) {
                self?.shared.withLockUnchecked { $0.connection == connection && $0.shareSelection == selection }
                    == true
            }
            guard let self, self.isCurrent(connection) else { return }
            result.token = launch.token
            // Locked and unlocked again meanwhile counts as locked: nothing begun before the lock is named after it.
            let superseded = refusal() ?? (self.menuEpoch != epoch ? .locked : nil)
                ?? (self.appLaunchSerial != serial ? .busy : nil)
            if let superseded { result = DarkoAppLaunchResult(token: launch.token, status: superseded) }
            self.sendExtension(.appLaunchResult(result), connection: connection)
        }
    }

    // MARK: - Files from the Viewer (main; writes on the file queue)

    private func fileOffered(_ offer: DarkoFileOffer, connection: UInt64, receivedUS: UInt64) {
        guard isCurrent(connection) else { return }
        let status: DarkoFileState.Status
        if let refusal = controlRefusal([.fileDrop, .inputLease], connection: connection, handled: onFileAction != nil) {
            status = refusal.status(.notOffered, .notAllowed, .locked)
        } else if leaseGate(for: connection)?.isLeaseFresh(generation: offer.leaseGeneration, token: offer.leaseToken,
                                                            nowUS: receivedUS) != true {
            status = .late
        } else if !DarkoFileOffer.sizeRange.contains(offer.size) {
            status = .tooBig
        } else if incomingFile != nil {
            status = .busy
        } else {
            let file = IncomingFile(offer: offer, connection: connection)
            incomingFile = file
            fileDropStore.prepare(offer, key: file.key) { [weak self] status in
                self?.onMain { $0.fileWriteCompleted(file, status: status, written: 0) }
            }
            return
        }
        sendFileState(DarkoFileState(id: offer.id, status: status), connection: connection)
    }

    private func sendFileState(_ state: DarkoFileState, connection: UInt64) {
        lastFileState = state
        sendExtension(.fileState(state), connection: connection)
    }

    private func fileChunkArrived(_ chunk: DarkoFileChunk, connection: UInt64) {
        guard var file = incomingFile, file.connection == connection, isCurrent(connection) else { return }
        if let refusal = controlRefusal([.fileDrop, .inputLease], connection: connection, handled: onFileAction != nil) {
            return endFileDrop(refusal.status(.notOffered, .notAllowed, .locked))
        }
        let length = UInt64(chunk.bytes.count)
        guard file.offer.id == chunk.id, chunk.offset == file.queued, length <= file.offer.size - file.queued,
              file.queued - file.written + length <= DarkoFileChunk.windowBytes else { return endFileDrop(.failed) }
        file.queued += length
        incomingFile = file
        let queuedFile = file
        fileDropStore.write(chunk.bytes, key: file.key) { [weak self] status in
            self?.onMain { $0.fileWriteCompleted(queuedFile, status: status, written: queuedFile.queued) }
        }
    }

    private func fileWriteCompleted(_ file: IncomingFile, status: DarkoFileState.Status, written: UInt64) {
        guard incomingFile?.key == file.key else { return }
        guard status == .receiving else { return endFileDrop(status) }
        incomingFile?.written = written
        sendFileState(DarkoFileState(id: file.offer.id, status: .receiving, received: written),
                      connection: file.connection)
        guard written == file.offer.size else { return }
        fileDropStore.finish(file.offer, key: file.key) { [weak self] status, url in
            self?.onMain { host in
                guard host.incomingFile?.key == file.key else { return }
                if let refusal = host.controlRefusal([.fileDrop, .inputLease], connection: file.connection,
                                                     handled: host.onFileAction != nil) {
                    return host.endFileDrop(refusal.status(.notOffered, .notAllowed, .locked))
                }
                guard let url else { return host.endFileDrop(status) }
                host.savedFiles[file.offer.id] = (url, file.offer.kind)
                host.incomingFile = nil
                host.fileDropStore.release(file.key, keep: true)
                host.sendFileState(DarkoFileState(id: file.offer.id, status: .saved, received: written,
                                                  name: url.lastPathComponent), connection: file.connection)
            }
        }
    }

    private func endFileDrop(_ status: DarkoFileState.Status, reply: Bool = true) {
        guard let file = incomingFile else { return }
        incomingFile = nil
        fileDropStore.release(file.key)
        if reply {
            sendFileState(DarkoFileState(id: file.offer.id, status: status, received: file.written),
                          connection: file.connection)
        }
    }

    private func fileActionRequested(_ action: DarkoFileAction, connection: UInt64, receivedUS: UInt64,
                                     presses: UInt64) {
        guard isCurrent(connection) else { return }
        if let refusal = fileActionRefusal(action, connection: connection, receivedUS: receivedUS) {
            return sendFileActionResult(action, refusal, connection: connection)
        }
        guard let file = savedFiles[action.id] else { return sendFileActionResult(action, .gone, connection: connection) }
        let epoch = menuEpoch
        fileDropStore.read(file.url, kind: file.kind, action: action.action) { [weak self] status, content in
            self?.onMain { host in
                guard host.isCurrent(connection) else { return }
                let result: DarkoFileActionResult.Status
                if let refusal = host.fileActionRefusal(action, connection: connection, receivedUS: nil) {
                    result = refusal
                } else if host.menuEpoch != epoch
                            || (action.action == .paste && host.leaseLock.withLockUnchecked { $0.presses } != presses) {
                    result = .late
                } else if let content, let apply = host.onFileAction {
                    result = apply(content, action.action)
                } else {
                    result = status
                }
                host.sendFileActionResult(action, result, connection: connection)
            }
        }
    }

    private func fileActionRefusal(_ action: DarkoFileAction, connection: UInt64,
                                   receivedUS: UInt64?) -> DarkoFileActionResult.Status? {
        if let refusal = controlRefusal([.fileDrop, .inputLease], connection: connection, handled: onFileAction != nil) {
            return refusal.status(.notOffered, .notAllowed, .locked)
        }
        guard let gate = leaseGate(for: connection) else { return .late }
        if let receivedUS {
            guard gate.isLeaseFresh(generation: action.leaseGeneration, token: action.leaseToken, nowUS: receivedUS)
            else { return .late }
        } else {
            guard gate.isLeaseLive(generation: action.leaseGeneration, nowUS: clock()) else { return .late }
        }
        if action.action == .paste {
            if isSecureInput() { return .secureField }
            if !AXIsProcessTrusted() { return .noAccessibility }
        }
        return nil
    }

    private func sendFileActionResult(_ action: DarkoFileAction, _ status: DarkoFileActionResult.Status,
                                      connection: UInt64) {
        sendExtension(.fileActionResult(DarkoFileActionResult(seq: action.seq, status: status)), connection: connection)
    }

    // MARK: - What is copied here, to the Viewer (main; reads on its own file queue)

    private func fileFetchRefusal(_ connection: UInt64) -> ControlRefusal? {
        controlRefusal([.fileFetch, .inputLease], connection: connection,
                       handled: copiedItem != nil && copiedChangeCount != nil)
    }

    private func copiedFileRequested(_ request: DarkoFileCopiedRequest, connection: UInt64, receivedUS: UInt64) {
        guard isCurrent(connection) else { return }
        if let refusal = fileFetchRefusal(connection) {
            return refuseCopiedFile(request, refusal.status(.notOffered, .notAllowed, .locked), connection)
        }
        guard leaseGate(for: connection)?.isLeaseFresh(generation: request.leaseGeneration, token: request.leaseToken,
                                                       nowUS: receivedUS) == true else { return refuseCopiedFile(request, .late, connection) }
        guard outgoingFile?.sending != true else { return refuseCopiedFile(request, .busy, connection) }
        guard let item = copiedItem?() else { return refuseCopiedFile(request, .notOffered, connection) }
        endFileFetch(nil)
        let key = UUID()
        openingFile = key
        fileFetchSource.open(item.content, key: key) { [weak self] status, opened in
            self?.onMain { host in
                guard host.isCurrent(connection), host.openingFile == key else { return host.fileFetchSource.close(key) }
                host.openingFile = nil
                var status = status
                if let refusal = host.fileFetchRefusal(connection) {
                    status = refusal.status(.notOffered, .notAllowed, .locked)
                } else if host.leaseGate(for: connection)?.isLeaseLive(generation: request.leaseGeneration,
                                                                       nowUS: host.clock()) != true {
                    status = .late
                }
                guard status == .ready, let opened else {
                    host.fileFetchSource.close(key)
                    return host.refuseCopiedFile(request, status == .ready ? .failed : status, connection)
                }
                host.outgoingFileID &+= 1
                let id = host.outgoingFileID
                host.outgoingFile = OutgoingFile(id: id, key: key, connection: connection,
                                                 changeCount: item.changeCount, size: opened.size)
                host.outgoingFileExpiry = Task { @MainActor [weak host] in
                    try? await Task.sleep(for: .seconds(host?.options.fileOfferSeconds ?? 0))
                    guard !Task.isCancelled, let host, host.outgoingFile?.key == key else { return }
                    host.endFileFetch(.gone)
                }
                host.sendFileCopied(DarkoFileCopied(seq: request.seq, status: .ready, id: id, size: opened.size,
                                                    kind: opened.kind, name: opened.name), connection: connection)
            }
        }
    }

    private func refuseCopiedFile(_ request: DarkoFileCopiedRequest, _ status: DarkoFileCopied.Status,
                                  _ connection: UInt64) {
        sendFileCopied(DarkoFileCopied(seq: request.seq, status: status), connection: connection)
    }

    private func sendFileCopied(_ copied: DarkoFileCopied, connection: UInt64) {
        lastFileCopied = copied
        sendExtension(.fileCopied(copied), connection: connection)
    }

    private func fileGetRequested(_ get: DarkoFileGet, connection: UInt64, receivedUS: UInt64) {
        guard isCurrent(connection) else { return }
        guard let file = outgoingFile, file.id == get.id, file.connection == connection, !file.sending else {
            return sendFileGetState(DarkoFileGetState(id: get.id, status: .gone), connection: connection)
        }
        if let refusal = fileFetchRefusal(connection) {
            return endFileFetch(refusal.status(.notOffered, .notAllowed, .locked))
        }
        guard leaseGate(for: connection)?.isLeaseFresh(generation: get.leaseGeneration, token: get.leaseToken,
                                                       nowUS: receivedUS) == true else { return endFileFetch(.late) }
        // Something else was copied since it was offered.
        guard copiedChangeCount?() == file.changeCount else { return endFileFetch(.changed) }
        outgoingFileExpiry?.cancel()
        outgoingFile?.sending = true
        pumpFileFetch()
    }

    /// Reads and sends the next part while the window has room; once every byte is acknowledged, looks at the file a
    /// last time.
    private func pumpFileFetch() {
        guard let file = outgoingFile, file.sending, !file.reading else { return }
        if file.acknowledged == file.size {
            outgoingFile?.reading = true
            fileFetchSource.isUnchanged(key: file.key) { [weak self] unchanged in
                self?.onMain { if $0.outgoingFile?.key == file.key { $0.endFileFetch(unchanged ? .sent : .changed) } }
            }
            return
        }
        let room = DarkoFileBytes.windowBytes - (file.sent - file.acknowledged)
        let count = Int(min(file.size - file.sent, room, UInt64(DarkoFileBytes.maxBytes)))
        guard count > 0 else { return }
        outgoingFile?.reading = true
        fileFetchSource.read(offset: file.sent, count: count, key: file.key) { [weak self] bytes in
            self?.onMain { host in
                guard host.outgoingFile?.key == file.key else { return }
                guard let bytes, let part = DarkoFileBytes(id: file.id, offset: file.sent, bytes: bytes),
                      let pacer = host.shared.withLockUnchecked({ $0.pacer }) else { return host.endFileFetch(.failed) }
                // Not paced: the window is what bounds it.
                pacer.sendNow(part.encodeTLV())
                host.outgoingFile?.reading = false
                host.outgoingFile?.sent += UInt64(count)
                host.pumpFileFetch()
            }
        }
    }

    private func fileGetAcknowledged(_ ack: DarkoFileGetAck, connection: UInt64) {
        guard let file = outgoingFile, file.id == ack.id, file.connection == connection, file.sending else { return }
        guard ack.received >= file.acknowledged, ack.received <= file.sent else { return endFileFetch(.failed) }
        outgoingFile?.acknowledged = ack.received
        pumpFileFetch()
    }

    /// Lets go of the offer or stops its transfer. `status`: what the Viewer hears (nil: nothing, it asked or is gone).
    private func endFileFetch(_ status: DarkoFileGetState.Status?) {
        outgoingFileExpiry?.cancel()
        outgoingFileExpiry = nil
        guard let file = outgoingFile else { return }
        outgoingFile = nil
        fileFetchSource.close(file.key)
        if let status {
            sendFileGetState(DarkoFileGetState(id: file.id, status: status), connection: file.connection)
        }
    }

    private func sendFileGetState(_ state: DarkoFileGetState, connection: UInt64) {
        lastFileGetState = state
        sendExtension(.fileGetState(state), connection: connection)
    }

    // MARK: - Composed text (main's secure-input status)

    /// `SECURE_INPUT_STATE` when it changed (main): after `EXT_HELLO`, then looked at every `secureInputPollSeconds`
    /// while `.humanText` is in force (nothing tells of the change).
    private func publishSecureInput() {
        guard let connection = liveConnection(with: .humanText) else { return stopSecureInputPoll() }
        startSecureInputPoll()
        let secure = isSecureInput()
        guard secure != lastSecureInputSent else { return }
        lastSecureInputSent = secure
        sendExtension(.secureInputState(DarkoSecureInputState(secure: secure)), connection: connection)
    }

    private func startSecureInputPoll() {
        guard secureInputPoll == nil else { return }
        let every = max(options.secureInputPollSeconds, 0.05)
        secureInputPoll = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(every))
                guard !Task.isCancelled, let self else { return }
                self.publishSecureInput()
            }
        }
    }

    private func stopSecureInputPoll() {
        secureInputPoll?.cancel()
        secureInputPoll = nil
    }

    // MARK: - The Viewer as the Mac's microphone (main; its sound on the engine queue)

    /// The Mac's side of the remote mic (the driver, an app listening, the owner's mode), at each change: sent with
    /// `.remoteMic` in force, and again after each `EXT_HELLO`. `active` and `canUse` are the session's own. A session
    /// on ends with the driver, or with the mode off.
    public func sendRemoteMicCaps(_ caps: DarkoRemoteMicCaps) {
        remoteMicCaps = caps
        if caps.mode == .off {
            endRemoteMic(.disabledOnHost)
        } else if !caps.driverInstalled {
            endRemoteMic(.driverMissing)
        }
        publishRemoteMicCaps()
    }

    /// The Host app's microphone stopped working mid-session.
    public func remoteMicFailed(note: String) { endRemoteMic(.failed, note: note) }

    private func publishRemoteMicCaps() {
        guard let connection = liveConnection(with: [.remoteMic, .inputLease]), let host = remoteMicCaps else { return }
        var caps = host
        caps.flags.subtract([.active, .canUse])
        caps.activeSessionID = remoteMic?.sessionID ?? 0
        if remoteMic != nil { caps.flags.insert(.active) }
        if isRestrictedPeer(peer) {
            // Nor what the Mac's apps are doing.
            caps = DarkoRemoteMicCaps(flags: caps.flags.subtracting(.listeningNow), mode: caps.mode,
                                      reason: "This device may only watch this Mac.")
        } else if caps.mode != .off, !screenLocked, onRemoteMicStart != nil {
            caps.flags.insert(.canUse)
        }
        guard caps != lastRemoteMicCapsSent else { return }
        lastRemoteMicCapsSent = caps
        sendExtension(.remoteMicCaps(caps), connection: connection)
    }

    /// One `REMOTE_MIC_START` (main), which arrived at `receivedUS` (the lease's clock). Requires `.inputLease` and a
    /// fresh lease stamp before switching the Mac's microphone; takes the place of a session already on only once valid.
    private func remoteMicStartRequested(_ start: DarkoRemoteMicStart, connection: UInt64, receivedUS: UInt64) {
        guard isCurrent(connection) else { return }
        let leaseMs = min(max(start.leaseTTLMs, DarkoRemoteMicStart.leaseRange.lowerBound),
                          DarkoRemoteMicStart.leaseRange.upperBound)
        var (status, note) = (DarkoRemoteMicStatus.failed, "")
        if let refusal = controlRefusal([.remoteMic, .inputLease], connection: connection,
                                        handled: onRemoteMicStart != nil && onRemoteMicAudio != nil) {
            status = refusal.status(.disabledOnHost, .notAllowed, .locked)
        } else if leaseGate(for: connection)?.isLeaseFresh(generation: start.leaseGeneration, token: start.leaseToken,
                                                           nowUS: receivedUS) != true {
            status = .leaseExpired
        } else if start.sessionID != 0, start.codec == DarkoRemoteMicStart.aacELDMono48k, start.framesPerPacket == 480,
                  let handler = onRemoteMicStart, let sink = onRemoteMicAudio {
            endRemoteMic(.off)
            (status, note) = handler(start)
            if status == .active {
                remoteMic = start
                let leaseUS = UInt64(leaseMs) * 1000
                let live = RemoteMicLive(connection: connection, sessionID: start.sessionID, sink: sink,
                                         heardUS: clock(), leaseUS: leaseUS)
                shared.withLockUnchecked { $0.remoteMic = live }
                watchRemoteMic(connection: connection)
            }
        }
        say("darko: remote mic \(status == .active ? "on" : "refused (\(status))")")
        sendExtension(.remoteMicState(DarkoRemoteMicState(seq: start.seq, sessionID: start.sessionID, status: status,
                                                          leaseGrantedMs: status == .active ? leaseMs : 0, note: note)),
                      connection: connection)
        publishRemoteMicCaps()
    }

    private func remoteMicStopRequested(_ stop: DarkoRemoteMicStop, connection: UInt64) {
        guard isCurrent(connection), stop.sessionID == remoteMic?.sessionID else { return }
        say("darko: remote mic: the viewer stopped it (\(stop.reason))")
        endRemoteMic(.off)
    }

    /// The peer may have been made View Only (main): no microphone, and no word of who listens.
    private func checkRemoteMicPeer() {
        if remoteMic != nil, isRestrictedPeer(peer) { endRemoteMic(.notAllowed) }
        publishRemoteMicCaps()
    }

    private func expireRemoteMicIfCurrent(connection: UInt64, sessionID: UInt32) {
        guard isCurrent(connection), remoteMic?.sessionID == sessionID else { return }
        endRemoteMic(.leaseExpired)
    }

    /// The session ends once its sound hasn't come for its granted lease, or its peer no longer may.
    private func watchRemoteMic(connection: UInt64) {
        let every = max(options.remoteMicPollSeconds, 0.01)
        remoteMicWatch = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(every))
                guard !Task.isCancelled, let self else { return }
                self.checkRemoteMicPeer()
                let now = self.clock()
                let expiredID = self.shared.withLockUnchecked { s -> UInt32? in
                    guard let live = s.remoteMic, live.connection == connection,
                          now > live.heardUS, now - live.heardUS > live.leaseUS else { return nil }
                    s.remoteMic = nil
                    return live.sessionID
                }
                if let expiredID { self.expireRemoteMicIfCurrent(connection: connection, sessionID: expiredID) }
            }
        }
    }

    /// The one way a session ends (main): nothing more of its sound, the Mac's own microphone again, then the Viewer is
    /// told.
    private func endRemoteMic(_ status: DarkoRemoteMicStatus, note: String = "") {
        guard let ended = remoteMic else { return }
        remoteMic = nil
        remoteMicWatch?.cancel()
        remoteMicWatch = nil
        let connection = shared.withLockUnchecked { s -> UInt64 in
            s.remoteMic = nil
            return s.connection
        }
        onRemoteMicStop?()
        say("darko: remote mic off (\(status))")
        sendExtension(.remoteMicState(DarkoRemoteMicState(seq: ended.seq, sessionID: ended.sessionID, status: status,
                                                          note: note)), connection: connection)
        publishRemoteMicCaps()
    }
}

/// Who is on the other end of a session.
public struct DarkoPeer: Equatable, Sendable {
    /// A headless Glass Act agent (no sound for agents; never an unlock).
    public var isAgent = false
    /// The peer's key fingerprint ("" when it presented none): the unlock rate limiter's key.
    public var fingerprint = ""
    /// A view-only key (the Host's approvals): never an unlock.
    public var isViewOnly = false
}

extension DarkoPeer {
    /// From a peer certificate (nil: none presented). Without one the peer counts as an agent, so it gets no sound
    /// (fails closed).
    init(certificate: QUICTransport.PeerCertificate?) {
        self.init(isAgent: certificate?.isAgent ?? true, fingerprint: certificate?.fingerprint ?? "")
    }
}
#endif
