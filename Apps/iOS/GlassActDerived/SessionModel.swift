// Adapted from Glass Act Apps/iPad/SessionModel.swift at v26.12.0 (379f50f). MIT, Copyright (c) 2026 Brian Lopez.
// darko-display changes (UI blueprint §7, §10–§13): upstream's `Resolution` is replaced by Source × View
// (`DarkoCore.SourceSelection`, `ViewMode`) plus Aa, and every geometry request goes through `DuoDerived.GeometryGuard`
// (`GeometryPolicy`); a `DarkoViewerSession` (DarkoEngine) is attached to each dial for 3-mode fidelity and the Mac's
// AAC-ELD sound; input reaches the Mac only through an `InputGate` that is open while the picture is live and the app
// is unlocked and in front; the foreground redial is lock-gated (`willEnterForeground(locked:)` never redials while
// locked, `unlocked()` resumes); the Mac's displays come from upstream's DISPLAY_LIST / DISPLAY_SELECT (`DisplayPicker`)
// and single-window sharing from `SingleWindowFlow` (the picker is a SwiftUI sheet, `WindowPickerSheet`); a verified
// host key is recorded in the host directory (CloudKit under `DARKO_CLOUDKIT`, local otherwise; it syncs only once the
// app is unlocked and in front, starting at the first unlock and fetching on every unlocked return) and a directory
// pin that differs from this device's is surfaced, never re-pinned silently (the app's one directory is handed in and
// shared by every window); the model starts locked until the window's lock first reports; injectable services and
// directory for app-hosted tests;
// launch arguments gain --source / --view / --fidelity; "Glass Act" wording is Darko's.
// M1 review fixes: a saved Mac dials every saved address in turn with its one pinned key (`DirectoryDial`), and the
// address that worked goes first next time; Strict Lossless's first dial to an unknown stock Host redials once
// without video (stock Hosts remembered by address and key); input waits for a hidden picture to show; the start of a
// session is checked at each display refresh and at the Host's HELLO instead of on two 50 ms timers.
// M2 (extras and transport blueprints, the Carbon/Astra fix ledger): a saved Mac with the Zero-VPN relay on is dialed
// through DarkoRelay's `ConnectionPathSelector` (its direct addresses raced with a pre-warmed ICE session; the loser's
// ICE sends `bye`), and `PathMonitor` re-runs it when the device changes networks; ICE is always closed in the
// background and the lock-gated return selects again; a saved Mac's first pass through its addresses redials at once
// without spending the redial budget, and a pinned dial that never saw a key doesn't ask how new viewers join; Mac
// Auto-Unlock (`AutoUnlockController`), All Screens and trackpad edge-crossing (`MultiScreenModel`) and Per-Window Aa
// (`WINDOW_AA_SET`, debounced) ride the dial's darko session; the stock Host's tile-only redial is darko's
// `onStockHostNeedsTileOnlyReconnect`, and input follows `shouldBlockInput`; the sound's away is the packet path
// (never the scene); the handshake geometry is set before `start()`; the Mac's copies still land here
// (`IPadPasteboard`) and Paste to Mac sends this device's on a tap; the Single Window picker pauses the picture; the screen may sleep while the app lock is up; a new background task
// ends the last one first.
// M3 (PiP, menu bar and curtain blueprint §2.3, §3.3, §5; USB/AWDL blueprint §4.3): Picture in Picture
// (`DarkoPictureInPicture`): going to the background releases held input before anything else, then keeps everything
// running while it shows, or waits `PiPPolicy.startSettle` for AVKit while it is offered; its end in the background
// leaves the session after `PiPPolicy.endSettle`; App Lock locking stops it and erases its window; while the picture
// shows only there, no viewport goes to the Mac and the Mac's copies stay out of the clipboard. Nearby links
// (`DirectLinks`): a saved Mac's path selection includes USB and Direct Wireless (`Route.link`), a link keeps the
// relay that was already connected beside it until its session is ready, and one that fails first is refused and
// fails over to that relay before any redial; a cable listed for the session's Mac moves it up to USB
// (`LinkUpgradePolicy`); a network change that only adds or drops the wired interface keeps the path (a USB session's
// is redone when its wired interface goes); a nearby Mac listed on a cable, or a Direct Wireless row, dials as a
// link. The Mac's menus (`DarkoMenuSource`) and the Privacy Curtain (raised after the HELLO when the saved Mac asks for
// it, `curtainOnConnect`) ride the dial's darko session.
// Carbon Tiers 1–3: App Lock silences the Mac's sound at once (`darko.setAppLocked`, no 50 ms tail) and a locked
// return lets the screen sleep (`willEnterForeground(locked:)` goes through `setLocked`); the Mac's copies stay out of
// the clipboard while locked or in the background, as in Picture in Picture; the Mac's menus are neither asked for
// nor pressed behind the lock; a Mac whose screen locks (HOST_NOTICE, LOCK_STATE, the curtain's lock) covers Picture in
// Picture; a link that answered with the Mac's key while its user decides is never refused; a Direct Wireless pairing
// is a link-only dial (its Bonjour name never becomes an address, a pinned key or a Recent), and only a direct path's
// address is remembered as the one that worked (or put in Recent) for a saved Mac; a session already on its USB cable
// never "moves up" to it again; a window that closes stops its nearby links; a picked window's session keeps no Mac
// display width; another Mac chosen on the cover ends this session first (`endForSwitch`).
// Fable review: `init` reaches nothing outside the model and reads nothing observable (SwiftUI may build a window's
// state and throw it away): the identity, the Bonjour browses, the nearby links' watches and the network monitor start
// in `start()`, once, as the window appears. A pinned dial over a nearby link that meets another Mac's key refuses that
// link and goes on to the next path (never "Key changed": a listing proves nothing); a link that fails with a relay
// kept warm beside it tries the saved Mac's remaining direct addresses (LAN, Tailscale) before that relay; a session
// that drops tells the nearby links it is no longer connected (Direct Wireless browses again); the session log names
// a picked window by its number only (never its app or title).
import DarkoCore
import DarkoDirect
import Darwin
import DarkoRelay
import DarkoSync
import DarkoViewerEngine
import DuoDerived
import GlassActAV1Decode
import GlassActCore
import GlassActSession
import GlassActTransport
import GlassActWire
import LocalAuthentication
import Observation
import Security
import SillTextScale
import UIKit
import os

/// The Viewer's state: what the connect screen edits, and the session it starts. The connect flow is upstream's
/// (§3.9, §13): pin the host's key or trust it on first use; a host that hasn't approved this device is asked how new
/// viewers join (sign in with the Mac's account, or its user allows it while both screens show a code); a lost session
/// redials, bounded. Main thread.
@MainActor @Observable
final class SessionModel {
    enum Phase: Equatable {
        case idle
        case connecting
        /// The host is asking its user; both screens show `code`.
        case awaitingApproval(code: String)
        /// The host takes new viewers that sign in with its Mac's account.
        case signingIn
        case reconnecting(attempt: Int)
        /// Connected; the host is listing its windows for the Single Window picker.
        case choosingWindow
        /// Connected; the picture shows once it has arrived.
        case loadingPicture
        case inSession

        var isBusy: Bool { self != .idle && self != .inSession }

        var approvalCode: String? {
            if case let .awaitingApproval(code) = self { code } else { nil }
        }
    }

    struct Notice: Equatable {
        enum Kind { case info, problem }
        var kind: Kind
        var title: String
        var text: String
        /// The host's key changed: offer to forget the saved one.
        var offersForgetKey = false
    }

    /// A synced directory entry whose key differs from this device's own pin for its address (UI blueprint §13):
    /// "Key changed", confirmed on this device, never re-pinned automatically.
    struct PinConflict: Identifiable, Equatable {
        var record: HostRecordV1
        var address: HostAddress
        var localFingerprint: String
        var id: String { record.recordName + "|" + address.pinKey }
    }

    /// What the model needs from the outside world, so app-hosted tests can run it without a keychain identity,
    /// Bonjour or the network. The host directory is handed to `init` (the app shares one across its windows).
    struct Services {
        var loadsIdentity = true
        /// Bonjour (`NearbyHosts`) and the nearby links (`DirectLinks`) browse once the window starts (`start()`).
        var browsesNearby = true
        /// Tests: keep a `DirectLinks` that never browses (its bookkeeping is read; nothing is listed).
        var keepsIdleDirectLinks = false
        /// Tests (false): a dial's controller is wired as usual but never started (no network); its callbacks are
        /// fired by hand.
        var startsControllers = true
        var defaults: UserDefaults = .standard
        var knownHostsURL: URL = AppPaths.dataDirectory.appendingPathComponent(IdentityFiles.knownHosts)
        /// The pin store (nil: the app's one for `knownHostsURL`, `KnownHosts.shared`, so every window reads and
        /// writes one copy: separate copies let one window's stale file bring back pins another had replaced).
        var knownHosts: KnownHosts?
        /// Watches the device's network (`PathMonitor`): a change of interfaces re-runs the path selector.
        var monitorsNetwork = true
        /// Where Mac passwords are kept (nil: this device's Keychain, `MacPasswordVault.shared`).
        var vault: (any MacPasswordKeeping)?
        /// Picture in Picture with AVKit, the audio session and the system's notifications (false: tests).
        var livePictureInPicture = true
        /// The windows' Picture in Picture choice (nil: the app's one).
        var pipHub: PiPHub?

        static var live: Services { Services() }
    }

    /// For app-hosted tests: no identity, no Bonjour, and a fresh throwaway directory, pin file and defaults suite.
    static func testing(name: String = UUID().uuidString, idleDirectLinks: Bool = false,
                        startsControllers: Bool = true) -> SessionModel {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("darko-tests-\(name)", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "darko.tests.\(name)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        let vault = MemoryPasswordVault()
        let directory = HostDirectoryModel.makeLocal(url: dir.appendingPathComponent("directory.json"))
        directory.passwordVault = vault
        directory.passwordDefaults = defaults
        return SessionModel(directory: directory,
                            services: Services(loadsIdentity: false, browsesNearby: false,
                                               keepsIdleDirectLinks: idleDirectLinks,
                                               startsControllers: startsControllers, defaults: defaults,
                                               knownHostsURL: dir.appendingPathComponent("known_host_keys"),
                                               knownHosts: KnownHosts(url: dir.appendingPathComponent("known_host_keys")),
                                               monitorsNetwork: false, vault: vault, livePictureInPicture: false,
                                               pipHub: PiPHub()))
    }

    // MARK: Connect screen

    var host = ""
    var port = "4433"
    var hostKey = ""
    var av1 = false { didSet { save() } }
    var phase: Phase = .idle {
        didSet { if phase != oldValue { syncPickerPause() } }
    }
    var notice: Notice?
    var connectHint: String?
    private(set) var recents: [String] = []
    let nearby = NearbyHosts()
    /// What the session is called: the nearby Mac's name, else the address.
    private(set) var sessionName = ""

    var signInUser = ""
    var signInPassword = ""
    var signInError: String?
    var signInBusy = false
    var canSignIn: Bool {
        !signInBusy && !signInUser.trimmingCharacters(in: .whitespaces).isEmpty && !signInPassword.isEmpty
    }

    // MARK: Source × View (UI blueprint §7)

    /// What the Host shares. Persisted.
    private(set) var source: SourceSelection = .display(.fitted(aa: AaScale.padDefault))
    /// Local presentation. Persisted.
    private(set) var view: ViewMode = .fit
    /// Aa: device points per Mac point for Fit to Screen (kept while another Source is chosen).
    private(set) var aa: Double = AaScale.padDefault
    /// The Source × View pair was chosen by the person (else the layout's defaults apply on first run).
    private(set) var sourceChosen = false

    /// Where the session UI is laid out (set by `SessionPresentationModel`).
    var layout: ClientLayout = UIDevice.current.userInterfaceIdiom == .pad ? .pad : .phonePortrait
    /// The picture pane's settled size, in points: what Fit to Screen asks the Mac for (÷ Aa).
    private(set) var pane = CGSize(width: 1180, height: 820)
    /// The Duo's cover: send no geometry at all (UI blueprint §8, G5).
    var geometryFrozen = false

    // MARK: Fidelity and sound (UI blueprint §11)

    /// The darko-display extensions for every dial: FIDELITY_SET / AUDIO_SET on a darko Host, the stock fallback on a
    /// Glass Act Host, and the Mac's sound.
    let darko: DarkoViewerSession

    var fidelity: FidelityMode { darko.fidelityMode }

    // MARK: M2 extras (extras blueprint §2, §3, §4)

    /// The Mac's screens: All Screens and the trackpad's edge crossing.
    let multiScreen = MultiScreenModel()
    /// Mac Auto-Unlock for this session's Host (nil before its key is known).
    private(set) var autoUnlock: AutoUnlockController?
    /// Where Mac passwords are kept.
    let vault: any MacPasswordKeeping
    /// The window's app lock, for Auto-Unlock: its evaluated context while passed, and whether it is on
    /// (`RootRouter` sets both).
    @ObservationIgnored var appLockContext: () -> LAContext? = { nil }
    @ObservationIgnored var appLockOn: () -> Bool = { false }
    /// Per-Window Aa while a picked window streams: device points per Mac point; nil = Off (the Mac leaves the
    /// window alone).
    private(set) var windowAa: Double? = 1.0
    /// DEBUG launch fakes stand in for the Host's Per-Window Aa answers.
    private(set) var fakeWindowAaCaps: DarkoWindowAaCaps?
    private(set) var fakeWindowAaState: DarkoWindowAaState?
    /// The DEBUG launch fake's Privacy Curtain (`--darko-fake-curtain`) stands in for the Host's answers.
    private(set) var fakeCurtain: DarkoCurtainState?
    /// Tests: the Host key a test dial's unstarted controller stands for (`applyFake(configuredWithHostKey:)`), until
    /// the session ends.
    @ObservationIgnored private var fakeObservedHostKey: String?
    /// The Host key this dial's TLS handshake saw (nil: none yet).
    private var observedHostKey: String? { fakeObservedHostKey ?? controller?.observedHostFingerprint }
    @ObservationIgnored private var windowAaWork: Task<Void, Never>?
    @ObservationIgnored private var windowAaSeq: UInt16 = 0
    /// A WINDOW_AA_SET with `enabled` went out for the window now shared (Off then sends `enabled = 0`).
    @ObservationIgnored private var windowAaFitSent = false

    // MARK: Zero-VPN relay (transport blueprint §3.4)

    /// How this session reached its Mac.
    enum Route: Equatable {
        case direct(HostAddress.Kind)
        /// A nearby link: `.usb` or `.peerToPeer` (Direct Wireless).
        case link(PacketPathInfo.Kind)
        case relay
    }

    private(set) var route: Route?
    /// The session's path in words ("Direct · LAN", "Internet · Relayed (TLS 443)"), and its round trip.
    private(set) var pathLabel: String?
    private(set) var rttText: String?
    /// The Mac's full display width (HOST_DISPLAY), canvas pixels: the deck's speed and the cover's Mac size.
    private(set) var hostDisplayWidth: Int?
    /// The picture's touch and the deck send their scrolls with phases (INPUT kind 8): the Host's HELLO offered them
    /// (`ViewerController.sendsScrollPhases`). Read as the picture arrives and with the throughput, as the width is.
    private(set) var sendsScrollPhases = false
    /// The device's network as `PathMonitor` last saw it.
    private(set) var network: NetworkSnapshot?
    /// The saved Mac this dial is for (its relay settings and every address), while `directoryDial` is its.
    @ObservationIgnored private var dialRecord: HostRecordV1?
    @ObservationIgnored private var selectorTask: Task<Void, Never>?
    /// The relay's ICE session for this dial (the controller owns its path; closed again at the end, with `bye`).
    @ObservationIgnored private var iceSession: ICESession?
    /// Watches the device's network (nil in tests). Cancelled with the model.
    nonisolated private let pathMonitor: PathMonitor?
    /// Redials since this dial's first address, on the first pass through a saved Mac's addresses (Carbon #6).
    @ObservationIgnored private var rotationsThisPass = 0
    /// The panel's refresh rate (the canvas's screen), for the sound.
    @ObservationIgnored private var displayRefreshHz: Double = 60
    /// The Single Window picker is up before any picture: the Mac sends none meanwhile (Carbon A.6).
    @ObservationIgnored private var contentPausedForPicker = false
    /// Held input on this device's side (the deck, the keys): the presentation lifts it.
    @ObservationIgnored var onReleaseHeldInput: (() -> Void)?

    // MARK: M3: Picture in Picture, the Mac's menus, the Privacy Curtain, nearby links

    /// This window's Picture in Picture.
    let pip: DarkoPictureInPicture
    /// The usual background path, waiting `PiPPolicy.startSettle` for AVKit to start Picture in Picture.
    @ObservationIgnored private var backgroundSettle: DispatchWorkItem?
    /// Picture in Picture ended in the background: the session ends after `PiPPolicy.endSettle` unless it came back.
    @ObservationIgnored private var pipEndSettle: DispatchWorkItem?
    /// The session's Mac menus (the Menus button, the iPad's menu bar).
    let menus: DarkoMenuSource
    /// The Privacy Curtain as this device last asked for it (the Host's answer is `darko.curtainState`).
    private(set) var curtainWanted = false
    @ObservationIgnored private var curtainSeq: UInt16 = 0
    /// Carries a manual Privacy Curtain choice across same-Mac redials (USB move-up, warm-relay failover, reconnect),
    /// and prevents re-raising after `.takenBack` at the Mac.
    @ObservationIgnored private var curtainMemory = CurtainRedialMemory()
    /// The device's nearby links: USB listings, Direct Wireless rows (nil in tests without Bonjour).
    let directLinks: DirectLinks?
    /// When a session on another path moves up to a USB cable.
    @ObservationIgnored private var upgrade = LinkUpgradePolicy()
    @ObservationIgnored private var upgradeWake: Timer?
    /// A link dial's candidate and its warm relay, until its session is ready.
    @ObservationIgnored private var linkStandby = LinkStandby<LinkCandidate, ConnectionPathSelector.Selection>()
    /// A nearby Mac chosen on a link (listed on a cable, or a Direct Wireless row): `connect()` dials it over that
    /// link while it is listed and not refused.
    @ObservationIgnored private var linkDial: LinkDial?
    /// A Direct Wireless row of a saved Mac was chosen: its path selection includes Direct Wireless.
    @ObservationIgnored private var nearbyRequested = false
    /// This dial is a Direct Wireless row's (a pairing window, or a Mac saved with no address): `host` is the Mac's
    /// Bonjour name, never an address, so it goes into no Recent, no pinned address and no saved address.
    @ObservationIgnored private(set) var linkOnlyDial = false
    /// The video decoders this dial offered (a warm relay's failover offers the same).
    @ObservationIgnored private var dialDecoders: ViewerVideoDecoders = .glassAct(av1: false)
    /// A failed link's warm relay, held while the saved Mac's remaining direct addresses are tried first
    /// (`raceRemainingDirect`); discarded (`bye`) when one answers or the dial ends.
    @ObservationIgnored private var heldStandby: ConnectionPathSelector.Selection?

    private struct LinkDial {
        var name: String
        var host: String
        var port: UInt16
        /// A Direct Wireless row (nil: a Nearby Mac's wired listing).
        var row: DirectRow?
        /// Only this link reaches the Mac: `host` is its Bonjour name, not an address (a Direct Wireless row).
        var isLinkOnly: Bool { row != nil }
    }

    /// The relay is on for this device (`RelayDefaults.relayEnabledKey`, unset: on).
    var relayEnabledOnDevice: Bool {
        services.defaults.object(forKey: RelayDefaults.relayEnabledKey) == nil
            || services.defaults.bool(forKey: RelayDefaults.relayEnabledKey)
    }

    /// The defaults this model keeps its settings in (Auto-Unlock's switches too).
    var settingsDefaults: UserDefaults { services.defaults }

    // MARK: Session

    private(set) var controller: ViewerController?
    /// The canvas, once the first picture has arrived.
    private(set) var grid: TileGrid?
    /// Bumped when the canvas is reconfigured in session (a new grid).
    private(set) var gridGeneration = 0
    /// What the host says is wrong with its screen (HOST_NOTICE), if anything.
    private(set) var hostNotice: String?
    /// The Mac's last HOST_NOTICE code (the cover screen opens the keyboard over a locked Mac).
    private(set) var hostNoticeCode: UInt8 = HostNotice.none
    /// Display choice (§4.10): the Mac's displays, for the Source menu.
    private(set) var displayPicker = DisplayPicker()
    /// "4.2 Mbps · 60 fps (HEVC)", refreshed while the session runs.
    private(set) var throughput: String?
    var screenScale: CGFloat = 2

    /// The one door to the Mac (DuoDerived): open only while the picture is live and the app unlocked and in front.
    let inputGate = InputGate()
    /// The only sender of geometry requests.
    let geometryGuard = GeometryGuard()
    /// Single Window (§4.10).
    private(set) var windowFlow = SingleWindowFlow()
    /// The host's windows while the picker is up (nil: no picker).
    private(set) var windowChoices: [WireWindow]?
    /// The shared window's app and title (Single Window), for the audio label and the info sheet.
    private(set) var sharedWindowApp: String?
    private(set) var sharedWindowTitle: String?
    /// The display Source to go back to if the Single Window picker is cancelled mid-session.
    private var sourceBeforeWindow: SourceSelection?

    /// The app's host directory, shared by every window (CloudKit under `DARKO_CLOUDKIT`, this device only otherwise).
    let directory: HostDirectoryModel
    /// A directory pin that differs from this device's, waiting for the person's confirmation.
    var pinConflict: PinConflict?

    /// The app lock holds the session (nothing connects, redials or takes input while locked). Locked until the
    /// window's `AppLock` first reports (`RootRouter`'s initial `onChange`), so a launch `--connect` can never dial
    /// ahead of it: with the lock off, that first report opens it.
    private(set) var locked = true
    /// The scene is in front (input and the picture pause otherwise).
    private(set) var sceneActive = true

    static let log = Logger(subsystem: "app.darko-display.viewer", category: "ios")
    private var identity: SecIdentity?
    private(set) var viewerFingerprint = ""
    /// The window started this model (`start()`): its identity, browses, watches and network monitor are up.
    @ObservationIgnored private(set) var started = false
    /// This device's identity was looked for (`loadIdentityIfNeeded`), once.
    @ObservationIgnored private var identityLoaded = false
    /// `init` is restoring the saved choices: nothing is written back meanwhile.
    @ObservationIgnored private var restoring = false
    private let knownHosts: KnownHosts
    private let services: Services
    private var dialHost = ""
    private var dialPort: UInt16 = 0
    /// The key this dial pins ("" = trust on first use).
    private(set) var dialPin = ""
    /// A saved Mac's Connect: its addresses in turn, all pinned to its key (nil: an address typed, chosen nearby or
    /// from Recent).
    private(set) var directoryDial: DirectoryDial?
    /// The fidelity mode this dial was made in: only that dial's own HELLO redials by itself.
    @ObservationIgnored private var dialFidelity: FidelityMode = .default
    /// Stock Hosts this model already redialed without video by itself (address keys): once each, so never a loop.
    @ObservationIgnored private var tileOnlyRedials: Set<String> = []
    /// Bumped at every dial and every end: a watch on an older dial's darko session does nothing.
    @ObservationIgnored private var dialGeneration = 0
    private var trustingOnFirstUse = false
    /// `dialPin` is the Host key entered on the connect screen (not a saved Mac's, nor a remembered one): remembered
    /// once a session proves it.
    private var dialPinIsEnteredKey = false
    private var askedHowToJoin = false
    private var signInGeneration = 0
    private var reconnect = ReconnectPolicy()
    private var approvalWaitStarted: Date?
    private static let approvalWaitLimit: TimeInterval = 180
    private var pendingRedial: DispatchWorkItem?
    /// What the start of the session waits for (the handshake's canvas, then a picture in it): checked at every
    /// display refresh and at once on the Host's HELLO, one engine query at a time.
    @ObservationIgnored private var startupWait: StartupWait?
    @ObservationIgnored private var startupTicker: DisplayTicker?
    @ObservationIgnored private var pollInFlight = false
    private var throughputTimer: Timer?
    @ObservationIgnored private var aaWork: Task<Void, Never>?
    /// The app went to the background mid-session and the session ended there (or a redial came due while locked):
    /// dial again once the app is in front and unlocked.
    private(set) var resumeOnForeground = false
    /// `--connect` at launch while the lock was up: dial once it opens.
    private var connectWhenUnlocked = false
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// Tests: called instead of building a `ViewerController` (return true to stop there). Counts dials.
    @ObservationIgnored var dialHook: ((_ host: String, _ port: UInt16) -> Bool)?
    /// Every dial this model made (tests read it).
    private(set) var dialCount = 0

    static var deviceName: String { UIDevice.current.name }

    /// `directory` is the app's one host directory, shared by every window (one sync engine over one store file).
    ///
    /// Nothing here reaches outside the model or reads another object's observable state (Fable 1.1): SwiftUI may run
    /// a window's initializers again and again for views it throws away, and an `init` that browsed, logged or read
    /// `DirectLinks` made the app's `WindowGroup` depend on each throwaway (rebuilt every 3 s, two `NWBrowser`s
    /// leaked each time). Everything live starts in `start()`, once, as the window appears.
    init(directory: HostDirectoryModel, services: Services = .live) {
        self.services = services
        knownHosts = services.knownHosts ?? KnownHosts.shared(url: services.knownHostsURL)
        self.directory = directory
        vault = services.vault ?? MacPasswordVault.shared
        pathMonitor = services.monitorsNetwork ? PathMonitor() : nil
        let d = services.defaults.dictionary(forKey: Self.defaultsKey) ?? [:]
        let fidelity = (d["fidelity"] as? Int).flatMap { FidelityMode(rawValue: UInt8(clamping: $0)) } ?? .default
        let audioSource = (d["audioSource"] as? Int).flatMap { AudioRequestSource(rawValue: UInt8(clamping: $0)) }
            ?? .followSharedContent
        darko = DarkoViewerSession(fidelityMode: fidelity, audioEnabled: d["audio"] as? Bool ?? true,
                                   audioSource: audioSource, av1Available: VTRegionDecoder.canDecodeAV1)
        pip = DarkoPictureInPicture(hub: services.pipHub ?? .shared, defaults: services.defaults,
                                    live: services.livePictureInPicture)
        menus = DarkoMenuSource()
        directLinks = services.browsesNearby || services.keepsIdleDirectLinks
            ? DirectLinks(defaults: services.defaults) : nil
        restore(d)
        // The model's own parts, wired to each other (nothing outside it starts here). The directory starts syncing
        // once the app is in front and unlocked (`resume()`), never behind the lock.
        wireDarko()
        wireMultiScreen()
        wirePiP()
    }

    deinit { pathMonitor?.cancel() }

    /// The window appeared: this device's identity, the Bonjour browses (`NearbyHosts`, `DirectLinks`), the nearby
    /// links' watches over the directory and the listings, and the network monitor start, once. Never from `init`
    /// (see there). A window closed and opened again restarts only its nearby links (`windowOpened`).
    func start() {
        guard !started else { return }
        started = true
        loadIdentityIfNeeded()
        if services.browsesNearby {
            nearby.start()
            directLinks?.start()
        }
        watchSavedHostsForLinks()
        watchLinks()
        pathMonitor?.start { [weak self] snapshot in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.networkChanged(snapshot) }
            }
        }
    }

    /// This device's identity (the Keychain's, or the file's in a build without the entitlement), looked for once:
    /// at `start()`, or before a dial or the log's header if they come first.
    private func loadIdentityIfNeeded() {
        guard !identityLoaded else { return }
        identityLoaded = true
        guard services.loadsIdentity else { return }
        do {
            let (identity, source) = try QUICIdentity.loadForApp(directory: AppPaths.dataDirectory,
                                                                 name: "viewer-identity", commonName: "darko-viewer")
            self.identity = identity
            viewerFingerprint = try QUICIdentity.fingerprint(of: identity)
            note("viewer key \(QUICIdentity.keyString(viewerFingerprint)) (\(source.description))")
        } catch {
            note("identity error: \(error)")
            notice = .init(kind: .problem, title: "This device has no identity",
                           text: "Macs will refuse it. Restart Darko and try again.")
        }
    }

    /// One log for the app: its header names the first window's size.
    private static var headerWritten = false

    /// The window's first size: the log's header names it as this device's display.
    func noteScreen(size: CGSize, scale: CGFloat) {
        screenScale = scale
        guard !Self.headerWritten else { return }
        Self.headerWritten = true
        SessionLog.shared.writeHeader(arguments: CommandLine.arguments,
                                      displays: ["\(Int(size.width))x\(Int(size.height))@\(Int(scale))x"])
        loadIdentityIfNeeded() // the next line names this device's key
        SessionLog.shared.write("identity", "viewer_fp=\(viewerFingerprint)")
    }

    var trimmedHost: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }
    var displayName: String {
        nearby.hosts.first { $0.host == trimmedHost }?.name
            ?? directory.hosts.first { $0.addrs.contains { $0.host == trimmedHost } }?.name
            ?? trimmedHost
    }

    private func note(_ text: String) {
        Self.log.notice("\(text, privacy: .public)")
        SessionLog.shared.text("status", text)
    }

    /// Scriptable runs (the Simulator, demos, UI tests): `--host H [--port P] [--fingerprint F]
    /// [--source fit|scale|native|window] [--view fit|follow] [--fidelity hybrid|strict|compressed] --connect`.
    /// While the app lock is up, `--connect` waits for it to open.
    func applyLaunchArguments(_ args: [String]) {
        guard !Self.launchArgumentsApplied else { return } // the first window only
        Self.launchArgumentsApplied = true
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        if let h = value("--host") { host = h }
        if let p = value("--port") { port = p }
        if let f = value("--fingerprint") { hostKey = f }
        switch value("--source") {
        case "fit": chooseSource(.display(.fitted(aa: aa)))
        case "scale": chooseSource(.display(.physical(displayID: nil, sizing: .scaleToFit)))
        case "native": chooseSource(.display(.physical(displayID: nil, sizing: .native)))
        case "window": chooseSource(.window(id: nil))
        default: break
        }
        switch value("--view") {
        case "fit": chooseView(.fit)
        case "follow": chooseView(.followPointer)
        default: break
        }
        switch value("--fidelity") {
        case "hybrid": setFidelity(.hybridAuto)
        case "strict": setFidelity(.strictLossless)
        case "compressed": setFidelity(.compressed)
        default: break
        }
        #if DEBUG
        LaunchFakes.apply(args, to: self)
        #endif
        if args.contains("--connect"), phase == .idle {
            if locked { connectWhenUnlocked = true } else { connect() }
        }
    }

    private static var launchArgumentsApplied = false

    // MARK: - Persistence

    private static let defaultsKey = "darko.ios.connect"

    /// `init`'s saved choices: assigned from locals (no observable read of the model while it is built) and never
    /// written back on the way (`av1`'s `didSet` would save a half-restored set).
    private func restore(_ d: [String: Any]) {
        restoring = true
        defer { restoring = false }
        host = d["host"] as? String ?? ""
        port = d["port"] as? String ?? "4433"
        recents = d["recents"] as? [String] ?? []
        av1 = d["av1"] as? Bool ?? false
        aa = AaScale.snapped(d["aa"] as? Double ?? AaScale.padDefault)
        var restoredSource: SourceSelection = .display(.fitted(aa: AaScale.padDefault))
        if let data = d["source"] as? Data, let s = try? JSONDecoder().decode(SourceSelection.self, from: data) {
            restoredSource = s
            sourceChosen = true
        }
        let restoredView = (d["view"] as? String).flatMap(ViewMode.init(rawValue:)) ?? .fit
        view = restoredView
        source = SourceViewRules.normalized(source: restoredSource, view: restoredView)
    }

    private func save() {
        guard !restoring else { return }
        var d: [String: Any] = [
            "host": host, "port": port, "recents": recents, "av1": av1, "aa": aa, "view": view.rawValue,
            "fidelity": Int(darko.fidelityMode.rawValue), "audio": darko.audioEnabled,
            "audioSource": Int(darko.audioSource.rawValue),
        ]
        if sourceChosen, let data = try? JSONEncoder().encode(persistableSource) { d["source"] = data }
        services.defaults.set(d, forKey: Self.defaultsKey)
    }

    /// A picked window doesn't outlive its session: the next dial asks again.
    private var persistableSource: SourceSelection {
        if case .window = source { return .window(id: nil) }
        return source
    }

    private func remember(_ address: String) {
        // Other windows may have added theirs since this one loaded.
        if let stored = services.defaults.dictionary(forKey: Self.defaultsKey)?["recents"] as? [String] {
            recents = stored
        }
        recents.removeAll { $0 == address }
        recents.insert(address, at: 0)
        if recents.count > 6 { recents.removeLast(recents.count - 6) }
    }

    func forgetRecent(_ address: String) {
        recents.removeAll { $0 == address }
        save()
    }

    func choose(_ nearbyHost: NearbyHost) {
        host = nearbyHost.host
        port = String(nearbyHost.port)
        hostKey = ""
        // Listed on a cable: dialed over USB while it stays listed (trust on first use as any nearby Mac).
        linkDial = isWired(nearbyHost) ? LinkDial(name: nearbyHost.name, host: nearbyHost.host, port: nearbyHost.port)
            : nil
        connect()
    }

    /// The nearby Mac is listed on a wired interface (USB): the Nearby card's "Wired" badge.
    func isWired(_ nearbyHost: NearbyHost) -> Bool {
        directLinks?.usbCandidate(for: nil, nearbyName: nearbyHost.name) != nil
    }

    /// A Direct Wireless row: a saved Mac's selection includes Direct Wireless; a Mac with its pairing window open
    /// is dialed over it (trust on first use, as any new nearby Mac).
    func choose(direct row: DirectRow) {
        switch row.match {
        case .saved(let fingerprint):
            let fp = HostRecordV1.canonicalFingerprint(fingerprint)
            guard let record = directory.hosts.first(where: { HostRecordV1.canonicalFingerprint($0.fp) == fp }) else {
                return
            }
            guard record.addrs.isEmpty else {
                nearbyRequested = true
                return connect(to: record)
            }
            // Saved from a Direct Wireless pairing, with no address: over this row, pinned to its saved key.
            directoryDial = nil
            dialRecord = nil
            applyPrefs(record.prefs)
            host = row.name
            port = "4433"
            hostKey = record.fp
            linkDial = LinkDial(name: row.name, host: row.name, port: 4433, row: row)
            connect()
        case .pairing:
            directoryDial = nil
            dialRecord = nil
            host = row.name
            port = "4433"
            hostKey = ""
            linkDial = LinkDial(name: row.name, host: row.name, port: 4433, row: row)
            connect()
        }
    }

    /// "Search Nearby" (Direct Wireless).
    func searchNearby() { directLinks?.searchNearby() }

    /// True when `host` is a valid IPv6 literal (with optional `%scope`), verified via `inet_pton(AF_INET6, ...)`.
    static func isIPv6Literal(_ host: String) -> Bool {
        let bare = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
        var addr = in6_addr()
        return bare.withCString { inet_pton(AF_INET6, $0, &addr) } == 1
    }

    /// Formats a dialed host and port as a Recent entry, bracketing IPv6 literals when a non-default port is present.
    static func formatRecent(host: String, port: UInt16) -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let bare = (trimmed.hasPrefix("[") && trimmed.hasSuffix("]"))
            ? String(trimmed.dropFirst().dropLast()) : trimmed
        if port == 4433 { return bare }
        return bare.contains(":") ? "[\(bare)]:\(port)" : "\(bare):\(port)"
    }

    /// Splits a Recent entry into `(host, port)`. Prefers an exact match against `knownEndpoints` or `knownHostKeys`
    /// (recovering ambiguous pre-upgrade unbracketed IPv6:port entries like `fd7a::1:8080`), then handles bracketed
    /// `[IPv6]:port`, valid bare IPv6, unambiguous pre-upgrade `ipv6:port` (e.g. `fd7a:115c:a1e0::1:57334` where the
    /// full string is invalid IPv6 and the prefix is valid IPv6), IPv4/hostname with optional `:port`, and default
    /// port `4433`.
    static func parseRecent(
        _ address: String,
        knownEndpoints: [(host: String, port: UInt16)] = [],
        knownHostKeys: [String] = []
    ) -> (host: String, port: String) {
        let s = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("["), let close = s.firstIndex(of: "]") {
            let inside = String(s[s.index(after: s.startIndex)..<close])
            let rest = s[s.index(after: close)...]
            if rest.hasPrefix(":"), rest.count > 1 {
                return (inside, String(rest.dropFirst()))
            }
            return (inside, "4433")
        }
        let lower = s.lowercased()
        for known in knownEndpoints {
            let bare = (known.host.hasPrefix("[") && known.host.hasSuffix("]"))
                ? String(known.host.dropFirst().dropLast()) : known.host
            if known.port == 4433, bare.lowercased() == lower {
                return (bare, "4433")
            }
            if "\(bare.lowercased()):\(known.port)" == lower {
                return (bare, String(known.port))
            }
        }
        // `KnownHosts` stores keys as `"\(host.lowercased()):\(port)"`.
        if let matched = knownHostKeys.first(where: { $0.lowercased() == lower }),
           let last = matched.lastIndex(of: ":") {
            let suffix = String(matched[matched.index(after: last)...])
            if let p = UInt16(suffix), p > 0 {
                return (String(matched[..<last]), suffix)
            }
        }
        if let first = s.firstIndex(of: ":") {
            let afterFirst = s.index(after: first)
            if s[afterFirst...].contains(":") {
                if isIPv6Literal(s) {
                    return (s, "4433")
                }
                if let last = s.lastIndex(of: ":") {
                    let prefix = String(s[..<last])
                    let suffix = String(s[s.index(after: last)...])
                    if let p = UInt16(suffix), p > 0, isIPv6Literal(prefix) {
                        return (prefix, suffix)
                    }
                }
                return (s, "4433")
            }
            return (String(s[..<first]), String(s[afterFirst...]))
        }
        return (s, "4433")
    }

    func choose(recent address: String) {
        let savedEndpoints = directory.hosts.flatMap(\.addrs).map { ($0.host, $0.port) }
        let knownKeys = knownHosts.all.map(\.key)
        let parsed = Self.parseRecent(address, knownEndpoints: savedEndpoints, knownHostKeys: knownKeys)
        host = parsed.host
        port = parsed.port
        if let p = UInt16(parsed.port), Self.formatRecent(host: parsed.host, port: p) != address {
            recents.removeAll { $0 == address }
        }
        hostKey = ""
        connect()
    }

    /// The first run's Source × View for a layout (Fit to Screen on the iPad and the Duo; Scale with Follow Pointer
    /// on a regular iPhone), unless the person has chosen.
    func applyLayoutDefaultsIfUnchosen(for layout: ClientLayout) {
        guard !sourceChosen, controller == nil else { return }
        let d = SourceViewRules.defaults(for: layout)
        if let fittedAa = d.source.aa { aa = fittedAa }
        source = d.source
        view = d.view
    }

    // MARK: - Source × View

    /// Aa is live: Fit to Screen on a Host with a virtual display, or a picked window on a Host that sizes windows
    /// (Per-Window Aa, extras blueprint §4.6).
    var aaEnabled: Bool {
        SourceViewRules.aaEnabled(source: source,
                                  hostSupportsVirtualDisplay: controller?.hostSupportsVirtualDisplay() ?? true,
                                  hostSupportsWindowAa: hostSupportsWindowAa)
    }

    /// The Host's Per-Window Aa: `.windowAa` in force and Accessibility granted on the Mac.
    var windowAaCaps: DarkoWindowAaCaps? { fakeWindowAaCaps ?? darko.windowAaCaps }
    var windowAaState: DarkoWindowAaState? { fakeWindowAaState ?? darko.windowAaState }
    var hostSupportsWindowAa: Bool {
        (fakeWindowAaCaps != nil || darko.hostFeatures.contains(.windowAa))
            && (windowAaCaps?.flags.contains(.accessibility) ?? false)
    }

    /// Off is on the window's ruler except where no scale is 1× (a window staged on the Mac's virtual display).
    var windowAaOffersOff: Bool {
        TextScale.offersOff(virtualDisplay: windowAaCaps?.flags.contains(.stageEnabled), streamingWindow: true,
                            onVirtualDisplay: windowAaState.map { $0.flags.contains(.staged) })
    }

    /// The window wouldn't go as small as Aa asked: "“App” can’t get smaller than W×H pt — shown at N×".
    var windowAaClampNotice: String? {
        guard source.isWindow, let state = windowAaState, state.flags.contains(.minClamped),
              state.actualWidth > 0, state.actualHeight > 0 else { return nil }
        let app = sharedWindowApp ?? "This window"
        let shown = min(pane.width / CGFloat(state.actualWidth), pane.height / CGFloat(state.actualHeight))
        return "“\(app)” can’t get smaller than \(state.actualWidth)×\(state.actualHeight) pt — shown at "
            + Self.times(Double(shown)) + "×"
    }

    /// 0.83 → "0.83", 1.0 → "1".
    static func times(_ value: Double) -> String {
        var text = String(format: "%.2f", (value * 100).rounded() / 100)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    var strictLossless: Bool { darko.fidelityMode == .strictLossless }

    /// Canvas pixels per Mac point (the cover's 1:1 math, G17): 2 on the virtual display, the shown display's own
    /// ratio for a physical one or a window.
    var canvasPxPerMacPt: CGFloat {
        if source.isFitted, controller?.hostSupportsVirtualDisplay() ?? true {
            return CoverWindow.canvasPxPerMacPt(virtualDisplay: true)
        }
        let displays = displayPicker.displays
        let shown = displays.first { $0.displayID == displayPicker.shownID } ?? displays.first { $0.isMain }
        return CoverWindow.canvasPxPerMacPt(virtualDisplay: false,
                                            pixelsPerPoint100: shown.map { Int($0.pixelsPerPoint100) }
                                                ?? (source.isWindow ? 200 : nil))
    }

    /// The person chose a Source. Leaving Single Window, or going to Native mid-session, needs a new connection;
    /// Fit to Screen and Scale switch live (RESIZE).
    func chooseSource(_ new: SourceSelection) {
        var new = new
        if case let .display(.fitted(a)) = new {
            aa = AaScale.snapped(a)
            new = .display(.fitted(aa: aa))
            if view == .followPointer { view = .fit } // Fit to Screen already fits the pane
        }
        if case .window = new { return chooseSingleWindow() }
        let leavingWindow = source.isWindow
        source = SourceViewRules.normalized(source: new, view: view)
        sourceChosen = true
        save()
        guard controller != nil else { return }
        if leavingWindow { return reconnectNow() }
        applyGeometry(reconnectIfNeeded: true)
    }

    /// The person chose a View (Follow Pointer moves Fit to Screen to Scale, which the virtual display can't follow).
    func chooseView(_ new: ViewMode) {
        view = new
        source = SourceViewRules.choosingView(new, source: source)
        sourceChosen = true
        save()
        if controller != nil { applyGeometry(reconnectIfNeeded: true) }
    }

    /// A monitor from the host's DISPLAY_LIST: Fit to Screen (which mirrors every display) moves to that display at
    /// Scale; a physical Source keeps its sizing.
    func pickMonitor(_ id: UInt32) {
        source = SourceViewRules.pickingMonitor(id, source: source)
        sourceChosen = true
        save()
        guard let controller else { return }
        applyGeometry(reconnectIfNeeded: true)
        controller.selectDisplay(id)
    }

    /// All Screens: that screen at the source's sizing (Fit to Screen moves to Scale), the pointer in its middle.
    func showScreen(_ id: UInt32) {
        source = SourceViewRules.pickingMonitor(id, source: source)
        sourceChosen = true
        save()
        if controller != nil { applyGeometry(reconnectIfNeeded: true) }
        _ = multiScreen.choose(id)
    }

    /// The Host showed another screen (DISPLAY_SELECTED, ok): it is the Source now, at the same sizing. No geometry
    /// is sent: the Host is already at the size asked for.
    private func screenShown(_ id: UInt32) {
        guard case let .display(.physical(current, sizing)) = source, current != id else { return }
        source = .display(.physical(displayID: id, sizing: sizing))
        sourceChosen = true
        save()
    }

    /// A screen choice for the multi-screen model: 0 asks for the list. False when nothing was sent.
    private func selectDisplay(_ id: UInt32, pointerAt point: (x: Int32, y: Int32)?) -> Bool {
        guard let controller else { return false }
        if id == 0 {
            controller.selectDisplay(0)
            return true
        }
        guard controller.hostSupportsDisplayList(), !controller.displaySelectPending(),
              controller.displayPicker.displays.contains(where: { $0.displayID == id }) else { return false }
        controller.selectDisplay(id, pointerAt: point)
        return true
    }

    /// Single Window: before a session, the next dial opens the picker; mid-session the host lists its windows now.
    func chooseSingleWindow() {
        if !source.isWindow { sourceBeforeWindow = source }
        source = .window(id: nil)
        sourceChosen = true
        save()
        guard let controller, phase == .inSession else { return }
        windowFlow.beginSession(singleWindow: true)
        let actions = windowFlow.sessionConfigured(hostSupportsWindowList: controller.hostSupportsWindowList())
        apply(actions)
    }

    /// Aa moved to a detent: Fit to Screen asks the Mac for pane ÷ Aa points at scale 2 (an in-place resize), after
    /// `AaScale.debounce` without another change.
    func setAa(_ value: Double) {
        let snapped = AaScale.snapped(value)
        guard snapped != aa || !source.isFitted else { return }
        aa = snapped
        if source.isFitted { source = .display(.fitted(aa: snapped)) }
        save()
        aaWork?.cancel()
        aaWork = Task { [weak self] in
            try? await Task.sleep(for: .seconds(AaScale.debounce))
            guard !Task.isCancelled, let self else { return }
            self.applyGeometry(reconnectIfNeeded: false)
        }
    }

    // MARK: Per-Window Aa (extras blueprint §4.6)

    /// Aa moved on a picked window's ruler (nil: Off): after `AaScale.debounce` without another change, the Mac
    /// sizes the window to pane ÷ Aa (`WINDOW_AA_SET`); Off ends the fit (`enabled = 0`, the window goes back).
    func setWindowAa(_ value: Double?) {
        let new = value.map(AaScale.snapped)
        guard new != windowAa else { return }
        let endsFit = TextScale.endsFit(from: windowAa, to: new)
        windowAa = new
        if endsFit { note("Per-Window Aa off: the window goes back to its own size") }
        scheduleWindowAa()
    }

    /// Sends the window's Aa after the debounce (also when the pane or the window changes).
    private func scheduleWindowAa() {
        guard source.isWindow else { return }
        windowAaWork?.cancel()
        windowAaWork = Task { [weak self] in
            try? await Task.sleep(for: .seconds(AaScale.debounce))
            guard !Task.isCancelled, let self else { return }
            self.sendWindowAa()
        }
    }

    private func sendWindowAa() {
        guard case let .window(id?) = source, hostSupportsWindowAa, pane.width > 0, pane.height > 0 else { return }
        let enabled = windowAa != nil
        guard enabled || windowAaFitSent else { return }
        windowAaSeq &+= 1
        let set = DarkoWindowAaSet(seq: windowAaSeq, windowID: id, enabled: enabled, aa: windowAa ?? 1,
                                   paneWidth: UInt16(clamping: Int(pane.width.rounded())),
                                   paneHeight: UInt16(clamping: Int(pane.height.rounded())))
        if darko.setWindowAa(set) {
            windowAaFitSent = enabled
            SessionLog.shared.write("window_aa", "window=\(id) enabled=\(enabled) aa=\(set.aa) pane=\(set.paneWidth)x\(set.paneHeight)")
        }
    }

    func setFidelity(_ mode: FidelityMode) {
        guard mode != darko.fidelityMode else { return }
        darko.fidelityMode = mode
        save()
        // Strict Lossless never sends Scale (a deliberate downscale): a physical Scale source asks for Native, which
        // only a new connection can apply.
        if controller != nil { applyGeometry(reconnectIfNeeded: true) }
    }

    func setAudioEnabled(_ on: Bool) {
        darko.audioEnabled = on
        save()
    }

    func setAudioSource(_ s: AudioRequestSource) {
        darko.audioSource = s
        save()
    }

    func setAudioMuted(_ on: Bool) { darko.audioMuted = on }

    /// The geometry this session would ask for now (nil: nothing, e.g. the cover's freeze or a single window).
    var currentGeometryRequest: GeometryRequest? {
        guard !geometryFrozen else { return nil }
        return GeometryPolicy.request(source: source, view: view, pane: pane, layout: layout,
                                      strictLossless: strictLossless)
    }

    /// The pane settled at a new size (rotation, a posture, Split View): Fit to Screen follows it.
    func paneSettled(_ size: CGSize) {
        // The layouts iOS makes for its snapshots while the picture shows only in Picture in Picture never resize
        // the Mac's capture (M3).
        guard size.width > 0, size.height > 0, !onlyInPiP else { return }
        pane = size
        guard phase == .inSession else { return }
        applyGeometry(reconnectIfNeeded: false)
        scheduleWindowAa()
    }

    /// The pane before a session (the connect screen measures the window): the handshake's geometry.
    func notePane(_ size: CGSize) {
        guard size.width > 0, size.height > 0, controller == nil else { return }
        pane = size
    }

    @discardableResult
    private func applyGeometry(reconnectIfNeeded: Bool) -> GeometryGuard.Outcome {
        guard !geometryFrozen, !onlyInPiP else { return .nothingToSend }
        let outcome = geometryGuard.update(source: source, view: view, pane: pane, layout: layout,
                                           strictLossless: strictLossless)
        switch outcome {
        case let .sentHandshake(g), let .sentResize(g):
            note("geometry request: mode \(g.mode) \(g.w)×\(g.h) @\(g.scale)x")
            SessionLog.shared.write("virtual_resize", "mode=\(g.mode) size=\(g.w)x\(g.h) scale=\(g.scale)")
        case .needsReconnect where reconnectIfNeeded && phase == .inSession:
            note("geometry needs a new connection")
            reconnectNow()
        default:
            break
        }
        return outcome
    }

    // MARK: - Connecting

    func connect() {
        guard controller == nil, selectorTask == nil else { return }
        pendingRedial?.cancel()
        pendingRedial = nil
        let host = trimmedHost
        guard !host.isEmpty else { return }
        guard let port = UInt16(port.trimmingCharacters(in: .whitespaces)), port > 0 else {
            notice = .init(kind: .problem, title: "Check the port", text: "Enter a port number from 1 to 65535.")
            return
        }
        // Anything but the saved Mac's current address and key (typed, nearby, Recent) is no longer its dial.
        if let d = directoryDial, !d.isDialing(host: host, port: port, fingerprint: hostKey) {
            directoryDial = nil
            dialRecord = nil
            nearbyRequested = false
        }
        // Nor is anything but the nearby Mac chosen on a link.
        if let l = linkDial, l.host != host || l.port != port { linkDial = nil }
        linkOnlyDial = linkDial?.isLinkOnly ?? false
        guard !locked else {
            // Never dial behind the lock: the unlock resumes it.
            resumeOnForeground = true
            return
        }
        // The dial presents this device's identity (normally loaded already, at `start()`).
        loadIdentityIfNeeded()
        let typed = hostKey.trimmingCharacters(in: .whitespaces)
        let fingerprint = typed.isEmpty ? (knownHosts.fingerprint(host: host, port: port) ?? "") : typed
        // Other spellings of this address hold different saved keys (an older Viewer's): never trust on first use,
        // never pick one (Wave 10B-2 review).
        if fingerprint.isEmpty, knownHosts.isConflicted(host: host, port: port) {
            notice = .init(kind: .problem, title: "Different keys are saved for \(host)",
                           text: "Enter its host key, or forget the keys you don’t trust in Settings.")
            return
        }
        trustingOnFirstUse = fingerprint.isEmpty
        dialHost = host
        dialPort = port
        dialPin = fingerprint
        // A saved Mac's key (its own dial, or a Direct Wireless row's) is pinned with the saved Mac, never here.
        dialPinIsEnteredKey = !typed.isEmpty && directoryDial == nil && !linkOnlyDial
        sessionName = directoryDial.flatMap { $0.name.isEmpty ? nil : $0.name } ?? displayName
        // A typed, nearby or Recent address goes into Recent as it is dialed. A saved Mac's goes in only once a
        // direct path to it works (`configured`): never an address the relay or a link stood in for. A Direct
        // Wireless row's Bonjour name is no address at all.
        if directoryDial == nil, !linkOnlyDial { remember(Self.formatRecent(host: host, port: port)) }
        save()
        notice = nil
        if phase == .idle { phase = .connecting }
        dialCount += 1
        if let dialHook, dialHook(host, port) { return }

        // A Host seen to be stock (this address or this key) gets no video offer in Strict Lossless; one never seen
        // is offered video, and its HELLO redials once without it if it turns out stock
        // (`onStockHostNeedsTileOnlyReconnect`).
        dialFidelity = darko.fidelityMode
        let speaksDarko = hostSpeaksDarko(host: host, port: port, fingerprint: fingerprint)
        let decoders = darko.videoDecoders(base: .glassAct(av1: av1), knownStockHost: speaksDarko.map { !$0 } ?? false)
        dialDecoders = decoders
        // A nearby Mac chosen on a link, still listed there and not refused: over that link (M3).
        if let link = linkCandidate() {
            note("connecting over \(Self.linkName(link.kind)) to “\(link.name)”…")
            let controller = ViewerController(path: NWPacketTransport.dial(link), fingerprint: fingerprint,
                                              identity: identity, videoDecoders: decoders, deviceName: Self.deviceName)
            linkStandby.adopt(link, standby: nil)?.discardStandbyRelay()
            return start(controller, route: .link(link.kind))
        }
        if linkDial?.row != nil {
            // A Direct Wireless row whose listing went (or was refused): it has no other address.
            let name = sessionName
            endSession()
            notice = .init(kind: .problem, title: "“\(name)” isn’t nearby any more",
                           text: "Keep this device close to the Mac with Wi-Fi on, then tap Search Nearby.")
            return
        }
        if let dial = pathDial() {
            return selectPath(record: dial.record, relay: dial.relay, decoders: decoders)
        }
        note(trustingOnFirstUse ? "connecting to a new host (trust on first use)…" : "connecting…")
        let controller = ViewerController(host: host, port: port, fingerprint: fingerprint, identity: identity,
                                          videoDecoders: decoders, deviceName: Self.deviceName)
        let kind = directoryDial?.current.kind ?? HostDirectoryModel.address(host: host, port: port).kind
        start(controller, route: .direct(kind))
    }

    /// Wires a dial's controller and starts it: its callbacks, the darko session (attached before `start()`), the
    /// extras, then the handshake geometry (it rides HELLO_OK, so it is set before `start()`, Carbon A.3).
    private func start(_ controller: ViewerController, route: Route) {
        // The Mac's clipboard text replaces this device's (`applyInboundClipboard` needs a pasteboard; the controller
        // has no other inbound hook). Nothing goes outward on its own: `shareableText()` is nil, so the controller's
        // 0.4 s tick only compares `changeCount`, which never prompts; Paste to Mac sends this device's text on a tap.
        let pasteboard = SessionPasteboard()
        pasteboard.holdsBack = { [weak self] in
            guard let self else { return true }
            return Self.holdsBackCopies(locked: self.locked, sceneActive: self.sceneActive, onlyInPiP: self.onlyInPiP)
        }
        controller.pasteboard = pasteboard
        curtainMemory.dialWillStart(hostKey: currentCurtainHostKey())
        curtainWanted = curtainMemory.wanted ?? false
        controller.onStatus = { text in
            Self.log.notice("\(text, privacy: .public)")
            SessionLog.shared.text("status", text)
        }
        controller.onConnectionFailed = { [weak self, weak controller] in
            guard let self, let controller, self.controller === controller else { return }
            self.handleConnectionFailure()
        }
        controller.onHostKeyChanged = { [weak self, weak controller] expected, presented in
            guard let self, let controller, self.controller === controller else { return }
            if Self.wrongKeyMeansAnotherMac(route: self.route, pinned: !self.dialPin.isEmpty,
                                            linkOnly: self.linkOnlyDial) {
                // A nearby listing proves nothing about which Mac it is (a cable's matched by name, say): another
                // Mac's key there is "not that Mac", so the link is refused and the dial goes on to its next path.
                // The direct paths keep "Key changed" for a pinned Mac's real change.
                self.note("another Mac answered on the nearby link: trying “\(self.sessionName)” another way")
                self.handleConnectionFailure(wrongKeyOnLink: true)
            } else {
                self.handleHostKeyChanged(expected: expected, presented: presented)
            }
        }
        controller.onHostEndedSession = { [weak self, weak controller] reason in
            guard let self, let controller, self.controller === controller else { return }
            SessionLog.shared.write("ended_by_host", "reason=\"\(reason)\"")
            let name = self.sessionName
            self.endSession()
            self.notice = .init(kind: .info, title: "Session ended", text: "“\(name)” ended the session: \(reason).")
        }
        controller.onIncompatibleHost = { [weak self, weak controller] version in
            guard let self, let controller, self.controller === controller else { return }
            self.handleIncompatibleHost(version)
        }
        controller.onHostNotice = { [weak self, weak controller] code in
            guard let self, let controller, self.controller === controller else { return }
            self.hostNoticeChanged(code)
        }
        controller.onGeometryChanged = { [weak self, weak controller] grid in
            guard let self, let controller, self.controller === controller else { return }
            self.geometryChanged(grid)
        }
        controller.onDisplayPickerChanged = { [weak self, weak controller] in
            guard let self, let controller, self.controller === controller else { return }
            self.displayPicker = controller.displayPicker
        }
        controller.onDisplayList = { [weak self, weak controller] displays in
            guard let self, let controller, self.controller === controller else { return }
            self.multiScreen.displayListArrived(displays)
        }
        controller.onDisplaySelected = { [weak self, weak controller] answer in
            guard let self, let controller, self.controller === controller else { return }
            self.multiScreen.displaySelected(answer)
        }
        controller.onWindowList = { [weak self, weak controller] windows in
            guard let self, let controller, self.controller === controller,
                  self.windowFlow.receivedWindowList() else { return }
            self.windowChoices = windows
            // The window picker covers Picture in Picture.
            self.pip.refresh()
        }
        // Set before `attach`, which chains it: the sound's away and the route badge follow the packet path.
        controller.onPathChange = { [weak self, weak controller] _ in
            guard let self, let controller, self.controller === controller else { return }
            self.pathChanged()
        }
        windowFlow.beginSession(singleWindow: source.isWindow)
        controller.singleWindow = windowFlow.userChoseSingleWindow
        // QUALITY at the handshake: the stock-host fallback's floor and motion for the mode (a darko Host gets
        // FIDELITY_SET as well, from the session).
        let fallback = StockHostFallbackPolicy.fallback(for: darko.fidelityMode, av1Available: darko.av1Available)
        controller.setQualityPrefs(floor: Int(fallback.qualityFloor), motionPreference: fallback.motionPreference)
        // The path decides the sound's away (Carbon B.2): never the scene, which is `setSceneActive`.
        darko.attach(to: controller)
        darko.setSceneActive(sceneActive)
        darko.setDisplayRefresh(displayRefreshHz)
        self.controller = controller
        self.route = route
        multiScreen.sessionEnded()
        geometryGuard.sink = controller
        geometryGuard.beginSession()
        dialGeneration += 1
        watchDarko(dialGeneration)
        pathChanged()

        // Handshake geometry: rides HELLO_OK, before any pixels, so it is asked for before the dial starts.
        applyGeometry(reconnectIfNeeded: false)
        if services.startsControllers { controller.start() }
        startWaiting(for: .configuredCanvas)
        directLinks?.setConnected(true)
        pip.refresh()
    }

    // MARK: The Zero-VPN relay (transport blueprint §3.4)

    /// A saved Mac's dial through the path selector: its record (with the dial's usable addresses) and the relay to
    /// race them with. Nil for a typed or nearby address, with the relay off or unconfigured, or without a key.
    private func relayDial() -> (record: HostRecordV1, relay: RelayDialConfiguration)? {
        guard var record = dialRecord, let dial = directoryDial,
              HostRecordV1.canonicalFingerprint(record.fp) == dial.fingerprint, let identity,
              let signer = try? SecIdentityRelaySigner(identity: identity) else { return nil }
        record.addrs = dial.addresses
        guard let relay = RelayDialConfiguration(record: record, signer: signer, deviceName: Self.deviceName,
                                                 defaults: services.defaults) else { return nil }
        return (record, relay)
    }

    /// A saved Mac's dial through the path selector (M3): with its relay, or without one when a nearby link may
    /// carry it (listed on a cable now, or Direct Wireless remembered for it or asked for). Nil: the plain dial.
    private func pathDial() -> (record: HostRecordV1, relay: RelayDialConfiguration?)? {
        if let dial = relayDial() { return (dial.record, dial.relay) }
        guard let links = directLinks, var record = dialRecord, let dial = directoryDial,
              HostRecordV1.canonicalFingerprint(record.fp) == dial.fingerprint else { return nil }
        record.addrs = dial.addresses
        let usb = links.usbCandidate(for: record, nearbyName: nil) != nil
        let nearby = nearbyRequested || links.isRememberedP2P(fp: record.fp) || links.askedNearby
        return usb || nearby ? (record, nil) : nil
    }

    /// The link `linkDial` names, while it is listed and not refused.
    private func linkCandidate() -> LinkCandidate? {
        guard let dial = linkDial, let links = directLinks else { return nil }
        if let row = dial.row {
            guard let c = links.candidate(for: row), !links.isRefused(c) else { return nil }
            return c
        }
        return links.usbCandidate(for: nil, nearbyName: dial.name)
    }

    static func linkName(_ kind: PacketPathInfo.Kind) -> String {
        kind == .usb ? "USB" : kind == .peerToPeer ? "Direct Wireless" : "a nearby link"
    }

    /// Races the saved Mac's direct addresses (LAN, then Tailscale) with a pre-warmed ICE session from t0, and
    /// dials whichever wins (`ViewerController(host:)` or `ViewerController(path:)`); the unused ICE session sends
    /// `bye`, so its relay credentials are revoked.
    private func selectPath(record: HostRecordV1, relay: RelayDialConfiguration?, decoders: ViewerVideoDecoders) {
        note(relay == nil ? "finding a path to “\(sessionName)”: its addresses and nearby links…"
                          : "finding a path to “\(sessionName)”: its addresses, and the relay…")
        SessionLog.shared.write("path_select", "addresses=\(record.addrs.count)")
        dialGeneration += 1
        let generation = dialGeneration
        let identity = self.identity
        let network = self.network ?? pathMonitor?.current
        let links = directLinks
        let nearby: Bool? = nearbyRequested ? true : nil
        selectorTask = Task { [weak self] in
            let selection = await ConnectionPathSelector.makeController(
                record: record, identity: identity, network: network, relay: relay, links: links, nearby: nearby,
                deviceName: Self.deviceName, videoDecoders: decoders)
            guard let self else {
                Self.drop(selection)
                return
            }
            self.pathSelected(selection, generation: generation)
        }
    }

    /// A selection nobody will start: its relay (or a link's warm one) goes with `bye`.
    private static func drop(_ selection: ConnectionPathSelector.Selection?) {
        switch selection?.route {
        case let .relay(ice)?: ice.close()
        case .link?: selection?.discardStandbyRelay()
        case .direct?, nil: break
        }
    }

    private func pathSelected(_ selection: ConnectionPathSelector.Selection?, generation: Int) {
        // Cancelled or superseded meanwhile: drop what won (a newer dial's own selection is left alone).
        guard generation == dialGeneration else { return Self.drop(selection) }
        selectorTask = nil
        guard controller == nil, !locked, sceneActive else {
            // The app left (or the lock came up) meanwhile: drop what won, and select again on the return.
            Self.drop(selection)
            if !locked, !sceneActive { resumeOnForeground = true }
            return
        }
        guard let selection else {
            // Every address and the relay were tried: back off and try again (nothing to rotate, nothing to ask).
            note("no path to “\(sessionName)”")
            return continueAfterFailure(code: nil, wasInSession: false, reason: "no address or relay answered")
        }
        switch selection.route {
        case let .direct(address):
            if var dial = directoryDial, dial.select(address) {
                directoryDial = dial
                host = address.host
                port = String(address.port)
            }
            dialHost = address.host
            dialPort = address.port
            note("path: \(address.host):\(address.port) (\(address.kind.rawValue))")
            start(selection.controller, route: .direct(address.kind))
        case let .link(candidate):
            // The relay that was already connected stays warm until the link's session is ready.
            linkStandby.adopt(candidate, standby: selection.standbyRelay == nil ? nil : selection)?
                .discardStandbyRelay()
            note("path: \(Self.linkName(candidate.kind)) to “\(candidate.name)”"
                 + (selection.standbyRelay == nil ? "" : " (the relay kept warm until it is up)"))
            start(selection.controller, route: .link(candidate.kind))
        case let .relay(ice):
            iceSession = ice
            note("path: the Zero-VPN relay")
            start(selection.controller, route: .relay)
        }
    }

    /// The packet path changed (an ICE pair re-selected, a relay took over), or a dial started: the sound's away
    /// (WAN, Tailscale, ICE or relayed), the badge, Auto-Unlock's relayed rule.
    private func pathChanged() {
        guard let controller else { return }
        applyPath(controller.pathInfo)
    }

    /// The badge, the sound's away and Auto-Unlock's relayed rule for the packet path `info` under this dial's
    /// route: USB is home ("Direct · USB"), Direct Wireless away ("Direct · P2P Wi-Fi"), as the path's kind says.
    func applyPath(_ info: PacketPathInfo) {
        let kind: HostAddress.Kind? = if case let .direct(k)? = route { k } else { nil }
        darko.setAway(DarkoViewerSession.isAwayPath(info) || (kind.map { $0 != .lan } ?? false))
        pathLabel = RelayPathLabel.text(for: info, directKind: kind, directHost: dialHost)
        autoUnlock?.path = info.route == .relayed ? .relayed : .direct
    }

    /// The device's network changed (500 ms debounce, interfaces or status): a saved Mac's session on a path that
    /// may be gone (Wi-Fi ↔ cellular) is torn down and its path selected again at once (the Host's lock grace
    /// covers it).
    private func networkChanged(_ snapshot: NetworkSnapshot) {
        let previous = network
        network = snapshot
        guard let previous, Self.networkChangeNeedsNewPath(route: route, dialing: selectorTask != nil,
                                                           from: previous, to: snapshot),
              directoryDial != nil, controller != nil || selectorTask != nil else { return }
        note("the network changed: choosing a path to “\(sessionName)” again")
        SessionLog.shared.write("path_reselect", "interfaces=\(snapshot.interfaces.count)")
        let name = sessionName
        endSession(keepWindowChoice: true)
        sessionName = name
        guard !locked, sceneActive else {
            resumeOnForeground = true
            return
        }
        phase = .reconnecting(attempt: 1)
        connect()
    }

    /// Whether a network change calls for a new path: the network is usable again and its interfaces changed, under
    /// a session (or a selection) that may have used the old ones. M3: a USB session's path is its cable's own, so
    /// only its wired interface going counts; otherwise a change that only adds or drops the wired interface keeps
    /// the path (a cable is `DirectLinks`' and `LinkUpgradePolicy`'s).
    nonisolated static func networkChangeNeedsNewPath(route: Route?, dialing: Bool, from old: NetworkSnapshot,
                                                      to new: NetworkSnapshot) -> Bool {
        guard route != nil || dialing else { return false }
        if route == .link(.usb) {
            return old.interfaces.contains(.wiredEthernet) && !new.interfaces.contains(.wiredEthernet)
        }
        let wired: Set<NetworkSnapshot.Interface> = [.wiredEthernet]
        guard new.status == .satisfied,
              old.interfaces.subtracting(wired) != new.interfaces.subtracting(wired) else { return false }
        return true
    }

    /// The canvas's screen: its refresh rate, for the sound.
    func noteDisplayRefresh(_ hz: Double) {
        guard hz > 0, hz != displayRefreshHz else { return }
        displayRefreshHz = hz
        darko.setDisplayRefresh(hz)
    }

    /// Connect to a directory entry: always with its pinned key (no trust on first use), at every address it was
    /// saved with (`DirectoryDial`: the one that last worked here, then LAN, Tailscale, MagicDNS). A different local
    /// pin for the first address is "Key changed", confirmed by the person first; another address pinned here to a
    /// different key is left out.
    func connect(to record: HostRecordV1) {
        let addresses = DirectoryDial.ordered(record.addrs, lastWorking: lastWorkingAddress(fingerprint: record.fp))
        guard let address = addresses.first else { return }
        let local = knownHosts.fingerprint(host: address.host, port: address.port)
        if case let .keyChanged(localFP, _) = HostDirectoryRules.checkPin(localFingerprint: local,
                                                                           directoryFingerprint: record.fp) {
            pinConflict = PinConflict(record: record, address: address, localFingerprint: localFP)
            return
        }
        for a in HostDirectoryRules.seedablePins(for: record, localPin: {
            self.knownHosts.fingerprint(host: $0.host, port: $0.port)
        }) {
            // Only where nothing is pinned in any spelling: keys that disagree across spellings (an older Viewer's)
            // stay for the person to settle; the dial still pins the directory's key.
            _ = try? knownHosts.seed(host: a.host, port: a.port, fingerprint: record.fp)
        }
        dial(record: record, addresses: addresses)
    }

    /// The person confirmed a changed key on this device: the directory's key replaces the local pin for that
    /// address, and the dial pins it (that address first, then the record's others).
    func confirmKeyChange() {
        guard let conflict = pinConflict else { return }
        pinConflict = nil
        // One write that replaces the address's key in every spelling (`remember`): never a forget, then a remember
        // that could fail and leave no pin. Not saved: nothing is dialed.
        do {
            try knownHosts.remember(host: conflict.address.host, port: conflict.address.port,
                                    fingerprint: conflict.record.fp)
        } catch {
            notice = .init(kind: .problem, title: "Couldn’t save the new key",
                           text: "\(conflict.address.host): \(error.localizedDescription)")
            return
        }
        // A changed key: the Mac's saved password is never typed for it (saved again once checked).
        forgetMacPassword(fingerprint: conflict.localFingerprint)
        forgetMacPassword(fingerprint: conflict.record.fp)
        note("key for \(conflict.address.pinKey) replaced by the synced one, confirmed on this device")
        let others = DirectoryDial.ordered(conflict.record.addrs,
                                           lastWorking: lastWorkingAddress(fingerprint: conflict.record.fp))
            .filter { $0.pinKey != conflict.address.pinKey }
        dial(record: conflict.record, addresses: [conflict.address] + others)
    }

    func cancelKeyChange() { pinConflict = nil }

    /// The record's prefs, then its addresses: every one but those pinned on this device to another key.
    private func dial(record: HostRecordV1, addresses: [HostAddress]) {
        let usable = addresses.filter { a in
            let local = knownHosts.fingerprint(host: a.host, port: a.port)
            if case .keyChanged = HostDirectoryRules.checkPin(localFingerprint: local, directoryFingerprint: record.fp) {
                return false
            }
            return true
        }
        applyPrefs(record.prefs)
        connect(addresses: usable, fingerprint: record.fp, name: record.name, record: record)
    }

    /// Dials a saved Mac at `addresses` in that order, every one pinned to `fingerprint` (never trust on first use):
    /// the first now; a dial that never reaches the Mac goes to the next (wrapping) at the redial, for as long as the
    /// redial budget lasts. The address that works goes first next time.
    /// `record`: the saved Mac's directory entry, whose relay settings the path selector reads (nil: direct only).
    func connect(addresses: [HostAddress], fingerprint: String, name: String, record: HostRecordV1? = nil) {
        guard controller == nil, selectorTask == nil,
              let dial = DirectoryDial(fingerprint: fingerprint, name: name, addresses: addresses) else { return }
        directoryDial = dial
        dialRecord = record
        rotationsThisPass = 0
        host = dial.current.host
        port = String(dial.current.port)
        hostKey = dial.fingerprint
        connect()
    }

    /// The dial at the current address never reached the Mac: the next saved address, with the same pinned key, at
    /// the next dial. False when there's no other address to try.
    @discardableResult
    func rotateDirectoryAddress() -> Bool {
        guard var dial = directoryDial, dial.addresses.count > 1 else { return false }
        let next = dial.advance()
        directoryDial = dial
        host = next.host
        port = String(next.port)
        hostKey = dial.fingerprint
        note("no answer at \(dialHost):\(dialPort); trying \(next.host):\(next.port) (\(next.kind.rawValue))")
        SessionLog.shared.write("next_address", "kind=\(next.kind.rawValue) index=\(dial.index)")
        connectHint = "Trying “\(sessionName)” \(DirectoryDial.route(next))…"
        return true
    }

    // MARK: Addresses and Hosts remembered on this device

    private static let workingAddressKey = "darko.ios.workingAddress"
    private static let hostKindKey = "darko.ios.hostSpeaksDarko"

    /// The `pinKey` of the address a saved Mac (by key) last connected at on this device.
    func lastWorkingAddress(fingerprint: String) -> String? {
        services.defaults.dictionary(forKey: Self.workingAddressKey)?[HostRecordV1.canonicalFingerprint(fingerprint)]
            as? String
    }

    private func rememberWorkingAddress(_ address: HostAddress, fingerprint: String) {
        let fp = HostRecordV1.canonicalFingerprint(fingerprint)
        var known = services.defaults.dictionary(forKey: Self.workingAddressKey) ?? [:]
        guard known[fp] as? String != address.pinKey else { return }
        known[fp] = address.pinKey
        services.defaults.set(known, forKey: Self.workingAddressKey)
    }

    private func forgetWorkingAddress(fingerprint: String) {
        let fp = HostRecordV1.canonicalFingerprint(fingerprint)
        var known = services.defaults.dictionary(forKey: Self.workingAddressKey) ?? [:]
        guard known[fp] != nil else { return }
        known[fp] = nil
        services.defaults.set(known, forKey: Self.workingAddressKey)
    }

    /// What the Host at this address, or with this key, said at its last HELLO: true for darko-display's extension,
    /// false for a stock Glass Act Host, nil when never seen.
    func hostSpeaksDarko(host: String, port: UInt16, fingerprint: String) -> Bool? {
        let known = services.defaults.dictionary(forKey: Self.hostKindKey) ?? [:]
        let fp = HostRecordV1.canonicalFingerprint(fingerprint)
        return known[KnownHosts.key(host: host, port: port)] as? Bool ?? (fp.isEmpty ? nil : known["fp:" + fp] as? Bool)
    }

    private func noteHost(speaksDarko: Bool) {
        var known = services.defaults.dictionary(forKey: Self.hostKindKey) ?? [:]
        // A Direct Wireless row's "host" is a Bonjour name: only its key is remembered.
        var keys: [String] = linkOnlyDial ? [] : [KnownHosts.key(host: dialHost, port: dialPort)]
        let fp = HostRecordV1.canonicalFingerprint(observedHostKey ?? dialPin)
        if !fp.isEmpty { keys.append("fp:" + fp) }
        guard keys.contains(where: { known[$0] as? Bool != speaksDarko }) else { return }
        for key in keys { known[key] = speaksDarko }
        services.defaults.set(known, forKey: Self.hostKindKey)
    }

    // MARK: The dial's darko session

    /// Watches this dial's darko session: its HELLO (the Host is remembered as darko or stock, Strict Lossless's
    /// first dial to an unknown stock Host redials once without video, the canvas is checked at once), and the
    /// hidden picture (input waits for it).
    private func watchDarko(_ generation: Int) {
        withObservationTracking {
            _ = darko.hostCapsKnown
            _ = darko.hostSupportsDarko
            _ = darko.activeFeatures
            _ = darko.shouldBlockInput
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.darkoChanged(generation) }
            }
        }
    }

    private func darkoChanged(_ generation: Int) {
        guard generation == dialGeneration, controller != nil else { return }
        if darko.hostCapsKnown {
            noteHost(speaksDarko: darko.hostSupportsDarko)
            // The HELLO may have configured the canvas: check now rather than at the next refresh.
            readinessTick()
            autoUnlockSessionReady()
        }
        syncInputGate()
        // M3: the Mac's menus once `.menuBar` is in force; the curtain the saved Mac asks for once
        // `.privacyCurtain` is; the picture may have shown (Strict Lossless's first exact keyframe).
        menus.featuresChanged(menuBar: darko.activeFeatures.contains(.menuBar))
        raiseCurtainOnConnectIfAsked()
        pip.refresh()
        watchDarko(generation)
    }

    /// darko's Strict Lossless dial to a stock Host that streams video: dial again offering none (lossless tiles
    /// only; `videoDecoders` gives none for the next dial). Once per Host: never a loop.
    private func stockHostNeedsTileOnlyReconnect() {
        guard controller != nil, dialFidelity == .strictLossless else { return }
        let key = KnownHosts.key(host: dialHost, port: dialPort)
        guard !tileOnlyRedials.contains(key) else { return }
        tileOnlyRedials.insert(key)
        noteHost(speaksDarko: false)
        note("stock Glass Act Host in Strict Lossless: reconnecting once without video (lossless tiles only)")
        SessionLog.shared.write("stock_tile_only_redial", "host=\(key)")
        reconnectNow()
    }

    /// The darko session's callbacks, once: the stock Host's redial, Auto-Unlock's LOCK_STATE / UNLOCK_RESULT, the
    /// overview's state and snapshots, Per-Window Aa's caps; its log lines into the session log (as the Mac
    /// Viewer's), and the input the shut gate drops (Wave 11: counted there, a click logged as it happens).
    private func wireDarko() {
        darko.onLog = { line in SessionLog.shared.text("darko", line) }
        inputGate.onDropped = { [weak self] kind, b in self?.darko.noteAppInputDropped(kind: kind, b: b) }
        darko.onStockHostNeedsTileOnlyReconnect = { [weak self] in self?.stockHostNeedsTileOnlyReconnect() }
        darko.onLockState = { [weak self] state in
            self?.autoUnlock?.lockStateArrived(state)
            // A locked Mac covers Picture in Picture (`pipConditions.covered`).
            self?.pip.refresh()
        }
        darko.onUnlockResult = { [weak self] result in self?.autoUnlock?.unlockResultArrived(result) }
        darko.onOverviewState = { [weak self] state in self?.multiScreen.overviewStateArrived(state) }
        darko.onOverviewThumb = { [weak self] thumb in self?.multiScreen.overviewThumbArrived(thumb) }
        darko.onWindowAaCaps = { [weak self] caps in
            guard let self else { return }
            self.multiScreen.stageDisplayID = caps.stageDisplayID
            self.scheduleWindowAa()
        }
        // M3: the Mac's menus over this session's MENUBAR_REQUEST / MENUBAR_INVOKE, and curtain state.
        darko.onMenuBarTree = { [weak self] tree in self?.menus.treeArrived(tree) }
        darko.onMenuBarResult = { [weak self] result in self?.menus.resultArrived(result) }
        darko.onCurtainState = { [weak self] state in
            self?.curtainStateArrived(state)
            self?.pip.refresh()
        }
        // Behind the app lock the Mac's menus are neither asked for nor pressed (the menu bar shows none either).
        menus.wire = DarkoMenuSource.Wire(
            request: { [weak self] request in
                guard let self, !self.locked else { return false }
                return self.darko.sendMenuBarRequest(request)
            },
            invoke: { [weak self] invoke in
                guard let self, !self.locked else { return false }
                return self.darko.sendMenuBarInvoke(invoke)
            },
            pausedReason: { [weak self] in
                guard let self else { return nil }
                return self.locked ? "Darko is locked." : self.darko.inputLeasePauseReason
            })
    }

    /// The multi-screen model's way to the Host.
    private func wireMultiScreen() {
        multiScreen.selectDisplay = { [weak self] id, point in self?.selectDisplay(id, pointerAt: point) ?? false }
        multiScreen.requestOverview = { [weak self] request in self?.darko.requestOverview(request) ?? false }
        multiScreen.cancelOverview = { [weak self] in _ = self?.darko.cancelOverview() }
        multiScreen.supportsOverview = { [weak self] in self?.darko.activeFeatures.contains(.overview) ?? false }
        multiScreen.edgeCrossingAvailable = { [weak self] in
            guard let self else { return false }
            return SourceViewRules.edgeCrossingAvailable(source: self.source, layout: self.layout)
                && self.inputGate.isOpen
        }
        multiScreen.onShown = { [weak self] id in self?.screenShown(id) }
    }

    /// Input follows the picture: shut while it is hidden (a stock Host's first exact keyframe, or a tile-only
    /// redial on its way), open once it shows (if the rest allows).
    private func syncInputGate() {
        if darko.shouldBlockInput {
            guard inputGate.isOpen else { return }
            inputGate.close()
            controller?.releaseHeldInput()
        } else {
            openInputIfAllowed()
        }
    }

    /// A directory entry's display choices follow the Host to this device.
    private func applyPrefs(_ prefs: HostPrefs) {
        if let f = prefs.fidelity.flatMap(FidelityMode.init(rawValue:)) { darko.fidelityMode = f }
        if let a = prefs.audio { darko.audioEnabled = a }
        if let a = prefs.aa { aa = AaScale.snapped(a) }
        if let v = prefs.view {
            view = v == "follow" ? .followPointer : .fit
        }
        switch prefs.source {
        case "window"?: source = .window(id: nil)
        case "display"?: if source.isWindow { source = .display(.fitted(aa: aa)) }
        default: break
        }
        if case .display(.fitted) = source { source = .display(.fitted(aa: aa)) }
        source = SourceViewRules.normalized(source: source, view: view)
        save()
    }

    private var currentPrefs: HostPrefs {
        HostPrefs(source: source.isWindow ? "window" : "display", view: view == .followPointer ? "follow" : "fit",
                  fidelity: darko.fidelityMode.rawValue, aa: aa, audio: darko.audioEnabled)
    }

    // MARK: The start of a session

    /// What the start of a session waits for.
    private enum StartupWait { case configuredCanvas, picture }

    /// Waits for `wait`: checked now, then at every display refresh (the first moment a picture could show) and on
    /// the Host's HELLO, never on a fixed timer. One engine query is in flight at a time.
    private func startWaiting(for wait: StartupWait) {
        startupWait = wait
        if startupTicker == nil { startupTicker = DisplayTicker { [weak self] in self?.readinessTick() } }
        readinessTick()
    }

    private func stopWaiting() {
        startupWait = nil
        startupTicker?.invalidate()
        startupTicker = nil
    }

    /// One look at the engine (on its queue, answered on main) for what the start is waiting for.
    private func readinessTick() {
        guard let wait = startupWait, !pollInFlight, let controller else { return }
        pollInFlight = true
        switch wait {
        case .configuredCanvas:
            controller.configuredGrid { [weak self] grid in
                guard let self else { return }
                self.pollInFlight = false
                guard grid != nil, self.controller === controller, self.startupWait == .configuredCanvas else { return }
                self.configured()
            }
        case .picture:
            controller.hasPicture { [weak self] ready in
                guard let self else { return }
                self.pollInFlight = false
                guard ready, self.controller === controller, self.startupWait == .picture,
                      let grid = controller.configuredGrid() else { return }
                self.pictureArrived(grid)
            }
        }
    }

    /// The handshake finished: wait for a picture before showing it, so the screen never sits black. Single Window
    /// asks the host for its windows first.
    private func configured() {
        let isAutoReconnect: Bool = {
            if case .reconnecting = phase { return true }
            return reconnect.attempts > 0
        }()
        approvalWaitStarted = nil
        linkReady()
        reconnect.sessionEstablished()
        rotationsThisPass = 0
        // Auto-Unlock is keyed by the pin this dial made (before a first use's key is remembered below).
        startAutoUnlock(trustOnFirstUse: trustingOnFirstUse)
        rememberHostKeyIfNew()
        recordVerifiedHost(restoringRemoved: !isAutoReconnect)
        // Only a direct path is a saved address that worked: the relay or a link standing in for the addresses says
        // nothing about them (the first address would otherwise jump the queue, and go into Recent, every time).
        if let dial = directoryDial, case .direct? = route {
            rememberWorkingAddress(dial.current, fingerprint: dial.fingerprint)
            remember(Self.formatRecent(host: dial.current.host, port: dial.current.port))
            save()
        }
        geometryGuard.sessionStarted()
        stopWaiting()
        phase = .loadingPicture
        let supportsWindowList = controller?.hostSupportsWindowList() == true
        if windowFlow.userChoseSingleWindow, windowFlow.selectedWindowID == 0, !supportsWindowList,
           windowFlow.hostNotice != HostNotice.screenLocked {
            note("host did not offer window list — showing full display")
        }
        apply(windowFlow.sessionConfigured(hostSupportsWindowList: supportsWindowList))
    }

    private func apply(_ actions: [SingleWindowFlow.Action]) {
        controller?.singleWindow = windowFlow.sharingSingleWindow || windowFlow.awaitingUnlockForPicker
        for action in actions {
            switch action {
            case let .updateBanner(banner):
                switch banner {
                case .sessionOffScreen?:
                    hostNotice = "This Mac switched to another user, so its screen can’t be shared right now."
                case .unlockToChooseWindow?:
                    hostNotice = "This Mac is locked. Unlock it to choose a window."
                case nil:
                    hostNotice = nil
                }
            case .closeWindowPicker:
                windowChoices = nil
            case .requestWindowList:
                note("loading window list…")
                if phase != .inSession { phase = .choosingWindow }
                controller?.requestWindowList()
            case .presentFullDisplay:
                if phase != .inSession { startWaiting(for: .picture) }
            case .presentPickedWindow:
                if phase != .inSession { startWaiting(for: .picture) }
            }
        }
    }

    /// The first picture is in the canvas: show the session.
    private func pictureArrived(_ grid: TileGrid) {
        stopWaiting()
        self.grid = grid
        gridGeneration += 1
        phase = .inSession
        connectHint = nil
        // The screen stays awake for a live session, never behind the app lock (Carbon B.7).
        holdsAwake = !locked
        hostDisplayWidth = currentHostDisplayWidth
        sendsScrollPhases = controller?.sendsScrollPhases ?? false
        SessionLog.shared.write("presenting", "canvas=\(grid.width)x\(grid.height)")
        openInputIfAllowed()
        startThroughput()
        // The pane may have settled while the picture was on its way.
        applyGeometry(reconnectIfNeeded: false)
        pip.refresh()
    }

    private func geometryChanged(_ grid: TileGrid) {
        if phase == .inSession {
            self.grid = grid
            gridGeneration += 1
        } else if let action = windowFlow.receivedGeometryChanged(canvasOpen: false) {
            apply([action])
        }
    }

    /// The gate opens only with a live picture (shown, not hidden until a stock Host's first exact keyframe),
    /// unlocked, in front. A new session first lifts any modifier a crash may have left down on the Mac
    /// (`ConnectRelease`).
    private func openInputIfAllowed() {
        guard let controller, phase == .inSession, !locked, sceneActive, !darko.shouldBlockInput else { return }
        let fresh = !inputGate.isOpen
        inputGate.open(to: controller)
        if fresh { ConnectRelease.send(to: controller) }
    }

    private func startThroughput() {
        throughputTimer?.invalidate()
        throughputTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let controller = self.controller else { return }
                controller.bandwidthSummary { [weak self] line in self?.throughput = line }
                self.rttText = controller.transportRTTMedianUS.map { Self.milliseconds(Double($0) / 1000) }
                let width = self.currentHostDisplayWidth
                if self.hostDisplayWidth != width { self.hostDisplayWidth = width }
                if self.sendsScrollPhases != controller.sendsScrollPhases {
                    self.sendsScrollPhases = controller.sendsScrollPhases
                }
            }
        }
    }

    /// The Mac's display width (HOST_DISPLAY) for the deck and the cover, while a display is shared: a picked
    /// window's canvas is the window, so the Mac display's width last reported would size it wrongly.
    private var currentHostDisplayWidth: Int? {
        source.isWindow ? nil : controller?.hostDisplaySize?.width
    }

    /// "12.3 ms".
    static func milliseconds(_ ms: Double) -> String { String(format: ms < 10 ? "%.1f ms" : "%.0f ms", ms) }

    /// The glass-to-glass median, labelled for what it is: the time above the path's own minimum.
    var processingDelayText: String? { controller?.glassToGlassMedianMS().map { Self.milliseconds($0) } }

    private func rememberHostKeyIfNew() {
        if dialPinIsEnteredKey, let presented = observedHostKey {
            return rememberEnteredHostKey(presented)
        }
        guard trustingOnFirstUse, let presented = observedHostKey else { return }
        trustingOnFirstUse = false
        // A Direct Wireless pairing's "host" is the Mac's Bonjour name: the key is kept with the saved Mac
        // (`recordVerifiedHost`), never pinned to a name that isn't an address.
        guard !linkOnlyDial else { return }
        do {
            try knownHosts.remember(host: dialHost, port: dialPort, fingerprint: presented)
            note("trusted new host key \(presented) for \(dialHost):\(dialPort)")
        } catch {
            note("couldn't remember the host key: \(error.localizedDescription)")
        }
    }

    /// The session proved the Host key the person entered: it's pinned for this address unless another key is saved
    /// there (replacing that is the person's call: Forget Saved Key), and once it is, the field is cleared, so the
    /// next address typed isn't dialed with this Mac's key.
    private func rememberEnteredHostKey(_ presented: String) {
        do {
            guard try knownHosts.rememberEntered(host: dialHost, port: dialPort, fingerprint: presented) else {
                return note("another key is saved for \(dialHost):\(dialPort): kept, and the host key entered stays")
            }
        } catch {
            return note("couldn't remember the host key: \(error.localizedDescription)")
        }
        note("remembered the host key entered for \(dialHost):\(dialPort)")
        if QUICIdentity.normalize(hostKey) == QUICIdentity.normalize(presented) { hostKey = "" }
    }

    /// A verified key (pinned, or just trusted on first use) goes into the host directory with this address; another
    /// entry listing the address under a different key is surfaced ("Key changed"), never replaced.
    private func recordVerifiedHost(restoringRemoved: Bool = true) {
        let presented = observedHostKey ?? ""
        let fp = presented.isEmpty ? dialPin : presented
        guard !fp.isEmpty else { return }
        // A saved Mac's address as it was saved (its kind kept); a typed one by its look; none for a Direct Wireless
        // pairing (the Mac's Bonjour name is no address: it is saved with its key alone).
        let address: HostAddress? = linkOnlyDial ? nil
            : directoryDial.map(\.current) ?? HostDirectoryModel.address(host: dialHost, port: dialPort)
        let conflicts = directory.recordConnection(fingerprint: fp, name: sessionName, address: address,
                                                   prefs: currentPrefs, restoringRemoved: restoringRemoved)
        if let other = conflicts.first {
            notice = .init(kind: .problem, title: "Key changed",
                           text: "“\(other.name)” is saved in My Hosts with a different key for "
                               + "\(address?.host ?? dialHost), so this Mac wasn’t saved there. Check which Mac "
                               + "this is; to save it, remove “\(other.name)” from My Hosts and connect again.")
        }
    }

    /// The person asked for it, or a Source change needs it: a fresh connection with the current choices.
    func reconnectNow() {
        guard controller != nil || phase != .idle else { return }
        let name = sessionName
        note("reconnecting to apply a change")
        endSession(keepWindowChoice: true)
        sessionName = name
        connect()
    }

    // MARK: - Ending

    func cancel() {
        note("cancelled")
        endSession()
    }

    func disconnect() {
        guard controller != nil else { return }
        note("disconnected by the user")
        endSession()
    }

    private func endSession(keepWindowChoice: Bool = false) {
        pendingRedial?.cancel(); pendingRedial = nil
        selectorTask?.cancel(); selectorTask = nil
        // A failed link's warm relay, held while its remaining direct addresses were tried: `bye`.
        heldStandby?.discardStandbyRelay(); heldStandby = nil
        backgroundSettle?.cancel(); backgroundSettle = nil
        pipEndSettle?.cancel(); pipEndSettle = nil
        upgradeWake?.invalidate(); upgradeWake = nil
        // A link dial cancelled or superseded: its warm relay goes (`bye`).
        linkStandby.cancelled()?.discardStandbyRelay()
        stopWaiting()
        dialGeneration += 1
        throughputTimer?.invalidate(); throughputTimer = nil
        aaWork?.cancel(); aaWork = nil
        windowAaWork?.cancel(); windowAaWork = nil
        windowAaFitSent = false
        inputGate.close()
        onReleaseHeldInput?()
        controller?.releaseHeldInput()
        darko.detach()
        controller?.stop()
        controller = nil
        fakeObservedHostKey = nil
        closeICE()
        autoUnlock?.sessionEnded()
        multiScreen.sessionEnded()
        route = nil
        pathLabel = nil
        rttText = nil
        hostDisplayWidth = nil
        sendsScrollPhases = false
        contentPausedForPicker = false
        geometryGuard.beginSession()
        grid = nil
        hostNotice = nil
        hostNoticeCode = HostNotice.none
        displayPicker = DisplayPicker()
        throughput = nil
        reconnect.reset()
        approvalWaitStarted = nil
        askedHowToJoin = false
        signInGeneration += 1
        signInPassword = ""
        signInError = nil
        signInBusy = false
        connectHint = nil
        windowChoices = nil
        if !keepWindowChoice {
            windowFlow.reset() // the next Connect re-picks a window
            sharedWindowApp = nil
            sharedWindowTitle = nil
        }
        phase = .idle
        holdsAwake = false
        menus.disconnected()
        curtainMemory.sessionEnded(keepChoice: keepWindowChoice)
        curtainWanted = curtainMemory.wanted ?? false
        directLinks?.setConnected(false)
        // Picture in Picture ends with the session (and lets the audio session go).
        pip.end(.sessionEnded)
    }

    /// The window is up (again): its nearby links browse (a no-op while they already do).
    func windowOpened() {
        start()
        // Closed and opened again: `windowClosed` stopped the nearby links (starting twice is a no-op).
        if services.browsesNearby { directLinks?.start() }
    }

    /// The window went away (closed in the app switcher): so does its session, and its nearby links stop browsing
    /// (Bonjour and Direct Wireless). Upstream's `NearbyHosts` has no stop: its browse goes with this model.
    func windowClosed() {
        endBackgroundTask()
        defer { directLinks?.stop() }
        guard controller != nil || phase != .idle else { return }
        note("window closed")
        endSession()
    }

    /// Another Mac was chosen while this one's session (or dial) is up (the cover's host list): this one ends
    /// first, so the new dial isn't refused for the session in the way.
    func endForSwitch() {
        guard controller != nil || phase != .idle || selectorTask != nil else { return }
        note("switching to another Mac")
        endSession()
    }

    /// Windows in a session keep the screen awake; the last one out lets it sleep again.
    private static var awakeHolders = 0
    /// This window keeps the screen awake: a picture shows and the app lock is open (Carbon B.7). Internal set for
    /// the tests (the session sets it on the picture, the lock and the end).
    @ObservationIgnored var holdsAwake = false {
        didSet {
            guard holdsAwake != oldValue else { return }
            Self.awakeHolders += holdsAwake ? 1 : -1
            UIApplication.shared.isIdleTimerDisabled = Self.awakeHolders > 0
        }
    }

    // MARK: - Single Window picker

    func pickWindow(_ id: UInt32) {
        guard let windows = windowChoices else { return }
        windowChoices = nil
        windowFlow.pickedWindow(id)
        controller?.singleWindow = windowFlow.sharingSingleWindow || windowFlow.awaitingUnlockForPicker
        let picked = windows.first { $0.windowID == id }
        sharedWindowApp = picked.map { $0.appName.isEmpty ? "Window" : $0.appName }
        sharedWindowTitle = picked?.title
        source = .window(id: id)
        // The canvas is the window now: the Mac display's width no longer sizes anything.
        hostDisplayWidth = nil
        sourceChosen = true
        save()
        // The log names the window by its number only: never its app or its title (they say what's on the Mac).
        note("sharing window \(id)…")
        if phase != .inSession { phase = .loadingPicture }
        controller?.selectWindow(id)
        windowAaFitSent = false
        scheduleWindowAa()
    }

    func cancelWindowPicker() {
        guard windowChoices != nil else { return }
        windowChoices = nil
        windowFlow.cancelledPicker()
        if phase == .inSession {
            // Still sharing the whole display: back to the display Source it was.
            windowFlow.beginSession(singleWindow: false)
            controller?.singleWindow = false
            source = sourceBeforeWindow ?? .display(.fitted(aa: aa))
            save()
        } else {
            cancel()
        }
    }

    private func hostNoticeChanged(_ code: UInt8) {
        hostNoticeCode = code
        defer { pip.refresh() }
        autoUnlock?.screenLockNoticeArrived(locked: code == HostNotice.screenLocked)
        switch code {
        case HostNotice.sessionOffScreen, HostNotice.screenLocked, HostNotice.none:
            apply(windowFlow.receivedHostNotice(code, canvasOpen: phase == .inSession))
        default:
            break // a newer host's notice this viewer doesn't know
        }
    }

    // MARK: - Failures

    /// The session failed or dropped (or never came up). `wrongKeyOnLink`: a pinned dial over a nearby link met
    /// another Mac's key there (`wrongKeyMeansAnotherMac`): that link is refused like any link that failed, and the
    /// dial goes on to its next path, never "Key changed" (and, with no key of this Mac seen, nothing to ask).
    private func handleConnectionFailure(wrongKeyOnLink: Bool = false) {
        guard let failed = controller else { return }
        let wasInSession = phase == .inSession
        // A link that failed before its session was ready is refused (so the redial doesn't loop on it); with a relay
        // kept warm beside it, the saved Mac's remaining direct addresses are tried first, then that relay (M3).
        let failedRoute = route
        let linkFailure = linkStandby.failed()
        let awaitingApproval = !wrongKeyOnLink && failed.lastFailureAwaitsApproval && !wasInSession
        // A redial can fail before the host's key is seen, without a code; while its user is still deciding, the
        // code is the one shown.
        let code = awaitingApproval ? failed.verificationCode() : phase.approvalCode
        // Another Mac's key is no answer from this one: the dial moves on as if nothing answered.
        let presentedKey = wrongKeyOnLink ? nil : failed.observedHostFingerprint
        let reason = wrongKeyOnLink ? "another Mac answered on the link" : failed.lastFailureReason
        stopWaiting()
        dialGeneration += 1
        throughputTimer?.invalidate(); throughputTimer = nil
        inputGate.close()
        onReleaseHeldInput?()
        darko.detach()
        failed.stop()
        controller = nil
        // Not connected any more: Direct Wireless may browse again (`NearbyPolicy` stops it while connected).
        directLinks?.setConnected(false)
        closeICE()
        autoUnlock?.sessionEnded()
        multiScreen.sessionEnded()
        route = nil
        pathLabel = nil
        rttText = nil
        sendsScrollPhases = false
        contentPausedForPicker = false
        windowAaFitSent = false
        geometryGuard.beginSession()
        windowFlow.connectionLost()
        windowChoices = nil
        menus.disconnected()
        if let linkFailure, case let .link(kind)? = failedRoute {
            if !wrongKeyOnLink,
               Self.linkAnsweredAwaitingApproval(wasInSession: wasInSession, awaitingApproval: awaitingApproval,
                                                 presentedKey: presentedKey) {
                // The Mac answered on the link with its key and is asking its user (ApprovalAlert): the link works,
                // so it isn't refused, and the approval redial comes back to it.
                SessionLog.shared.write("link_awaiting_approval", "kind=\(kind.rawValue)")
                selectionDiscard(linkFailure.standby)
            } else {
                directLinks?.refuse(linkFailure.candidate)
                // A move up to the cable that didn't come up: no other for a while (the normal plan, without it).
                if kind == .usb { upgrade.moveFailed(at: .now) }
                SessionLog.shared.write("link_failed",
                                        "kind=\(kind.rawValue) wrong_key=\(wrongKeyOnLink) reason=\"\(reason)\"")
                if failOverFromLink(kind: kind, standby: linkFailure.standby, wasInSession: wasInSession,
                                    reason: reason) {
                    return
                }
            }
        }
        pip.end(.sessionEnded)
        dialFailed(code: code, presentedKey: presentedKey, wasInSession: wasInSession, reason: reason)
    }

    /// Whether another Mac's key, met by a pinned dial (`onHostKeyChanged`), means "not that Mac" rather than "Key
    /// changed": over a nearby link (USB, Direct Wireless) its listing proves nothing about which Mac it is (a cable
    /// matched by name, an AWDL peer), so the link is refused and the dial goes on. Direct, Tailscale and relay dials
    /// reach the pinned Mac's own address or room: a different key there is the real alert. So is a Direct Wireless
    /// row dialed on its own (`linkOnly`: it has no other path, and its pin is that row's own).
    nonisolated static func wrongKeyMeansAnotherMac(route: Route?, pinned: Bool, linkOnly: Bool) -> Bool {
        guard pinned, !linkOnly, case .link? = route else { return false }
        return true
    }

    /// What follows a nearby link that failed before its session was ready (after it is refused).
    enum LinkFailover: Equatable {
        /// The saved Mac's remaining direct addresses (LAN, Tailscale, MagicDNS), raced now; the warm relay after.
        case directFirst
        /// The relay kept warm beside the link takes the session at once.
        case standby
        /// No warm relay: the normal redial (its plan no longer has the refused link).
        case redial
    }

    /// The order after a failed link: a warm relay waits until the direct addresses the plan had after the link
    /// have had their turn (a LAN or Tailscale path beats the relay); without one, the normal redial.
    nonisolated static func linkFailover(remainingDirect: Int, warmStandby: Bool) -> LinkFailover {
        guard warmStandby else { return .redial }
        return remainingDirect > 0 ? .directFirst : .standby
    }

    /// The direct addresses a plan tries after its `kind` link step (`ConnectionPathSelector.plan`): after USB,
    /// every address (LAN, then Tailscale and the rest); after Direct Wireless, those after the LAN ones. Empty for
    /// a kind the plan has no step for.
    nonisolated static func directAddresses(after kind: PacketPathInfo.Kind, addresses: [HostAddress],
                                            network: NetworkSnapshot?) -> [HostAddress] {
        let steps = ConnectionPathSelector.plan(addresses: addresses, network: network, usb: kind == .usb,
                                                nearby: kind == .peerToPeer)
        guard let at = steps.firstIndex(where: { step in
            if case let .link(link) = step { return link.kind == kind }
            return false
        }) else { return [] }
        return steps[(at + 1)...].compactMap { step -> HostAddress? in
            if case let .address(direct) = step { return direct.address }
            return nil
        }
    }

    /// This dial's saved Mac's direct addresses still to try after its failed `kind` link.
    private func remainingDirectAddresses(after kind: PacketPathInfo.Kind) -> [HostAddress] {
        guard let dial = directoryDial, dialRecord != nil, !linkOnlyDial else { return [] }
        return Self.directAddresses(after: kind, addresses: dial.addresses, network: network ?? pathMonitor?.current)
    }

    /// A refused link's way on: its remaining direct addresses first (with the warm relay held), the warm relay
    /// itself, or (false) the normal redial, the warm relay gone.
    private func failOverFromLink(kind: PacketPathInfo.Kind, standby: ConnectionPathSelector.Selection?,
                                  wasInSession: Bool, reason: String) -> Bool {
        let warm = standby?.standbyRelay != nil
        let remaining = warm ? remainingDirectAddresses(after: kind) : []
        switch Self.linkFailover(remainingDirect: remaining.count, warmStandby: warm) {
        case .directFirst:
            raceRemainingDirect(remaining, standby: standby, kind: kind, wasInSession: wasInSession, reason: reason)
            return true
        case .standby:
            if let standby, startStandby(standby, kind: kind) { return true }
            return false
        case .redial:
            selectionDiscard(standby)
            return false
        }
    }

    /// Races `addresses` (pinned sign-in queries, the selector's direct steps) while the warm relay waits: the first
    /// that answers takes the session; if none does, the relay does (or, with it gone, the normal failure path).
    private func raceRemainingDirect(_ addresses: [HostAddress], standby: ConnectionPathSelector.Selection?,
                                     kind: PacketPathInfo.Kind, wasInSession: Bool, reason: String) {
        note("\(Self.linkName(kind)) didn’t come up: trying “\(sessionName)” at its other addresses "
             + "(the relay kept warm)")
        SessionLog.shared.write("link_failover_direct", "kind=\(kind.rawValue) addresses=\(addresses.count)")
        heldStandby = standby
        let steps = ConnectionPathSelector.directPlan(addresses: addresses, network: nil)
        let racers = ConnectionPathSelector.viewerRacers(hostFingerprint: dialPin, deviceName: Self.deviceName,
                                                         relay: nil)
        dialGeneration += 1
        let generation = dialGeneration
        selectorTask = Task { [weak self] in
            let outcome = await ConnectionPathSelector.select(plan: steps, racers: racers)
            self?.remainingDirectFinished(outcome, generation: generation, kind: kind, wasInSession: wasInSession,
                                         reason: reason)
        }
    }

    private func remainingDirectFinished(_ outcome: ConnectionPathSelector.Outcome<HostAddress, ICESession>,
                                         generation: Int, kind: PacketPathInfo.Kind, wasInSession: Bool,
                                         reason: String) {
        // Superseded (cancelled, a new dial): `endSession` already sent the held relay `bye`.
        guard generation == dialGeneration else { return }
        selectorTask = nil
        let standby = heldStandby
        heldStandby = nil
        guard controller == nil, !locked, sceneActive else {
            standby?.discardStandbyRelay()
            if controller == nil, !locked, !sceneActive { resumeOnForeground = true }
            return
        }
        if case let .direct(address, _) = outcome {
            standby?.discardStandbyRelay()
            if var dial = directoryDial, dial.select(address) {
                directoryDial = dial
                host = address.host
                port = String(address.port)
            }
            dialHost = address.host
            dialPort = address.port
            note("path: \(address.host):\(address.port) (\(address.kind.rawValue))")
            let controller = ViewerController(host: address.host, port: address.port, fingerprint: dialPin,
                                              identity: identity, videoDecoders: dialDecoders,
                                              deviceName: Self.deviceName)
            return start(controller, route: .direct(address.kind))
        }
        if let standby, startStandby(standby, kind: kind) { return }
        pip.end(.sessionEnded)
        dialFailed(code: nil, presentedKey: nil, wasInSession: wasInSession, reason: reason)
    }

    /// The relay kept warm beside a failed link takes the session at once (no signaling again). False when its path
    /// has ended meanwhile or aged past the Host's attach window (it is closed, `bye`).
    private func startStandby(_ selection: ConnectionPathSelector.Selection, kind: PacketPathInfo.Kind) -> Bool {
        guard let standby = selection.standbyRelay else {
            selection.discardStandbyRelay()
            return false
        }
        if let connectedAt = standby.connectedAt,
           ContinuousClock.now - connectedAt > ConnectionPathSelector.maxPrewarmAge {
            selection.discardStandbyRelay()
            return false
        }
        guard let fallback = selection.standbyController(fingerprint: dialPin, identity: identity,
                                                         videoDecoders: dialDecoders, deviceName: Self.deviceName)
        else {
            selection.discardStandbyRelay()
            return false
        }
        note("\(Self.linkName(kind)) didn’t come up: the relay kept warm takes the session")
        SessionLog.shared.write("link_failover_relay", "kind=\(kind.rawValue)")
        iceSession = standby
        start(fallback, route: .relay)
        return true
    }

    private func selectionDiscard(_ selection: ConnectionPathSelector.Selection?) {
        selection?.discardStandbyRelay()
    }

    /// A link that failed before its session was ready, but reached the Mac (its key was seen) while the Mac's user
    /// is still deciding: no refusal (DirectLinks' 60 s would abort the 1 s approval redial on that link).
    nonisolated static func linkAnsweredAwaitingApproval(wasInSession: Bool, awaitingApproval: Bool,
                                                         presentedKey: String?) -> Bool {
        !wasInSession && (awaitingApproval || presentedKey != nil)
    }

    /// After a failed dial or a lost session (the controller is gone): a saved Mac's address that never answered
    /// (no key seen, no approval pending) gives way to its next saved address at once, with the same pinned key, and
    /// asking how to join waits for an address that answers; otherwise as upstream: ask how new viewers join once
    /// per Connect, then redial (bounded). Internal for the tests.
    ///
    /// Carbon #6: while the dial is still on its first pass through the saved addresses, the next one is dialed at
    /// once, without spending the redial budget (only a full pass that found nothing backs off). Carbon A.7: a pinned
    /// dial that never saw a key has nothing to ask (the 5 s sign-in query would only time out at that address).
    func dialFailed(code: String?, presentedKey: String?, wasInSession: Bool, reason: String) {
        let unanswered = code == nil && presentedKey == nil
        let firstPass = unanswered && !wasInSession
            && rotationsThisPass < max(0, (directoryDial?.addresses.count ?? 0) - 1)
        let movedOn = unanswered && rotateDirectoryAddress()
        if movedOn { rotationsThisPass += 1 }
        let pinnedSilence = unanswered && !dialPin.isEmpty
        if !wasInSession, !askedHowToJoin, phase == .connecting, !movedOn, !pinnedSilence {
            askedHowToJoin = true
            askHowToJoin(code: code, presentedKey: presentedKey, reason: reason)
            return
        }
        if movedOn, firstPass { return redialNow() }
        continueAfterFailure(code: code, wasInSession: wasInSession, reason: reason)
    }

    /// The next saved address, now (Carbon #6): no delay and no redial attempt spent.
    private func redialNow() {
        grid = nil
        SessionLog.shared.write("next_address_now", "rotations=\(rotationsThisPass)")
        let redial = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.redialDue() }
        }
        pendingRedial = redial
        DispatchQueue.main.async(execute: redial)
    }

    /// Redial attempts spent so far (tests).
    var reconnectAttempts: Int { reconnect.attempts }

    private func continueAfterFailure(code: String?, wasInSession: Bool, reason: String) {
        if let code {
            let started = approvalWaitStarted ?? Date()
            approvalWaitStarted = started
            if Date().timeIntervalSince(started) > Self.approvalWaitLimit {
                SessionLog.shared.write("gave_up", "reason=approval_timeout")
                let name = sessionName
                endSession()
                notice = .init(kind: .problem, title: "Not allowed yet",
                               text: "“\(name)” didn’t allow this device. Connect again, then click Allow on the Mac.")
                return
            }
            reconnect.reset()
            phase = .awaitingApproval(code: code)
        }
        guard let attempt = reconnect.nextAttempt() else {
            SessionLog.shared.write("gave_up", "attempts=\(ReconnectPolicy.maxAttempts)")
            let name = sessionName
            let blocked = nearby.isBlocked
            let everyAddress = (directoryDial?.addresses.count ?? 0) > 1
            endSession()
            notice = .init(kind: .problem, title: "Couldn’t reach “\(name)”",
                           text: blocked
                               ? "Darko isn’t allowed on the local network. Turn on Local Network for it in Settings › Privacy & Security."
                               : everyAddress
                               ? "None of its saved addresses answered. Check that the host app is running on that Mac and that this device can reach it (the same network, or Tailscale on both)."
                               : "Check that the host app is running on that Mac and that both are on the same network.")
            return
        }
        SessionLog.shared.write("reconnect", "attempt=\(attempt) of=\(ReconnectPolicy.maxAttempts)")
        grid = nil
        if code == nil, wasInSession || phase != .connecting {
            phase = .reconnecting(attempt: attempt)
        } else if code == nil, trustingOnFirstUse {
            connectHint = "If this is your first time connecting, “\(sessionName)” may be asking its user to allow this device."
        }
        let redial = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.redialDue() }
        }
        pendingRedial = redial
        DispatchQueue.main.asyncAfter(deadline: .now() + ReconnectPolicy.delaySeconds, execute: redial)
    }

    /// A redial came due. Behind the lock (or in the background) it waits for the person instead.
    private func redialDue() {
        pendingRedial = nil
        guard !locked, sceneActive else {
            resumeOnForeground = true
            return
        }
        connect()
    }

    /// The dial a "new identity" notice is about (`handleHostKeyChanged`), for its Forget Saved Key.
    private struct KeyMismatch {
        var host: String
        var port: UInt16
        /// The key that dial pinned.
        var fingerprint: String
    }

    @ObservationIgnored private var keyMismatch: KeyMismatch?

    private func handleHostKeyChanged(expected: String, presented: String) {
        // The key this dial pinned was remembered (a pin on this device, or a saved Mac's key, pinned whether or not
        // it could be written as a pin: spellings that disagree, a Direct Wireless row), unless it is the Host key
        // entered for this dial: that gets no Forget. Nor does a sign-in's key on a dial that pinned none (trust on
        // first use): nothing is saved for it.
        let remembered = !dialPinIsEnteredKey && !dialPin.isEmpty
            && QUICIdentity.normalize(expected) == QUICIdentity.normalize(dialPin)
        keyMismatch = remembered ? KeyMismatch(host: dialHost, port: dialPort, fingerprint: expected) : nil
        // A Host key entered for this dial has no way past it (no Forget button): say what to do instead.
        let advice = !remembered && dialPinIsEnteredKey
            ? "If you copied this key from the host, don’t connect. If it belongs to another Mac, clear Host key "
                + "under “Port and host key”, then try again."
            : "Only continue if you know why it changed."
        let name = sessionName
        endSession()
        notice = .init(kind: .problem,
                       title: remembered ? "“\(name)” has a new identity" : "The host key doesn’t match",
                       text: "It presented a different key than \(remembered ? "the one saved from earlier connections" : "the one you entered"). "
                           + "That happens when a Mac’s identity is reset, and it’s also exactly what someone listening in "
                           + "between would look like. \(advice)",
                       offersForgetKey: remembered)
    }

    /// Forget Saved Key, from the "new identity" notice: the address that presented another key forgets its pin, and
    /// the saved Mac under the key that dial pinned leaves My Hosts with each of its addresses' pins that still hold
    /// it, its saved Mac password and the address that last worked (`HostDirectoryModel.forgetKey`; its name, addresses
    /// and settings wait for the session that proves its new key). Nothing pins the old key next: the next Connect
    /// trusts the Mac's key on first use. Before, the saved Mac's next Connect seeded the old key back, and met the
    /// same notice again.
    func forgetSavedKey() {
        let mismatch: KeyMismatch
        if let keyMismatch {
            mismatch = keyMismatch
        } else {
            // No dial on record (a notice from before a relaunch): the connect screen's address and its pin.
            guard let port = UInt16(port.trimmingCharacters(in: .whitespaces)) else { return }
            mismatch = KeyMismatch(host: trimmedHost, port: port,
                                   fingerprint: knownHosts.fingerprint(host: trimmedHost, port: port) ?? "")
        }
        keyMismatch = nil
        let fp = HostRecordV1.canonicalFingerprint(mismatch.fingerprint)
        if let old = knownHosts.fingerprint(host: mismatch.host, port: mismatch.port) { forgetMacPassword(fingerprint: old) }
        try? knownHosts.forget(host: mismatch.host, port: mismatch.port)
        if let result = directory.forgetKey(fp, host: mismatch.host, port: mismatch.port) {
            for address in result.pinsToForget(localPin: { knownHosts.fingerprint(host: $0.host, port: $0.port) }) {
                try? knownHosts.forget(host: address.host, port: address.port)
            }
        }
        forgetMacPassword(fingerprint: fp)
        forgetWorkingAddress(fingerprint: fp)
        if pinConflict.map({ HostRecordV1.canonicalFingerprint($0.record.fp) == fp }) == true { pinConflict = nil }
        // The saved Mac's dial pinned the old key: it is no dial any more, and its key leaves the connect screen.
        if directoryDial.map({ HostRecordV1.canonicalFingerprint($0.fingerprint) == fp }) == true
            || dialRecord?.fp == fp {
            directoryDial = nil
            dialRecord = nil
            nearbyRequested = false
        }
        if !fp.isEmpty, QUICIdentity.normalize(hostKey) == fp { hostKey = "" }
        notice = .init(kind: .info, title: "Saved key forgotten",
                       text: "Connect again to trust the Mac’s new key, then check the code it shows matches.")
    }

    private func handleIncompatibleHost(_ hostVersion: UInt8) {
        SessionLog.shared.write("incompatible_host", "host_wire=\(hostVersion) viewer_wire=\(WireVersion.current)")
        let name = sessionName
        endSession()
        let hostNewer = hostVersion > WireVersion.current
        notice = .init(kind: .problem, title: "Different versions",
                       text: hostNewer ? "“\(name)” runs a newer host. Update this app."
                                       : "“\(name)” runs an older host. Update it from its menu › Check for Updates….")
    }

    // MARK: - Signing in (§3.9)

    private func askHowToJoin(code: String?, presentedKey: String?, reason: String) {
        let generation = signInGeneration
        let pin = dialPin.isEmpty ? (presentedKey ?? "") : dialPin
        note("asking how new viewers join…")
        SignInClient.send(SignInRequest(op: .query, device: Self.deviceName),
                          host: dialHost, port: dialPort, pinnedFingerprint: pin,
                          identity: identity, timeout: 5) { [weak self] outcome in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.signInGeneration == generation, self.controller == nil else { return }
                    self.handleHowToJoin(outcome, code: code, pin: pin, reason: reason)
                }
            }
        }
    }

    private var signInPin = ""

    private func handleHowToJoin(_ outcome: SignInClient.Outcome, code: String?, pin: String, reason: String) {
        note("join: \(outcome.response.map { "\($0.status)" } ?? "no answer (\(outcome.error ?? "?"))")")
        if outcome.hostKeyMismatch, let presented = outcome.hostFingerprint {
            return handleHostKeyChanged(expected: pin, presented: presented)
        }
        switch outcome.response?.status {
        case .signInAvailable?:
            signInPin = dialPin.isEmpty ? (outcome.hostFingerprint ?? pin) : dialPin
            signInPassword = ""
            signInError = nil
            phase = .signingIn
        case .approved?:
            continueAfterFailure(code: nil, wasInSession: false, reason: reason)
        case .closed?:
            hostIsClosed()
        case .askOnHost?:
            let hostKey = outcome.hostFingerprint ?? (pin.isEmpty ? nil : pin)
            let askCode = code ?? hostKey.map {
                QUICIdentity.verificationCode(hostFingerprint: $0, viewerFingerprint: viewerFingerprint)
            }
            continueAfterFailure(code: askCode, wasInSession: false, reason: reason)
        default:
            continueAfterFailure(code: code, wasInSession: false, reason: reason)
        }
    }

    func signIn() {
        guard canSignIn else { return }
        let generation = signInGeneration
        let pin = signInPin
        let request = SignInRequest(op: .signIn, user: signInUser.trimmingCharacters(in: .whitespaces),
                                    password: signInPassword, device: Self.deviceName)
        signInPassword = ""
        signInBusy = true
        signInError = nil
        note("signing in…")
        SignInClient.send(request, host: dialHost, port: dialPort, pinnedFingerprint: pin,
                          identity: identity) { [weak self] outcome in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.signInGeneration == generation, self.phase == .signingIn else { return }
                    self.handleSignIn(outcome, pin: pin)
                }
            }
        }
    }

    private func handleSignIn(_ outcome: SignInClient.Outcome, pin: String) {
        signInBusy = false
        note("sign in: \(outcome.response.map { "\($0.status)" } ?? "no answer (\(outcome.error ?? "?"))")")
        if outcome.hostKeyMismatch, let presented = outcome.hostFingerprint {
            return handleHostKeyChanged(expected: pin, presented: presented)
        }
        switch outcome.response?.status {
        case .approved?:
            if trustingOnFirstUse, let key = outcome.hostFingerprint {
                try? knownHosts.remember(host: dialHost, port: dialPort, fingerprint: key)
            }
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            phase = .connecting
            reconnect.reset()
            connect()
        case .wrongCredentials?:
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            signInError = "The name or password is incorrect."
        case .tooManyAttempts?:
            let minutes = max(1, (Int(outcome.response?.retryAfterSeconds ?? 60) + 59) / 60)
            signInError = minutes == 1 ? "Too many attempts. Try again in a minute."
                                       : "Too many attempts. Try again in \(minutes) minutes."
        case .closed?:
            hostIsClosed()
        case .askOnHost?:
            phase = .connecting
            connect()
        default:
            signInError = "Couldn’t reach “\(sessionName)”. Check that it’s still on the network and try again."
        }
    }

    private func hostIsClosed() {
        let name = sessionName
        endSession()
        notice = .init(kind: .problem, title: "Not accepting new viewers",
                       text: "On “\(name)”, choose who can connect in the host app › Options › New Viewers.")
    }

    // MARK: - App lifecycle and the lock (UI blueprint §12)

    /// The lock's state, from the window (it also gates redials and input).
    func setLocked(_ on: Bool) {
        // Picture in Picture first: App Lock locking stops it and erases its window before anything else (M3).
        pip.setAppLocked(on)
        // The Mac's sound stops at once with the lock (no fade, not even a 50 ms tail), and is heard again as it opens.
        darko.setAppLocked(on)
        soundAppLocked = on
        // All Screens' overview stops refreshing behind the lock (the Mac's thumbnails aren't asked for unseen).
        multiScreen.setAppLocked(on)
        guard on != locked else { return }
        locked = on
        if on {
            inputGate.close()
            controller?.releaseHeldInput()
            // Behind the lock the screen may sleep (Carbon B.7).
            holdsAwake = false
        } else {
            unlocked()
        }
    }

    /// Backgrounded: lift everything held and close the gate first, whatever happens next. Picture in Picture
    /// showing: everything keeps running. Offered: the usual path waits `PiPPolicy.startSettle` for AVKit to start
    /// it. Otherwise pause the picture (the Mac stops sending it); keep the session for as long as iOS lets the app
    /// run; past that, leave cleanly and dial again on a return.
    func didEnterBackground() {
        sceneActive = false
        // Held keys and buttons are let go before either early return below: nothing stays down on the Mac while
        // the picture plays on in Picture in Picture.
        inputGate.close()
        onReleaseHeldInput?()
        controller?.releaseHeldInput()
        darko.setSceneActive(false)
        // App Lock's lease starts now, so Picture in Picture is gone before a relock comes due.
        pip.appDidEnterBackground()
        if pip.state.active { return }
        if pip.offered {
            // AVKit may start Picture in Picture as the app leaves: the usual teardown waits for it.
            endBackgroundTask()
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Darko session") { [weak self] in
                MainActor.assumeIsolated { self?.backgroundTimeExpired() }
            }
            backgroundSettle?.cancel()
            let settle = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.backgroundSettled() }
            }
            backgroundSettle = settle
            DispatchQueue.main.asyncAfter(deadline: .now() + PiPPolicy.startSettle, execute: settle)
            return
        }
        enterBackground()
    }

    /// `startSettle` after leaving with Picture in Picture offered: it didn't start, so the usual background path.
    private func backgroundSettled() {
        backgroundSettle = nil
        guard !sceneActive, !pip.state.active else { return }
        enterBackground()
    }

    /// The usual background path (no Picture in Picture).
    private func enterBackground() {
        // ICE doesn't live in the background (its sockets may be reclaimed): close it now, and select a path again on
        // the (lock-gated) return. A selection under way starts again then too.
        if route == .relay || selectorTask != nil {
            note("background: closing the relay path; a path is chosen again on return")
            let name = sessionName
            endSession(keepWindowChoice: true)
            sessionName = name
            resumeOnForeground = true
            return
        }
        guard let controller else { return }
        controller.windowVisibilityChanged(visible: false)
        // One background task at a time: a second background entry ends the first (Carbon B.7).
        endBackgroundTask()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Darko session") { [weak self] in
            MainActor.assumeIsolated { self?.backgroundTimeExpired() }
        }
    }

    /// iOS is ending the app's background time: leave the session, and come back to it on a return. Never while
    /// Picture in Picture shows it (the playback keeps the app running).
    func backgroundTimeExpired() {
        guard !pip.state.active else {
            endBackgroundTask()
            return
        }
        if controller != nil || phase.isBusy {
            note("background time is up: leaving the session")
            let name = sessionName
            endSession(keepWindowChoice: true)
            sessionName = name
            resumeOnForeground = true
        }
        endBackgroundTask()
    }

    /// Back in front. While the lock is up nothing resumes and nothing redials: `unlocked()` does that. The lock's
    /// state goes through `setLocked` (never straight into `locked`, which would skip it): locked, the gate shuts,
    /// held input goes, the sound stops and the screen may sleep (`holdsAwake` off).
    func willEnterForeground(locked: Bool) {
        endBackgroundTask()
        backgroundSettle?.cancel(); backgroundSettle = nil
        pipEndSettle?.cancel(); pipEndSettle = nil
        sceneActive = true
        guard !locked else {
            setLocked(true)
            inputGate.close()
            return
        }
        // Open: `unlocked()` resumes when the model still thought it locked; otherwise resume here.
        if self.locked { setLocked(false) } else { resume() }
    }

    /// The lock opened: resume the session, or redial one the background ended.
    func unlocked() {
        locked = false
        if phase == .inSession, controller != nil { holdsAwake = true }
        guard sceneActive else { return }
        resume()
    }

    /// In front and unlocked (the first unlock at launch included).
    private func resume() {
        // The host directory starts syncing the first time, and looks for iCloud changes every time after.
        directory.fetchNow()
        darko.setSceneActive(true)
        if let controller {
            controller.windowVisibilityChanged(visible: true)
            openInputIfAllowed()
            autoUnlock?.appLockPassed()
        } else if resumeOnForeground || connectWhenUnlocked {
            // A launch `--connect` held for the lock's first report is a first dial, not a reconnect.
            if resumeOnForeground, phase == .idle { phase = .reconnecting(attempt: 1) }
            resumeOnForeground = false
            connectWhenUnlocked = false
            connect()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    /// The relay's ICE session for this dial is done: `bye` (its credentials are revoked).
    private func closeICE() {
        iceSession?.close()
        iceSession = nil
    }

    // MARK: - Picture in Picture (PiP blueprint §2.3)

    /// The Mac's copies stay out of this device's clipboard: behind the app lock, in the background, or with the
    /// picture showing only in Picture in Picture.
    nonisolated static func holdsBackCopies(locked: Bool, sceneActive: Bool, onlyInPiP: Bool) -> Bool {
        locked || !sceneActive || onlyInPiP
    }

    /// What the Mac's sound was last told of App Lock (`darko.setAppLocked`; tests read it).
    @ObservationIgnored private(set) var soundAppLocked = false

    /// The picture shows only in Picture in Picture (the person is in another app): no viewport goes to the Mac and
    /// the Mac's copies stay out of the clipboard.
    var onlyInPiP: Bool {
        PiPPolicy.onlyInPiP(sceneForegroundActive: sceneActive && pip.sceneForegroundActive, pip: pip.state)
    }

    /// What Picture in Picture needs of the session.
    var pipConditions: DarkoPictureInPicture.Conditions {
        let live = controller != nil && phase == .inSession && grid != nil
        return DarkoPictureInPicture.Conditions(
            connected: controller != nil, streaming: live,
            pictureCame: live && !darko.shouldHidePictureUntilExactKeyframe,
            covered: hostNoticeCode != HostNotice.none || windowChoices != nil || macPictureLocked)
    }

    /// The Mac's screen is locked by any report: HOST_NOTICE or Auto-Unlock's view (`macScreenLocked`), darko's
    /// LOCK_STATE itself, or the Privacy Curtain up under the Mac's lock screen. Picture in Picture never shows (or
    /// keeps) a picture from before it.
    var macPictureLocked: Bool {
        macScreenLocked || darko.lockState?.state.isLocked == true || curtainState?.status == .locked
    }

    private func wirePiP() {
        pip.conditions = { [weak self] in self?.pipConditions ?? DarkoPictureInPicture.Conditions() }
        pip.onChange = { [weak self] old, new in self?.pipChanged(from: old, to: new) }
    }

    /// Picture in Picture started, paused, played or stopped.
    func pipChanged(from old: PiPPolicy.State, to new: PiPPolicy.State) {
        darko.setPictureInPicture(active: new.active, paused: new.paused)
        if new.active, !old.active {
            // It started: the usual background path is off, and the Mac keeps sending the picture it shows.
            backgroundSettle?.cancel(); backgroundSettle = nil
            pipEndSettle?.cancel(); pipEndSettle = nil
            endBackgroundTask()
            controller?.windowVisibilityChanged(visible: true)
        }
        if PiPPolicy.endsSession(from: old, to: new, appForeground: sceneActive) {
            // Ended with the app in the background: look again after `endSettle` (the PiP window's return button
            // stops it while iOS brings Darko forward, in an order iOS doesn't promise).
            pipEndSettle?.cancel()
            let settle = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.pipEndSettled() }
            }
            pipEndSettle = settle
            DispatchQueue.main.asyncAfter(deadline: .now() + PiPPolicy.endSettle, execute: settle)
        }
    }

    private func pipEndSettled() {
        pipEndSettle = nil
        guard !sceneActive, !pip.state.active else { return }
        endBackgroundTask()
        guard controller != nil || phase.isBusy else { return }
        note("Picture in Picture ended in the background: leaving the session")
        let name = sessionName
        endSession(keepWindowChoice: true)
        sessionName = name
        resumeOnForeground = true
    }

    // MARK: - Nearby links (USB/AWDL blueprint §4.3)

    /// The directory's Macs, for Direct Wireless's tag matching (`DirectLinks.savedHosts`).
    private func watchSavedHostsForLinks() {
        guard let links = directLinks else { return }
        withObservationTracking {
            links.savedHosts = directory.hosts
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.watchSavedHostsForLinks() }
            }
        }
    }

    private func watchLinks() {
        guard let links = directLinks else { return }
        withObservationTracking {
            _ = links.networkListings
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.linksChanged()
                    self?.watchLinks()
                }
            }
        }
    }

    /// The links' listings changed (a cable plugged in or pulled): a saved Mac's session on another path moves up
    /// to USB once `LinkUpgradePolicy` says so (ending the session, keeping the window choice, and dialing USB first).
    func linksChanged() {
        upgradeWake?.invalidate()
        upgradeWake = nil
        guard let links = directLinks, let controller, let record = dialRecord,
              Self.mayMoveUpToCable(route: route, inSession: phase == .inSession, savedMac: directoryDial != nil,
                                    locked: locked, sceneActive: sceneActive, pipActive: pip.state.active)
        else { return }
        let cable = links.usbCandidate(for: record, nearbyName: nil)
        switch upgrade.decide(current: controller.pathInfo.kind, cableListedSince: cable?.listedSince,
                              refused: false, now: .now) {
        case .stay:
            break
        case let .wait(until):
            let d = ContinuousClock.now.duration(to: until)
            let seconds = max(0.05, Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18)
            upgradeWake = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.linksChanged() }
            }
        case .moveUp:
            upgrade.didMoveUp(at: .now)
            note("a USB cable to “\(sessionName)”: moving the session onto it")
            SessionLog.shared.write("link_move_up", "kind=usb")
            let name = sessionName
            endSession(keepWindowChoice: true)
            sessionName = name
            phase = .reconnecting(attempt: 1)
            connect()
        }
    }

    /// Whether a session may move up to its USB cable now (before `LinkUpgradePolicy` decides): a saved Mac's
    /// session, in front and unlocked, not in Picture in Picture, and not on the cable already (`.link(.usb)`: a
    /// USB-C Ethernet adapter's non-link-local address resolves the cable to UDP, and a move-up would loop every 5 s).
    nonisolated static func mayMoveUpToCable(route: Route?, inSession: Bool, savedMac: Bool, locked: Bool,
                                             sceneActive: Bool, pipActive: Bool) -> Bool {
        inSession && savedMac && !locked && sceneActive && !pipActive && route != .link(.usb)
    }

    /// The link's session is ready (its pinned handshake passed): the warm relay goes, a USB move up succeeded, and a
    /// Direct Wireless Host is remembered for the selector's Direct Wireless step.
    private func linkReady() {
        let standby = linkStandby.ready()
        standby?.discardStandbyRelay()
        guard case let .link(kind)? = route else { return }
        if kind == .usb { upgrade.moveSucceeded() }
        if kind == .peerToPeer {
            let fp = dialPin.isEmpty ? (observedHostKey ?? "") : dialPin
            if !fp.isEmpty { directLinks?.rememberP2P(fp: fp) }
        }
    }

    // MARK: - The Privacy Curtain (curtain blueprint §5)

    /// The Host offers the curtain on this connection.
    var curtainAvailable: Bool { fakeCurtain != nil || darko.activeFeatures.contains(.privacyCurtain) }

    /// The curtain as the Host last reported it (`CURTAIN_STATE`).
    var curtainState: DarkoCurtainState? { fakeCurtain ?? darko.curtainState }

    /// The saved Mac this session is with (by its key), if any.
    var savedRecord: HostRecordV1? {
        if let dialRecord { return dialRecord }
        let fp = HostRecordV1.canonicalFingerprint(observedHostKey ?? dialPin)
        guard !fp.isEmpty else { return nil }
        return directory.hosts.first { HostRecordV1.canonicalFingerprint($0.fp) == fp }
    }

    /// Canonical key identifying the Mac for Privacy Curtain redial continuity.
    private func currentCurtainHostKey() -> String? {
        let fp = HostRecordV1.canonicalFingerprint(observedHostKey ?? dialPin)
        if !fp.isEmpty { return fp }
        return dialHost.isEmpty ? nil : "\(dialHost):\(dialPort)"
    }

    private func curtainStateArrived(_ state: DarkoCurtainState) {
        if let synced = curtainMemory.curtainStateArrived(state) {
            curtainWanted = synced
        } else if state.seq != 0, state.seq == curtainSeq, !state.active {
            switch state.status {
            case .off, .disabledOnHost, .notAllowed, .unsupported, .noPermission:
                curtainWanted = false
            default: break
            }
        }
    }

    /// Asks the Mac to raise or lower its curtain. False when the Host doesn't offer it on this connection.
    @discardableResult
    func setCurtain(_ on: Bool) -> Bool {
        curtainSeq &+= 1
        if curtainSeq == 0 { curtainSeq = 1 }
        #if DEBUG
        if let fake = fakeCurtain {
            // The fake Host answers at once.
            fakeCurtain = DarkoCurtainState(seq: curtainSeq, active: on, status: on ? .active : .off,
                                            flags: fake.flags, epoch: fake.epoch &+ (on ? 1 : 0), screens: on ? 1 : 0)
            curtainMemory.recordChoice(on, hostKey: currentCurtainHostKey())
            curtainWanted = on
            return true
        }
        #endif
        guard darko.sendCurtainSet(DarkoCurtainSet(seq: curtainSeq, enabled: on)) else { return false }
        curtainMemory.recordChoice(on, hostKey: currentCurtainHostKey())
        curtainWanted = on
        SessionLog.shared.write("curtain_set", "enabled=\(on) seq=\(curtainSeq)")
        return true
    }

    /// The session's curtain switch.
    func toggleCurtain() {
        setCurtain(!curtainWanted)
    }

    /// Once per dial, as soon as EXT_HELLO puts `.privacyCurtain` in force: raise the curtain if this run asked for
    /// it (preserving a manual raise across USB move-up / failover / redial) or the saved Mac's `curtainOnConnect` is
    /// on, unless someone at the Mac already took the screen back.
    private func raiseCurtainOnConnectIfAsked() {
        guard curtainAvailable else { return }
        curtainMemory.noteResolvedHostKey(currentCurtainHostKey())
        guard curtainMemory.shouldRaiseOnConnect(savedDefault: savedRecord?.curtainOnConnect == true) else { return }
        note("raising the Privacy Curtain on “\(sessionName)”")
        setCurtain(true)
    }

    // MARK: - The Single Window picker's pause (Carbon A.6)

    /// While the picker is up before any picture, the Mac sends no picture (and its sound waits, DarkoEngine); a
    /// pick, a cancel or the whole display resumes it.
    private func syncPickerPause() {
        let wanted = phase == .choosingWindow
        guard wanted != contentPausedForPicker, let controller else { return }
        contentPausedForPicker = wanted
        let engine = controller.engine
        controller.queue.async { engine.setContentPaused(wanted) }
    }

    // MARK: - Mac Auto-Unlock (extras blueprint §2)

    /// The session's Host key is known: Auto-Unlock for it (a new controller when the key differs).
    private func startAutoUnlock(trustOnFirstUse: Bool) {
        guard controller != nil else { return }
        let fp = observedHostKey ?? dialPin
        guard !fp.isEmpty else { return }
        if autoUnlock?.fingerprint != HostFingerprint.canonical(fp) {
            autoUnlock?.sessionEnded()
            let unlock = AutoUnlockController(fingerprint: fp, vault: vault, defaults: services.defaults,
                                              context: { [weak self] in self?.appLockContext() },
                                              appLockOn: { [weak self] in self?.appLockOn() ?? false })
            unlock.send = { [weak self] request in _ = self?.darko.sendUnlock(request) }
            unlock.releaseHeldInput = { [weak self] in
                self?.onReleaseHeldInput?()
                self?.controller?.releaseHeldInput()
            }
            unlock.log = { [weak self] line in self?.note(line) }
            autoUnlock = unlock
        }
        autoUnlock?.trustOnFirstUse = trustOnFirstUse
        autoUnlockSessionReady()
    }

    /// The Host's features and key, and the path, for Auto-Unlock (at the session's start and at its HELLO).
    private func autoUnlockSessionReady() {
        guard let autoUnlock, let controller else { return }
        autoUnlock.sessionReady(features: darko.activeFeatures,
                                path: controller.pathInfo.route == .relayed ? .relayed : .direct,
                                observedFingerprint: observedHostKey,
                                trustOnFirstUse: autoUnlock.trustOnFirstUse)
    }

    /// The app lock was passed (its context is held now): a locked Mac can be unlocked.
    func appLockPassed() { autoUnlock?.appLockPassed() }

    /// A saved password or the switch changed in a Mac's settings.
    func autoUnlockSettingChanged() { autoUnlock?.tryAutoUnlock() }

    /// The Mac's screen is locked: upstream's HOST_NOTICE, or darko's LOCK_STATE.
    var macScreenLocked: Bool {
        hostNoticeCode == HostNotice.screenLocked || (autoUnlock?.lock?.state.isLocked ?? false)
    }

    /// A Mac's saved password goes with it: removed from My Hosts, or its key changed.
    func forgetMacPassword(fingerprint: String) {
        guard !fingerprint.isEmpty else { return }
        AutoUnlockSetting.turnOff(fingerprint: fingerprint, vault: vault, defaults: services.defaults)
    }

    /// Remove from My Hosts: the entry and its saved Mac password.
    func removeHost(_ record: HostRecordV1) {
        directory.remove(record)
        forgetMacPassword(fingerprint: record.fp)
    }

    #if DEBUG
    /// The DEBUG launch fakes (`LaunchFakes`) set the Host's answers directly.
    func applyFake(windowAaCaps: DarkoWindowAaCaps?, state: DarkoWindowAaState?, windowID: UInt32, app: String) {
        fakeWindowAaCaps = windowAaCaps
        fakeWindowAaState = state
        source = .window(id: windowID)
        sourceChosen = true // the layout's defaults leave it alone (not saved)
        sharedWindowApp = app
        sharedWindowTitle = app
    }

    func applyFake(autoUnlock unlock: AutoUnlockController) { autoUnlock = unlock }

    /// The Source a fake session shows, without saving it as this device's choice.
    func applyFake(source fake: SourceSelection) {
        source = fake
        sourceChosen = true
    }

    /// Tests: the route a dial would have taken (the path's label and away follow `applyPath`).
    func applyFake(route fake: Route?) { route = fake }

    /// Tests: this dial's handshake finished with the Host presenting `key` (`configured`, as a real session's
    /// would): its key remembered as trusted on first use, the saved Mac recorded.
    func applyFake(configuredWithHostKey key: String) {
        guard controller != nil else { return }
        fakeObservedHostKey = key
        configured()
    }

    /// A Host that offers the Privacy Curtain (`--darko-fake-curtain`), lowered; raising it answers at once.
    func applyFake(curtain fake: DarkoCurtainState) {
        fakeCurtain = fake
        curtainWanted = fake.active
    }

    /// The connect screen's Recent addresses (`--darko-fake-recents`), in place of the saved ones; nothing is saved
    /// unless one is removed (which saves what is left).
    func applyFake(recents fake: [String]) { recents = fake }
    #endif

    /// Paste to Mac: this device's clipboard text becomes the Mac's, ready for ⌘V.
    func sendClipboard(_ text: String) {
        guard inputGate.isOpen else { return }
        controller?.session.sendClipboard(format: 1, data: Array(text.utf8))
    }

    var verificationCode: String? { controller?.verificationCode() }
}

/// Calls `tick` at every display refresh (main run loop, common modes) until invalidated: the start of a session
/// looks for its picture at the moments one could be shown. The display link holds the ticker until `invalidate`.
@MainActor
final class DisplayTicker: NSObject {
    private var link: CADisplayLink?
    private let tick: @MainActor () -> Void

    init(_ tick: @escaping @MainActor () -> Void) {
        self.tick = tick
        super.init()
        let link = CADisplayLink(target: self, selector: #selector(fire))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func fire() { tick() }

    func invalidate() {
        link?.invalidate()
        link = nil
    }
}
