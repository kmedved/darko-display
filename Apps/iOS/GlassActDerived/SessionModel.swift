// Adapted from Glass Act Apps/iPad/SessionModel.swift at v26.12.0 (379f50f). MIT, Copyright (c) 2026 Brian Lopez.
// darko-display changes: Source × View and Aa in place of upstream's `Resolution`, a `DarkoViewerSession` on every
// dial, raced paths and nearby links, input only through the `InputGate`, the app lock, the host directory, Picture in
// Picture, the Mac's menus and screens, Auto-Unlock, the Privacy Curtain, the window switcher, Compose & Send and this
// device as the Mac's microphone.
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
import Network
import Observation
import Security
import SillTextScale
import UIKit
import os

/// The Viewer's state: what the connect screen edits, and the session it starts. The connect flow is upstream's:
/// pin the host's key or trust it on first use; a host that hasn't approved this device is asked how new viewers join
/// (sign in with the Mac's account, or its user allows it while both screens show a code); a lost session redials,
/// bounded. Main thread.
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

    /// A synced directory entry whose key differs from this device's own pin for its address:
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
        /// Tests (false): no network. A dial's controller is wired as usual but never started, and its callbacks are
        /// fired by hand; so is a path race's end (`raceFinished`).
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
        /// The microphone for the Mac (nil: this device's own).
        var microphone: (any RemoteMicCapturing)?

        static var live: Services { Services() }
    }

    // MARK: Connect screen

    var host = ""
    var port = "4433"
    var hostKey = ""
    var av1 = false { didSet { save() } }
    var phase: Phase = .idle {
        didSet {
            guard phase != oldValue else { return }
            syncContentPause()
            if started, services.browsesNearby {
                if phase == .inSession { nearby.stop() }
                else if oldValue == .inSession { nearby.start() }
            }
        }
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

    // MARK: Source × View

    /// What the Host shares. Persisted.
    private(set) var source: SourceSelection = .display(.fitted(aa: AaScale.padDefault)) {
        didSet { if source.isWindow != oldValue.isWindow { hostDisplayWidth = currentHostDisplayWidth } }
    }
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
    /// The Duo's cover: send no geometry at all.
    var geometryFrozen = false

    // MARK: Fidelity and sound

    /// The darko-display extensions for every dial: FIDELITY_SET / AUDIO_SET on a darko Host, the stock fallback on a
    /// Glass Act Host, and the Mac's sound.
    let darko: DarkoViewerSession

    var fidelity: FidelityMode { darko.fidelityMode }

    // MARK: The Mac's screens, Auto-Unlock and Per-Window Aa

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
    /// The DEBUG launch fakes' Host: the session controls it offers, and what it says of them.
    struct FakeHost: Equatable {
        var features: DarkoFeatures = []
        var agentStatus: DarkoAgentStatus?
        var secureInput = false
        var remoteMicCaps: DarkoRemoteMicCaps?
    }
    private(set) var fakeHost: FakeHost?
    /// Tests: the Host key a test dial's unstarted controller stands for (`applyFake(configuredWithHostKey:)`), until
    /// the session ends.
    @ObservationIgnored private var fakeObservedHostKey: String?
    /// The Host key this dial's TLS handshake saw (nil: none yet).
    private var observedHostKey: String? { fakeObservedHostKey ?? controller?.observedHostFingerprint }
    @ObservationIgnored private var windowAaWork: Task<Void, Never>?
    @ObservationIgnored private var windowAaSeq: UInt16 = 0
    /// A WINDOW_AA_SET with `enabled` went out for the window now shared (Off then sends `enabled = 0`).
    @ObservationIgnored private var windowAaFitSent = false

    // MARK: How the session reached its Mac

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
    /// (`ViewerController.sendsScrollPhases`).
    private(set) var sendsScrollPhases = false
    /// The device's network as `PathMonitor` last saw it.
    private(set) var network: NetworkSnapshot?
    /// The saved Mac this dial is for as My Hosts has it now (its relay and curtain settings), while `directoryDial` is
    /// its.
    private var dialRecord: HostRecordV1? { directoryDial.flatMap { savedMac($0.fingerprint) } }
    @ObservationIgnored private var selectorTask: Task<Void, Never>?
    /// The relay's ICE session for this dial (the controller owns its path; closed again at the end, with `bye`).
    @ObservationIgnored private var iceSession: ICESession?
    /// Watches the device's network (nil in tests). Cancelled with the model.
    nonisolated private let pathMonitor: PathMonitor?
    @ObservationIgnored private var networkRecovery: Task<Void, Never>?
    /// The panel's refresh rate (the canvas's screen), for the sound.
    @ObservationIgnored private var displayRefreshHz: Double = 60
    @ObservationIgnored private var contentPaused = false
    @ObservationIgnored private var backgroundVideoPaused = false
    /// Held input on this device's side (the deck, the keys): the presentation lifts it.
    @ObservationIgnored var onReleaseHeldInput: (() -> Void)?

    // MARK: Picture in Picture, the Mac's menus, the Privacy Curtain, nearby links

    /// This window's Picture in Picture.
    let pip: DarkoPictureInPicture
    /// The usual background path, waiting `PiPPolicy.startSettle` for AVKit to start Picture in Picture.
    @ObservationIgnored private var backgroundSettle: Task<Void, Never>?
    /// Picture in Picture ended in the background: the session ends after `PiPPolicy.endSettle` unless it came back.
    @ObservationIgnored private var pipEndSettle: Task<Void, Never>?
    /// The session's Mac menus (the Menus button, the iPad's menu bar).
    let menus: DarkoMenuSource
    /// The Privacy Curtain, across this session's redials.
    let curtain: PrivacyCurtainControl
    /// The device's nearby links: USB listings, Direct Wireless rows (nil in tests without Bonjour).
    let directLinks: DirectLinks?
    /// When a session on another path moves up to a USB cable.
    @ObservationIgnored private var upgrade = LinkUpgradePolicy()
    @ObservationIgnored private var upgradeWake: Task<Void, Never>?
    /// The link this dial runs over and the relay that had already connected beside it, until the link's session is
    /// ready (then the relay's `bye`) or fails (then the link is refused, and the relay joins the next race).
    @ObservationIgnored private var pendingLink: (candidate: LinkCandidate, standby: ICESession?)?
    /// The nearby link whose Mac is asking its user to allow this device, and the dial it is for: its redials go back
    /// over it while they decide.
    @ObservationIgnored private var approvalLink: (candidate: LinkCandidate, host: String, pin: String)?
    /// A nearby Mac chosen on a link (listed on a cable, or a Direct Wireless row): `connect()` dials it over that
    /// link while it is listed and not refused.
    @ObservationIgnored private var linkDial: LinkDial?
    /// A Direct Wireless row of a saved Mac was chosen: its path selection includes Direct Wireless.
    @ObservationIgnored private var nearbyRequested = false
    /// This dial is a Direct Wireless row's (a pairing window, or a Mac saved with no address): `host` is the Mac's
    /// Bonjour name, never an address, so it goes into no Recent, no pinned address and no saved address.
    @ObservationIgnored private(set) var linkOnlyDial = false
    /// The video decoders this dial offers, whatever path it takes.
    @ObservationIgnored private var dialDecoders: ViewerVideoDecoders = .glassAct(av1: false)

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
    /// Display choice: the Mac's displays, for the Source menu.
    private(set) var displayPicker = DisplayPicker()
    /// "4.2 Mbps · 60 fps (HEVC)", refreshed while the session runs.
    private(set) var throughput: String?
    var screenScale: CGFloat = 2

    /// The one door to the Mac (DuoDerived): open only while the picture is live and the app unlocked and in front.
    let inputGate = InputGate()
    /// The only sender of geometry requests.
    let geometryGuard = GeometryGuard()
    /// Single Window.
    private(set) var windowFlow = SingleWindowFlow()
    /// The host's windows while the picker is up (nil: no picker).
    private(set) var windowChoices: [WireWindow]?
    /// The shared window's app and title (Single Window), for the audio label and the info sheet.
    private(set) var sharedWindowApp: String?
    private(set) var sharedWindowTitle: String?
    /// The display Source to go back to if the Single Window picker is cancelled mid-session.
    private var sourceBeforeWindow: SourceSelection?
    /// The View to go back to after a window shown fitted (`enterPaneFit`).
    private var viewBeforeWindow: ViewMode?
    /// The Mac's windows as it last listed them, pictures and all: the picker's cards, and what the switcher moves
    /// through.
    private(set) var openWindows: [WireWindow] = []
    /// The picker's search, recents and apps.
    var picker = WindowPickerState()
    /// The picker is up and its windows are still on their way.
    private(set) var windowsLoading = false
    private(set) var switcher = WindowSwitcher()
    /// The new window is named only when its picture arrives.
    private var pendingWindow: WindowPickerState.Window?
    @ObservationIgnored private var pictureWait: Task<Void, Never>?
    private static let pictureWaitSeconds: TimeInterval = 6
    /// The app being opened on the Mac for its window, and why the last one didn't show one.
    private(set) var launchingApp: DarkoAppEntry?
    private(set) var launchProblem: String?
    @ObservationIgnored private var launchWait: Task<Void, Never>?
    /// The Mac may still share the opened app's window: its answer hasn't come, and no other window was chosen since.
    /// Also after Cancel here, which the Mac doesn't hear of.
    @ObservationIgnored private var launchUnanswered = false
    @ObservationIgnored private var launchCanvasChanged = false
    /// Longer than the Mac waits for the app's window.
    private static let launchWaitSeconds: TimeInterval = 15
    @ObservationIgnored private var appListToken: UInt16 = 0
    @ObservationIgnored private var appListNeeded = false
    @ObservationIgnored private var appLaunchToken: UInt16 = 0
    /// The Duo cover's touchable area: the pane a window is sized for there.
    @ObservationIgnored private var coverPane = CGSize.zero

    // MARK: Compose & Send, the trackpad deck

    /// The text being composed for the Mac, and the last ones sent. In memory only, until the session ends or the app
    /// locks.
    var compose = ComposeTextState()
    @ObservationIgnored private var composeSeq: UInt16 = 0
    /// Apple's on-device dictation into the draft.
    let dictation = OnDeviceDictationEngine()
    /// This device as the Mac's microphone.
    let remoteMic: RemoteMicEngine
    let fileDrop: FileDropSender
    let fileFetch: FileFetcher
    /// What has this device's microphone open: the Mac's sound here is muted meanwhile, and as it was before after.
    enum MicrophoneUser { case dictation, remoteMic }
    private(set) var microphoneUsers: Set<MicrophoneUser> = []

    static let leftHandedDeckKey = "darko.ios.leftHandedDeck"
    static let deckMicDictatesKey = "darko.ios.deckMicDictates"
    static let macMayStartMicKey = "darko.allowAutoRemoteMic"
    static let wholeScreenTouchpadKey = "darko.ios.wholeScreenTouchpad"
    /// The trackpad deck's click buttons go on the right.
    var leftHandedDeck: Bool { didSet { services.defaults.set(leftHandedDeck, forKey: Self.leftHandedDeckKey) } }
    /// The deck's mic starts dictation as it opens Compose & Send (off: the keyboard's own dictation is the person's).
    var deckMicDictates: Bool { didSet { services.defaults.set(deckMicDictates, forKey: Self.deckMicDictatesKey) } }
    /// A Mac whose Remote Mic is on Always may turn this device's microphone on by itself (off by default).
    /// Backed directly by `services.defaults` so every iPad window shares live consent.
    var macMayStartMic: Bool {
        get {
            access(keyPath: \.macMayStartMic)
            return services.defaults.bool(forKey: Self.macMayStartMicKey)
        }
        set {
            withMutation(keyPath: \.macMayStartMic) {
                lastObservedMacMayStartMic = newValue
                services.defaults.set(newValue, forKey: Self.macMayStartMicKey)
            }
        }
    }
    @ObservationIgnored private var lastObservedMacMayStartMic = false
    @ObservationIgnored private nonisolated(unsafe) var defaultsObserver: (any NSObjectProtocol)?
    /// Fingers on the picture work the Mac's pointer as on a trackpad.
    var wholeScreenTouchpad: Bool {
        didSet { services.defaults.set(wholeScreenTouchpad, forKey: Self.wholeScreenTouchpadKey) }
    }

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
    /// Nothing at all lies over the scene, not even a system alert or Control Center: the microphone needs that.
    private(set) var sceneUncovered = true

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
    /// A saved Mac's Connect: its addresses, all pinned to its key (nil: an address typed, chosen nearby or from
    /// Recent).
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
    private var pendingRedial: Task<Void, Never>?
    /// Connected, and shown as soon as a picture is in the canvas (`onPictureReady`).
    @ObservationIgnored private var awaitingPicture = false
    private var throughputTimer: Timer?
    @ObservationIgnored private var aaWork: Task<Void, Never>?
    /// The app went to the background mid-session and the session ended there (or a redial came due while locked):
    /// dial again once the app is in front and unlocked.
    private(set) var resumeOnForeground = false
    /// `--connect` at launch while the lock was up: dial once it opens.
    private var connectWhenUnlocked = false
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// Tests: called instead of building a `ViewerController` (return true to stop there).
    @ObservationIgnored var dialHook: ((_ host: String, _ port: UInt16) -> Bool)?

    static var deviceName: String { UIDevice.current.name }

    /// `directory` is the app's one host directory, shared by every window (one sync engine over one store file).
    ///
    /// Nothing here reaches outside the model or reads another object's observable state: SwiftUI may run a window's
    /// initializers again and again for views it throws away, and one that browsed, logged or read `DirectLinks` would
    /// make the app's `WindowGroup` depend on each throwaway. Everything live starts in `start()`, once, as the window
    /// appears.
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
                                   audioSource: audioSource)
        fileDrop = FileDropSender(session: darko)
        fileFetch = FileFetcher(session: darko)
        curtain = PrivacyCurtainControl(session: darko)
        pip = DarkoPictureInPicture(hub: services.pipHub ?? .shared, defaults: services.defaults,
                                    live: services.livePictureInPicture)
        menus = DarkoMenuSource()
        directLinks = services.browsesNearby || services.keepsIdleDirectLinks
            ? DirectLinks(defaults: services.defaults) : nil
        leftHandedDeck = services.defaults.bool(forKey: Self.leftHandedDeckKey)
        deckMicDictates = services.defaults.bool(forKey: Self.deckMicDictatesKey)
        lastObservedMacMayStartMic = services.defaults.bool(forKey: Self.macMayStartMicKey)
        wholeScreenTouchpad = services.defaults.bool(forKey: Self.wholeScreenTouchpadKey)
        remoteMic = RemoteMicEngine(capture: services.microphone ?? DeviceMicrophone())
        restore(d)
        // The model's own parts, wired to each other (nothing outside it starts here). The directory starts syncing
        // once the app is in front and unlocked (`resume()`), never behind the lock.
        wireDarko()
        wireMultiScreen()
        wirePiP()
        wireRemoteMic()
    }

    deinit {
        pathMonitor?.cancel()
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
    }

    /// The window appeared: this device's identity, the Bonjour browses (`NearbyHosts`, `DirectLinks`), the nearby
    /// links' watches over the directory and the listings, and the network monitor start, once. Never from `init`
    /// (see there). A window closed and opened again restarts only its nearby links (`windowOpened`).
    func start() {
        guard !started else { return }
        started = true
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: services.defaults, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = self.services.defaults.bool(forKey: Self.macMayStartMicKey)
                guard now != self.lastObservedMacMayStartMic else { return }
                self.withMutation(keyPath: \.macMayStartMic) { self.lastObservedMacMayStartMic = now }
            }
        }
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
                                                                 name: MacPower.identityName, commonName: "darko-viewer")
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
            "host": host, "port": port, "recents": recents, "av1": av1, "aa": aa,
            "view": (viewBeforeWindow ?? view).rawValue,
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

    /// The saved Mac is currently listed on a wired interface (USB).
    func isWired(_ record: HostRecordV1) -> Bool {
        directLinks?.usbCandidate(for: record, nearbyName: nil) != nil
    }

    /// Canonical fingerprint of the Mac this session is currently connected to, if any.
    var connectedHostFingerprint: String? {
        guard phase == .inSession || fakeObservedHostKey != nil else { return nil }
        let raw = observedHostKey ?? dialPin
        let canonical = HostRecordV1.canonicalFingerprint(raw)
        return canonical.isEmpty ? nil : canonical
    }

    /// A Direct Wireless row: a saved Mac's selection includes Direct Wireless; a Mac with its pairing window open
    /// is dialed over it (trust on first use, as any new nearby Mac).
    func choose(direct row: DirectRow) {
        switch row.match {
        case .saved(let fingerprint):
            guard let record = savedMac(fingerprint) else { return }
            guard record.addrs.isEmpty else {
                nearbyRequested = true
                return connect(to: record)
            }
            dial(row, savedAs: record)
        case .pairing:
            dial(row, savedAs: nil)
        }
    }

    /// Dials over this Direct Wireless row alone: pinned to the saved Mac's key, or trusted on first use in a pairing
    /// window.
    private func dial(_ row: DirectRow, savedAs record: HostRecordV1?) {
        directoryDial = nil
        if let record { applyPrefs(record.prefs) }
        host = row.name
        port = "4433"
        hostKey = record?.fp ?? ""
        linkDial = LinkDial(name: row.name, host: row.name, port: 4433, row: row)
        connect()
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
    /// (Per-Window Aa).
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
        TextScale.offersOff(staged: windowAaState.map { $0.flags.contains(.staged) },
                            stageEnabled: windowAaCaps?.flags.contains(.stageEnabled))
    }

    /// The window wouldn't go as small as Aa asked: "“App” can’t get smaller than W×H pt — shown at N×".
    var windowAaClampNotice: String? {
        guard source.isWindow, let state = windowAaState, state.flags.contains(.minClamped),
              state.actualWidth > 0, state.actualHeight > 0 else { return nil }
        let app = sharedWindowApp ?? "This window"
        let shown = min(windowPane.width / CGFloat(state.actualWidth), windowPane.height / CGFloat(state.actualHeight))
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

    /// Canvas pixels per Mac point (the cover's 1:1 math): 2 on the virtual display, the shown display's own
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
        if leavingWindow { windowSharingEnded() }
        keepSource(SourceViewRules.normalized(source: new, view: view))
        guard controller != nil else { return }
        if leavingWindow { return reconnectNow() }
        applyGeometry(reconnectIfNeeded: true)
    }

    /// The Source from now on, saved as this device's choice.
    private func keepSource(_ new: SourceSelection) {
        source = new
        sourceChosen = true
        save()
    }

    /// The person chose a View (Follow Pointer moves Fit to Screen to Scale, which the virtual display can't follow).
    func chooseView(_ new: ViewMode) {
        view = new
        keepSource(SourceViewRules.choosingView(new, source: source))
        applyGeometry(reconnectIfNeeded: true)
    }

    /// A monitor from the host's DISPLAY_LIST: Fit to Screen (which mirrors every display) moves to that display at
    /// Scale; a physical Source keeps its sizing.
    func pickMonitor(_ id: UInt32) {
        keepSource(SourceViewRules.pickingMonitor(id, source: source))
        applyGeometry(reconnectIfNeeded: true)
        controller?.selectDisplay(id)
    }

    /// All Screens: that screen at the source's sizing (Fit to Screen moves to Scale), the pointer in its middle.
    func showScreen(_ id: UInt32) {
        keepSource(SourceViewRules.pickingMonitor(id, source: source))
        applyGeometry(reconnectIfNeeded: true)
        _ = multiScreen.choose(id)
    }

    /// The Host showed another screen (DISPLAY_SELECTED, ok): it is the Source now, at the same sizing. No geometry
    /// is sent: the Host is already at the size asked for.
    private func screenShown(_ id: UInt32) {
        guard case let .display(.physical(current, sizing)) = source, current != id else { return }
        keepSource(.display(.physical(displayID: id, sizing: sizing)))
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
    /// While a window is shared, it stays shared until another is picked.
    func chooseSingleWindow() {
        if sharesWindow { return openWindowPicker() }
        if !source.isWindow { sourceBeforeWindow = source }
        keepSource(.window(id: nil))
        guard phase == .inSession else { return }
        listWindowsForPick()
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
        aaWork = after(AaScale.debounce) { [weak self] in self?.applyGeometry(reconnectIfNeeded: false) }
    }

    // MARK: Per-Window Aa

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
    private func scheduleWindowAa(after delay: TimeInterval = AaScale.debounce) {
        guard source.isWindow else { return }
        windowAaWork?.cancel()
        windowAaWork = after(delay) { [weak self] in self?.sendWindowAa() }
    }

    /// The pane a shared window is sized for: the picture's, or on the Duo's cover what can be touched beside its strip
    /// (whose one-Mac-point-per-point picture never asks for a geometry: `geometryFrozen`).
    var windowPane: CGSize { layout.isCover ? coverPane : pane }

    /// The cover's touchable area was measured (or changed sides): a window shared there follows it.
    func coverPaneMeasured(_ size: CGSize) {
        guard size != coverPane else { return }
        coverPane = size
        if layout.isCover { scheduleWindowAa() }
    }

    private func sendWindowAa() {
        let pane = windowPane
        guard phase == .inSession, pendingWindow == nil, launchingApp == nil, case let .window(id?) = source,
              hostSupportsWindowAa, pane.width > 0, pane.height > 0 else { return }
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
        applyGeometry(reconnectIfNeeded: true)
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

    /// The pane settled at a new size (rotation, a posture, Split View): Fit to Screen follows it.
    func paneSettled(_ size: CGSize) {
        // The layouts iOS makes for its snapshots while the picture shows only in Picture in Picture never resize
        // the Mac's capture.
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

    /// Asks the Mac for what the Source, the View and the pane need now (nothing without a dial).
    private func applyGeometry(reconnectIfNeeded: Bool) {
        guard controller != nil, !geometryFrozen, !onlyInPiP else { return }
        switch geometryGuard.update(source: source, view: view, pane: pane, layout: layout,
                                    strictLossless: strictLossless) {
        case let .sentHandshake(g), let .sentResize(g):
            note("geometry request: mode \(g.mode) \(g.w)×\(g.h) @\(g.scale)x")
            SessionLog.shared.write("virtual_resize", "mode=\(g.mode) size=\(g.w)x\(g.h) scale=\(g.scale)")
        case .needsReconnect where reconnectIfNeeded && phase == .inSession:
            note("geometry needs a new connection")
            reconnectNow()
        default:
            break
        }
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
        // never pick one.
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
        if let dialHook, dialHook(host, port) { return }

        // A Host seen to be stock (this address or this key) gets no video offer in Strict Lossless; one never seen
        // is offered video, and its HELLO redials once without it if it turns out stock
        // (`onStockHostNeedsTileOnlyReconnect`).
        dialFidelity = darko.fidelityMode
        let speaksDarko = hostSpeaksDarko(host: host, port: port, fingerprint: fingerprint)
        dialDecoders = darko.videoDecoders(base: .glassAct(av1: av1), knownStockHost: speaksDarko.map { !$0 } ?? false)
        if let link = linkCandidate() {
            note("connecting over \(Self.linkName(link.kind)) to “\(link.name)”…")
            return start(over: link, standby: nil)
        }
        if linkDial?.row != nil {
            // Not listed (or refused), and it has no other address: a saved Mac is looked for first.
            if !startNearbySearch() { endAsNotNearby() }
            return
        }
        if startRace() { return }
        note(trustingOnFirstUse ? "connecting to a new host (trust on first use)…" : "connecting…")
        start(at: directoryDial?.current ?? HostDirectoryModel.address(host: host, port: port))
    }

    private func start(at address: HostAddress) {
        start(ViewerController(host: address.host, port: address.port, fingerprint: dialPin, identity: identity,
                               videoDecoders: dialDecoders, deviceName: Self.deviceName),
              route: .direct(address.kind))
    }

    private func start(over path: any PacketTransport, route: Route) {
        start(ViewerController(path: path, fingerprint: dialPin, identity: identity, videoDecoders: dialDecoders,
                               deviceName: Self.deviceName),
              route: route)
    }

    private func start(over link: LinkCandidate, standby: ICESession?) {
        pendingLink = (link, standby)
        start(over: NWPacketTransport.dial(link), route: .link(link.kind))
    }

    /// Wires a dial's controller and starts it: its callbacks, the darko session (attached before `start()`), the
    /// extras, then the handshake geometry (it rides HELLO_OK, so it is set before `start()`).
    private func start(_ controller: ViewerController, route: Route) {
        // The Mac's clipboard text replaces this device's (`applyInboundClipboard` needs a pasteboard; the controller
        // has no other inbound hook). Paste to Mac sends this device's text on a tap.
        let pasteboard = SessionPasteboard()
        pasteboard.holdsBack = { [weak self] in
            guard let self else { return true }
            return Self.holdsBackCopies(locked: self.locked, sceneActive: self.sceneActive, onlyInPiP: self.onlyInPiP)
        }
        controller.pasteboard = pasteboard
        curtain.dialWillStart(fingerprint: dialPin)
        controller.onStatus = { text in
            Self.log.notice("\(text, privacy: .public)")
            SessionLog.shared.text("status", text)
        }
        // Each callback does nothing once this controller is no longer the session's.
        let current = { [weak self, weak controller] () -> SessionModel? in
            guard let self, let controller, self.controller === controller else { return nil }
            return self
        }
        controller.onConnectionFailed = { current()?.handleConnectionFailure() }
        controller.onHostKeyChanged = { current()?.pinRefused(expected: $0, presented: $1) }
        controller.onHostEndedSession = { current()?.hostEndedSession($0) }
        controller.onIncompatibleHost = { current()?.handleIncompatibleHost($0) }
        controller.onHostNotice = { current()?.hostNoticeChanged($0) }
        controller.onConfigured = { _ in current()?.configured() }
        controller.onGeometryChanged = { current()?.geometryChanged($0) }
        controller.onHostDisplayChanged = {
            guard let model = current() else { return }
            model.hostDisplayWidth = model.currentHostDisplayWidth
        }
        controller.onDisplayPickerChanged = { current()?.displayPickerChanged() }
        controller.onDisplayList = { current()?.multiScreen.displayListArrived($0) }
        controller.onDisplaySelected = { current()?.multiScreen.displaySelected($0) }
        controller.onWindowList = { current()?.windowListArrived($0) }
        // Set before `attach`, which chains them.
        controller.onPictureReady = { current()?.pictureReady($0) }
        controller.onPathChange = { current()?.applyPath($0) }
        windowFlow.beginSession(singleWindow: source.isWindow)
        controller.singleWindow = windowFlow.userChoseSingleWindow
        // QUALITY at the handshake: the stock-host fallback's floor and motion for the mode (a darko Host gets
        // FIDELITY_SET as well, from the session).
        let fallback = StockHostFallbackPolicy.fallback(for: darko.fidelityMode)
        controller.setQualityPrefs(floor: Int(fallback.qualityFloor), motionPreference: fallback.motionPreference)
        // The path decides the sound's away: never the scene, which is `setSceneActive`.
        darko.attach(to: controller)
        darko.setSceneActive(sceneActive)
        darko.setDisplayRefresh(displayRefreshHz)
        self.controller = controller
        self.route = route
        geometryGuard.sink = controller
        dialGeneration += 1
        watchDarko(dialGeneration)
        applyPath(controller.pathInfo)

        // Handshake geometry: rides HELLO_OK, before any pixels, so it is asked for before the dial starts.
        applyGeometry(reconnectIfNeeded: false)
        if services.startsControllers { controller.start() }
        directLinks?.setConnected(true)
        pip.refresh()
    }

    // MARK: The path race

    /// Races a saved Mac's paths (`ConnectionPathSelector`): its addresses, Direct Wireless when it was reached over it
    /// before or the person asked to search nearby, and the Zero-VPN relay when it is on. `warmRelay`: the relay kept
    /// beside a link that failed. False, with nothing started: the one address is the only way (or no saved Mac's).
    private func startRace(warmRelay: ICESession? = nil) -> Bool {
        guard let dial = directoryDial else { return false }
        // Nil once it left My Hosts: its addresses still race.
        let record = dialRecord
        let relay = identity.flatMap { try? RelaySigner(identity: $0) }.flatMap { signer in
            record.flatMap { RelayDialConfiguration(record: $0, signer: signer, deviceName: Self.deviceName,
                                                    defaults: services.defaults) }
        }
        var findNearby: (@Sendable () async -> LinkCandidate?)?
        if let links = directLinks, let record,
           nearbyRequested || links.isRememberedP2P(fp: record.fp) || links.askedNearby {
            findNearby = { await links.nearbyCandidate(for: record, within: ConnectionPathSelector.nearbyBudget) }
        }
        guard dial.addresses.count > 1 || relay != nil || findNearby != nil else { return false }

        let addresses = reachableAddresses(of: dial)
        note("finding a path to “\(sessionName)”: its addresses\(findNearby == nil ? "" : ", Direct Wireless")"
             + (relay == nil ? "…" : " and the relay…"))
        SessionLog.shared.write("path_select", "addresses=\(addresses.count)")
        dialGeneration += 1
        guard services.startsControllers else { return true }
        let generation = dialGeneration
        let identity = self.identity
        selectorTask = Task { [weak self] in
            let winner = await ConnectionPathSelector.select(
                addresses: addresses, fingerprint: dial.fingerprint, identity: identity, deviceName: Self.deviceName,
                findNearby: findNearby, relay: relay, warmRelay: warmRelay)
            // Cancelled or superseded meanwhile: a newer dial's own race is left alone.
            guard let self, generation == self.dialGeneration else { return winner.discard() }
            self.raceFinished(winner)
        }
        return true
    }

    private func reachableAddresses(of dial: DirectoryDial) -> [HostAddress] {
        ConnectionPathSelector.reachable(dial.addresses, on: network ?? pathMonitor?.current)
    }

    /// Looks for a saved Mac with no address over Direct Wireless, and dials it once it is listed. False, with nothing
    /// started: a row in its pairing window, which only its own listing names.
    private func startNearbySearch() -> Bool {
        guard let links = directLinks, let record = savedMac(dialPin) else { return false }
        note("looking for “\(sessionName)” over Direct Wireless…")
        dialGeneration += 1
        let generation = dialGeneration
        selectorTask = Task { [weak self] in
            let link = await links.nearbyCandidate(for: record, within: ConnectionPathSelector.nearbyBudget)
            guard let self, generation == self.dialGeneration else { return }
            if let link { self.raceFinished(.link(link, standby: nil)) } else { self.endAsNotNearby() }
        }
        return true
    }

    private func endAsNotNearby() {
        end(because: "“\(sessionName)” isn’t nearby",
            "Keep this device close to the Mac with Wi-Fi on, then tap Search Nearby.")
    }

    /// Internal for the tests.
    func raceFinished(_ winner: ConnectionPathSelector.Winner<ICESession>) {
        selectorTask = nil
        guard controller == nil, !locked, sceneActive else {
            // The app left (or the lock came up) meanwhile: race again on the return.
            winner.discard()
            if controller == nil { resumeOnForeground = true }
            return
        }
        switch winner {
        case .direct(let address):
            dial(at: address)
        case .link(let link, let standby):
            note("path: \(Self.linkName(link.kind)) to “\(link.name)”"
                 + (standby == nil ? "" : " (the relay kept warm until it is up)"))
            start(over: link, standby: standby)
        case .relay(let ice):
            guard let path = ice.usablePath() else { return raceFinished(.unanswered(otherKey: nil)) }
            iceSession = ice
            note("path: the Zero-VPN relay")
            start(over: path, route: .relay)
        case .unanswered(let address?):
            // Dialed, pinned, so the person hears that the Mac's key changed (`handleHostKeyChanged`).
            dial(at: address)
        case .unanswered:
            // Dialed all the same, pinned (`DirectoryDial.fallback`).
            if let dial = directoryDial, let address = dial.fallback(among: reachableAddresses(of: dial)) {
                return self.dial(at: address)
            }
            note("no path to “\(sessionName)”")
            continueAfterFailure(code: nil, wasInSession: false, reason: "no address or relay answered")
        }
    }

    /// Dials the saved Mac at `address`, one of its own.
    private func dial(at address: HostAddress) {
        directoryDial?.select(address)
        host = address.host
        port = String(address.port)
        dialHost = address.host
        dialPort = address.port
        note("path: \(address.host):\(address.port) (\(address.kind.rawValue))")
        start(at: address)
    }

    /// The link this dial runs over at once: the one whose Mac is asking its user, a saved Mac's USB cable, or the nearby
    /// Mac or Direct Wireless row chosen.
    /// Nil once it is no longer listed, or refused.
    private func linkCandidate() -> LinkCandidate? {
        if phase.approvalCode != nil, let link = approvalLink, link.host == dialHost, link.pin == dialPin {
            return link.candidate
        }
        guard let links = directLinks else { return nil }
        guard let dial = linkDial else {
            return dialRecord.flatMap { links.usbCandidate(for: $0, nearbyName: nil) }
        }
        if let row = dial.row {
            guard let c = links.candidate(for: row), !links.isRefused(c) else { return nil }
            return c
        }
        return links.usbCandidate(for: nil, nearbyName: dial.name)
    }

    static func linkName(_ kind: PacketPathInfo.Kind) -> String {
        kind == .usb ? "USB" : kind == .peerToPeer ? "Direct Wireless" : "a nearby link"
    }

    /// A dial started, or its packet path changed (an ICE pair re-selected, a relay took over): the badge, the sound's
    /// away and Auto-Unlock's relayed rule for it under this dial's route. USB is home ("Direct · USB"), Direct
    /// Wireless away ("Direct · P2P Wi-Fi"), as the path's kind says.
    func applyPath(_ info: PacketPathInfo) {
        let kind: HostAddress.Kind? = if case let .direct(k)? = route { k } else { nil }
        darko.setAway(DarkoViewerSession.isAwayPath(info) || (kind.map { $0 != .lan } ?? false))
        pathLabel = RelayPathLabel.text(for: info, directKind: kind, directHost: dialHost)
        autoUnlock?.path = info.route == .relayed ? .relayed : .direct
    }

    /// A route change can strand a socket without closing it. Give a live session one Host ping to show that it
    /// survived the change, then redial without waiting for the ordinary liveness watchdog.
    private func networkChanged(_ snapshot: NetworkSnapshot) {
        let previous = network
        network = snapshot
        guard snapshot.status == .satisfied else {
            networkRecovery?.cancel()
            networkRecovery = nil
            return
        }
        guard let previous, Self.networkChangeNeedsNewPath(
            route: route, dialing: selectorTask != nil || pendingRedial != nil, from: previous, to: snapshot)
        else { return }
        networkRecovery?.cancel()
        guard let controller else { return recoverNetworkPath() }
        let changedAt = MonotonicClock.nowUS
        networkRecovery = Task { [weak self, weak controller] in
            // Two of the Host's pings (one a second): all it sends while the picture and the lease are paused.
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let controller else { return }
            let heardFromMac = await withCheckedContinuation { continuation in
                controller.queue.async {
                    continuation.resume(returning: controller.engine.lastControlRxUS >= changedAt)
                }
            }
            guard !Task.isCancelled, let self, self.controller === controller else { return }
            self.networkRecovery = nil
            if !heardFromMac { self.recoverNetworkPath() }
        }
    }

    private func recoverNetworkPath() {
        note("the network changed: choosing a path to “\(sessionName)” again")
        SessionLog.shared.write("path_reselect", "interfaces=\(network?.availableInterfaces.count ?? 0)")
        let fingerprint = dialPin.isEmpty ? observedHostKey ?? "" : dialPin
        if directoryDial == nil, !fingerprint.isEmpty, let record = savedMac(fingerprint),
           let dial = DirectoryDial(fingerprint: record.fp, name: record.name,
                                    addresses: dialOrder(record).filter { otherPin(for: $0, than: record.fp) == nil }) {
            directoryDial = dial
            linkDial = nil
            host = dial.current.host
            port = String(dial.current.port)
            hostKey = dial.fingerprint
        } else if directoryDial == nil {
            host = dialHost
            port = String(dialPort)
        }
        moveSession()
    }

    /// Ends the session and dials its Mac again on the best path now, or once the app is back in front and unlocked.
    private func moveSession() {
        endSession(keepWindowChoice: true)
        guard !locked, sceneActive else {
            resumeOnForeground = true
            return
        }
        phase = .reconnecting(attempt: 1)
        connect()
    }

    /// Whether a session may have lost its route. USB uses its own cable. Other sessions follow the preferred
    /// interface and its gateways, or the first local interface for a LAN address.
    nonisolated static func networkChangeNeedsNewPath(route: Route?, dialing: Bool, from old: NetworkSnapshot,
                                                      to new: NetworkSnapshot) -> Bool {
        guard route != nil || dialing, new.status == .satisfied else { return false }
        if old.status != .satisfied { return true }
        if route == .link(.usb) {
            guard let cable = old.availableInterfaces.first(where: { $0.type == .wiredEthernet }) else { return false }
            return !new.availableInterfaces.contains(cable)
        }
        func preferred(_ path: NetworkSnapshot) -> NetworkSnapshot.Interface? {
            if route == .direct(.lan) {
                return path.availableInterfaces.first { $0.type == .wifi || $0.type == .wiredEthernet }
            }
            if route == .link(.peerToPeer) { return path.availableInterfaces.first { $0.type == .wifi } }
            if route == .direct(.tailscale) || route == .direct(.magicDNS) {
                return path.availableInterfaces.first { $0.type == .other }
            }
            return nil
        }
        return old.availableInterfaces.first != new.availableInterfaces.first || preferred(old) != preferred(new)
            || old.gateways != new.gateways
    }

    /// The canvas's screen: its refresh rate, for the sound.
    func noteDisplayRefresh(_ hz: Double) {
        guard hz > 0, hz != displayRefreshHz else { return }
        displayRefreshHz = hz
        darko.setDisplayRefresh(hz)
    }

    /// A saved Mac's addresses in dial order (`HostDialOrder`). A `.local` name counts as on this network: nothing here
    /// says otherwise, and a wrong guess only costs the race's short grace.
    private func dialOrder(_ record: HostRecordV1) -> [HostAddress] {
        let networks = OnLinkNetworks.current()
        return HostDialOrder.ordered(record.addrs, lastWorking: workingAddresses[record.fp],
                                     onLink: { networks.contains(host: $0.host) || OnLinkNetworks.mDNSName($0.host) != nil })
    }

    /// Connect to a directory entry: always with its pinned key (no trust on first use), at every address it was
    /// saved with. A different local pin for the first address is "Key changed", confirmed by the person first;
    /// another address pinned here to a different key is left out. A Mac paired over Direct Wireless has no address:
    /// it is dialed over that alone.
    func connect(to record: HostRecordV1) {
        let addresses = dialOrder(record)
        guard let address = addresses.first else {
            return dial(DirectRow(service: "", name: record.name, match: .saved(fingerprint: record.fp)),
                        savedAs: record)
        }
        if let pinned = otherPin(for: address, than: record.fp) {
            pinConflict = PinConflict(record: record, address: address, localFingerprint: pinned)
            return
        }
        for a in HostDirectoryRules.seedablePins(for: record, localPin: pin) {
            // Only where nothing is pinned in any spelling: keys that disagree across spellings (an older Viewer's)
            // stay for the person to settle; the dial still pins the directory's key.
            _ = try? knownHosts.seed(host: a.host, port: a.port, fingerprint: record.fp)
        }
        dial(record, at: addresses)
    }

    /// The saved Mac with this key, as My Hosts has it now.
    private func savedMac(_ fingerprint: String) -> HostRecordV1? {
        let fp = HostRecordV1.canonicalFingerprint(fingerprint)
        return directory.hosts.first { HostRecordV1.canonicalFingerprint($0.fp) == fp }
    }

    /// The key this device pins for `address`, if any.
    private func pin(_ address: HostAddress) -> String? {
        knownHosts.fingerprint(host: address.host, port: address.port)
    }

    /// The key this device pins for `address` when it isn't `fingerprint`.
    private func otherPin(for address: HostAddress, than fingerprint: String) -> String? {
        guard case let .keyChanged(local, _) = HostDirectoryRules.checkPin(localFingerprint: pin(address),
                                                                           directoryFingerprint: fingerprint)
        else { return nil }
        return local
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
        let others = dialOrder(conflict.record).filter { $0.pinKey != conflict.address.pinKey }
        dial(conflict.record, at: [conflict.address] + others)
    }

    func cancelKeyChange() { pinConflict = nil }

    /// The record's prefs, then its addresses in that order, each pinned to its key (never trust on first use): every
    /// one but those pinned on this device to another key.
    private func dial(_ record: HostRecordV1, at addresses: [HostAddress]) {
        applyPrefs(record.prefs)
        guard controller == nil, selectorTask == nil,
              let dial = DirectoryDial(fingerprint: record.fp, name: record.name,
                                       addresses: addresses.filter { otherPin(for: $0, than: record.fp) == nil })
        else { return }
        directoryDial = dial
        host = dial.current.host
        port = String(dial.current.port)
        hostKey = dial.fingerprint
        connect()
    }

    // MARK: Addresses and Hosts remembered on this device

    private static let hostKindKey = "darko.ios.hostSpeaksDarko"

    /// The address each saved Mac last connected at on this device.
    private var workingAddresses: WorkingAddresses {
        WorkingAddresses(key: "darko.ios.workingAddress", defaults: services.defaults)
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

    /// Watches this dial's darko session: its HELLO (the Host is remembered as darko or stock), its features, and the
    /// hidden picture (input waits for it).
    private func watchDarko(_ generation: Int) {
        onNextChange(of: {
            _ = darko.hostCapsKnown
            _ = darko.hostSupportsDarko
            _ = darko.activeFeatures
            _ = darko.shouldBlockInput
        }) { [weak self] in self?.darkoChanged(generation) }
    }

    private func darkoChanged(_ generation: Int) {
        guard generation == dialGeneration, controller != nil else { return }
        darko.setInputLeaseSuspended(contentPaused)
        if darko.hostCapsKnown {
            noteHost(speaksDarko: darko.hostSupportsDarko)
            autoUnlockSessionReady()
        }
        syncInputGate()
        // The Mac's menus once `.menuBar` is in force; the curtain the saved Mac asks for once
        // `.privacyCurtain` is; the picture may have shown (Strict Lossless's first exact keyframe).
        menus.featuresChanged(menuBar: darko.activeFeatures.contains(.menuBar))
        requestAppsIfReady()
        curtain.extHelloArrived(fingerprint: observedHostKey, curtainOnConnect: savedRecord?.curtainOnConnect == true)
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
    /// Viewer's), and the input the shut gate drops (counted there, a click logged as it happens).
    private func wireDarko() {
        darko.onLog = { line in SessionLog.shared.text("darko", line) }
        curtain.onLog = darko.onLog
        inputGate.onDropped = { [weak self] kind, b in self?.darko.noteAppInputDropped(kind: kind, b: b) }
        darko.onStockHostNeedsTileOnlyReconnect = { [weak self] in self?.stockHostNeedsTileOnlyReconnect() }
        darko.onLockState = { [weak self] state in
            self?.autoUnlock?.lockStateArrived(state)
            self?.macLockMayHaveChanged()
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
        darko.onAppList = { [weak self] list in self?.appListArrived(list) }
        darko.onAppLaunchResult = { [weak self] result in self?.appLaunchEnded(result) }
        darko.onHumanTextResult = { [weak self] result in self?.compose.answered(result) }
        dictation.onText = { [weak self] text, final in self?.compose.dictated(text, final: final) }
        dictation.onEnd = { [weak self] in self?.compose.endDictation() }
        dictation.onStart = { [weak self] in
            self?.remoteMic.end(.dictationStarted)
            DeviceMicrophone.stopCurrentForDictation()
        }
        dictation.microphoneFree = { [weak self] in
            await self?.remoteMic.microphoneClosed()
            await DeviceMicrophone.waitUntilSessionReleased()
        }
        dictation.onListening = { [weak self] on in self?.microphone(.dictation, on) }
        darko.onRemoteMicCaps = { [weak self] caps in self?.remoteMic.capsArrived(caps) }
        darko.onRemoteMicState = { [weak self] state in self?.remoteMic.stateArrived(state) }
        darko.onMenuBarTree = { [weak self] tree in self?.menus.treeArrived(tree) }
        darko.onMenuBarResult = { [weak self] result in self?.menus.resultArrived(result) }
        darko.onCurtainState = { [weak self] state in
            self?.curtain.stateArrived(state)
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
    /// redial on its way) or another window's (a window just picked), open once it shows (if the rest allows).
    private func syncInputGate() {
        if blocksInputForPicture || contentPaused {
            guard inputGate.isOpen else { return }
            inputGate.close()
            controller?.releaseHeldInput()
        } else {
            openInputIfAllowed()
        }
    }

    private var blocksInputForPicture: Bool {
        darko.shouldBlockInput || switcher.awaitingPictureForWindowID != nil || launchingApp != nil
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

    /// The handshake configured the canvas: wait for a picture before showing it, so the screen never sits black.
    /// Single Window asks the host for its windows first.
    private func configured() {
        sendsScrollPhases = controller?.sendsScrollPhases ?? false
        let isAutoReconnect = if case .reconnecting = phase { true } else { reconnect.attempts > 0 }
        approvalWaitStarted = nil
        linkReady()
        reconnect.sessionEstablished()
        // Auto-Unlock is keyed by the pin this dial made (before a first use's key is remembered below).
        startAutoUnlock(trustOnFirstUse: trustingOnFirstUse)
        rememberHostKeyIfNew()
        recordVerifiedHost(restoringRemoved: !isAutoReconnect)
        // Only a direct path is a saved address that worked: the relay or a link standing in for the addresses says
        // nothing about them (the first address would otherwise jump the queue, and go into Recent, every time).
        if let dial = directoryDial, case .direct? = route {
            workingAddresses.remember(dial.current, fingerprint: dial.fingerprint)
            remember(Self.formatRecent(host: dial.current.host, port: dial.current.port))
            save()
        }
        geometryGuard.sessionStarted()
        contentPaused = false
        phase = .loadingPicture
        syncContentPause()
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
                if phase != .inSession { phase = .choosingWindow }
                requestWindows()
            case .presentFullDisplay:
                if sharesWindow {
                    windowSharingEnded()
                    keepSource(.window(id: nil))
                }
                presentOnFirstPicture()
            case .presentPickedWindow:
                presentOnFirstPicture()
            }
        }
    }

    /// Shows the session once the canvas has a picture: `onPictureReady` says when, unless it came before this.
    private func presentOnFirstPicture() {
        guard phase != .inSession, !awaitingPicture, let controller else { return }
        awaitingPicture = true
        // On the next turn: the session never opens in the middle of the caller's actions.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.controller === controller, controller.hasPictureNow,
                  let grid = controller.configuredGrid() else { return }
            self.pictureReady(grid)
        }
    }

    /// A picture is in the canvas: show the session if it was waiting for one.
    private func pictureReady(_ grid: TileGrid) {
        if let window = pendingWindow, switcher.pictureReady() {
            pictureWait?.cancel()
            pendingWindow = nil
            windowShared(window.id, app: window.app, title: window.title)
            if let next = switcher.takeQueuedPick() { pickWindow(next) }
            apply([.presentPickedWindow])
            syncInputGate()
        }
        guard awaitingPicture else { return }
        awaitingPicture = false
        self.grid = grid
        gridGeneration += 1
        phase = .inSession
        connectHint = nil
        // The screen stays awake for a live session, never behind the app lock.
        holdsAwake = !locked
        SessionLog.shared.write("presenting", "canvas=\(grid.width)x\(grid.height)")
        openInputIfAllowed()
        // The pane may have settled while the picture was on its way.
        applyGeometry(reconnectIfNeeded: false)
        pip.refresh()
        remoteMic.startForMacIfAllowed()
    }

    private func geometryChanged(_ grid: TileGrid) {
        // A rebuilt Host engine starts with content unpaused.
        contentPaused = false
        syncContentPause()
        switcher.canvasChanged()
        if launchUnanswered { launchCanvasChanged = true }
        if phase == .inSession {
            self.grid = grid
            gridGeneration += 1
        }
    }

    private func displayPickerChanged() {
        if let controller { displayPicker = controller.displayPicker }
    }

    private func windowListArrived(_ windows: [WireWindow]) {
        guard !macPictureLocked else { return }
        openWindows = windows
        picker.setWindows(windows.map { .init(id: $0.windowID, app: $0.appName, title: $0.title) })
        let ids = windows.map(\.windowID)
        let action = windowFlow.receivedWindowList(ids)
        if switcher.listed(ids) { pickRefused() }
        if case .restoreWindow(let id) = action {
            windowsLoading = false
            switcher.stopped()
            pickWindow(id)
            return
        }
        if action == .showPicker, sharesWindow, phase != .inSession {
            windowSharingEnded()
            keepSource(.window(id: nil))
        }
        guard action == .showPicker || windowChoices != nil else { return }
        windowsLoading = false
        windowChoices = windows
        // The window picker covers Picture in Picture.
        pip.refresh()
    }

    /// The gate opens only with a live picture (shown, not hidden until a stock Host's first exact keyframe),
    /// unlocked, in front. A new session first lifts any modifier a crash may have left down on the Mac
    /// (`ConnectRelease`).
    private func openInputIfAllowed() {
        guard let controller, phase == .inSession, !locked, sceneActive, !contentPaused, !blocksInputForPicture
        else { return }
        let fresh = !inputGate.isOpen
        inputGate.open(to: controller)
        if fresh { ConnectRelease.send(to: controller) }
    }

    func connectionInfoVisibilityChanged(_ visible: Bool) {
        throughputTimer?.invalidate()
        throughputTimer = nil
        guard visible else { return }
        throughputTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sampleConnectionInfo() }
        }
        sampleConnectionInfo()
    }

    private func sampleConnectionInfo() {
        guard let controller else { return }
        controller.bandwidthSummary { [weak self, weak controller] line in
            guard let self, let controller, self.controller === controller, self.throughputTimer != nil else { return }
            self.throughput = line
        }
        rttText = controller.transportRTTMedianUS.map { Self.milliseconds(Double($0) / 1000) }
    }

    /// The Mac's display width (HOST_DISPLAY) for the deck and the cover, while a display is shared: a picked
    /// window's canvas is the window, so the Mac display's width last reported would size it wrongly.
    private var currentHostDisplayWidth: Int? {
        source.isWindow ? nil : controller?.hostDisplaySize?.width
    }

    /// "12.3 ms".
    static func milliseconds(_ ms: Double) -> String { String(format: ms < 10 ? "%.1f ms" : "%.0f ms", ms) }

    /// The median time from capture on the Mac to presentation here.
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
    private func recordVerifiedHost(restoringRemoved: Bool) {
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
        note("reconnecting to apply a change")
        endSession(keepWindowChoice: true)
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

    /// Ends the session (or the dial) and says why.
    private func end(because title: String, _ text: String, kind: Notice.Kind = .problem) {
        endSession()
        notice = .init(kind: kind, title: title, text: text)
    }

    /// Ends the session to dial it again once the app is back in front and unlocked.
    private func leaveSession(_ why: String) {
        note(why)
        endSession(keepWindowChoice: true)
        resumeOnForeground = true
    }

    private func endSession(keepWindowChoice: Bool = false) {
        pendingRedial?.cancel()
        pendingRedial = nil
        selectorTask?.cancel()
        selectorTask = nil
        backgroundSettle?.cancel()
        pipEndSettle?.cancel()
        upgradeWake?.cancel()
        aaWork?.cancel()
        windowAaWork?.cancel()
        pendingLink?.standby?.close()
        pendingLink = nil
        controller?.releaseHeldInput()
        dropController()
        reconnect.reset()
        approvalWaitStarted = nil
        askedHowToJoin = false
        signInGeneration += 1
        signInPassword = ""
        signInError = nil
        signInBusy = false
        connectHint = nil
        if !keepWindowChoice {
            windowFlow.reset() // the next Connect re-picks a window
            windowSharingEnded()
            if source.isWindow { source = .window(id: nil) }
            openWindows = []
            picker = WindowPickerState()
            switcher = WindowSwitcher()
            endComposing()
        }
        phase = .idle
        holdsAwake = false
        curtain.dialEnded(redials: keepWindowChoice)
    }

    /// The connection is over, ended here or lost: its controller goes, and with it everything its Mac reported and
    /// everything that ran over it. What a redial needs (the phase, the window choice, the curtain's) stays.
    private func dropController() {
        fileDrop.sessionEnded()
        fileFetch.interrupt("The connection ended. Get the file again.")
        remoteMic.end(.disconnected)
        awaitingPicture = false
        dialGeneration += 1
        connectionInfoVisibilityChanged(false)
        networkRecovery?.cancel()
        networkRecovery = nil
        inputGate.close()
        onReleaseHeldInput?()
        darko.detach()
        controller?.stop()
        controller = nil
        remoteMic.capsArrived(nil)
        fakeObservedHostKey = nil
        closeICE()
        autoUnlock?.sessionEnded()
        multiScreen.sessionEnded()
        menus.disconnected()
        geometryGuard.beginSession()
        grid = nil
        route = nil
        pathLabel = nil
        rttText = nil
        throughput = nil
        hostNotice = nil
        hostNoticeCode = HostNotice.none
        hostDisplayWidth = nil
        displayPicker = DisplayPicker()
        windowChoices = nil
        windowsLoading = false
        appListNeeded = false
        pictureWait?.cancel()
        pendingWindow = nil
        switcher.discardPending()
        endLaunch()
        launchUnanswered = false
        dictation.cancel()
        sendsScrollPhases = false
        contentPaused = false
        backgroundVideoPaused = false
        windowAaFitSent = false
        // Direct Wireless may browse again (`NearbyPolicy` stops it while connected).
        directLinks?.setConnected(false)
        // Picture in Picture ends with the session (and lets the audio session go).
        pip.end(.sessionEnded)
    }

    /// The window is up (again): its nearby links browse (a no-op while they already do).
    func windowOpened() {
        start()
        // Closed and opened again: `windowClosed` stopped the nearby links (starting twice is a no-op).
        if services.browsesNearby {
            if phase != .inSession { nearby.start() }
            directLinks?.start()
        }
    }

    /// The window went away (closed in the app switcher): so does its session, and its nearby links stop browsing
    /// (Bonjour and Direct Wireless).
    func windowClosed() {
        endBackgroundTask()
        defer {
            nearby.stop()
            directLinks?.stop()
        }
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
    /// This window keeps the screen awake: a picture shows and the app lock is open. Internal set for
    /// the tests (the session sets it on the picture, the lock and the end).
    @ObservationIgnored var holdsAwake = false {
        didSet {
            guard holdsAwake != oldValue else { return }
            Self.awakeHolders += holdsAwake ? 1 : -1
            UIApplication.shared.isIdleTimerDisabled = Self.awakeHolders > 0
        }
    }

    // MARK: - Single Window picker

    /// A window's picture has arrived.
    var sharesWindow: Bool { if case .window(id: .some) = source { true } else { false } }

    /// The session controls this connection's Host offers.
    var offersFileDrop: Bool { offers([.fileDrop, .inputLease]) }
    var offersFileFetch: Bool { offers([.fileFetch, .inputLease]) }

    func offers(_ feature: DarkoFeatures) -> Bool { (fakeHost?.features ?? darko.activeFeatures).contains(feature) }

    /// Asks the Mac for its windows with nothing shared yet; the picker opens as they come.
    private func listWindowsForPick() {
        guard let controller else { return }
        windowFlow.reset()
        windowFlow.beginSession(singleWindow: true)
        apply(windowFlow.sessionConfigured(hostSupportsWindowList: controller.hostSupportsWindowList()))
    }

    /// The Mac's windows, and the apps it could open, afresh.
    private func requestWindows() {
        note("loading window list…")
        windowsLoading = true
        controller?.requestWindowList()
        appListToken &+= 1
        appListNeeded = true
        requestAppsIfReady()
    }

    private func requestAppsIfReady() {
        guard appListNeeded, !macPictureLocked, windowChoices != nil || windowFlow.windowListRequested else { return }
        if darko.sendAppListRequest(token: appListToken) { appListNeeded = false }
    }

    /// The picker over a shared window, at once with what was last listed.
    func openWindowPicker() {
        guard controller != nil, phase == .inSession, !macPictureLocked else { return }
        showPicker()
        requestWindows()
    }

    private func showPicker() {
        picker.query = ""
        launchProblem = nil
        windowChoices = openWindows
        pip.refresh()
    }

    /// The person chose a window: a card in the picker, or a move of the switcher.
    func pickWindow(_ id: UInt32) {
        guard let window = openWindows.first(where: { $0.windowID == id }) else { return }
        endLaunch()
        guard switcher.pick(id) else {
            // Already shared, or queued behind a pick.
            if sharesWindow { windowChoices = nil }
            syncInputGate()
            return
        }
        launchUnanswered = false
        // The log names the window by its number only: never its app or its title (they say what's on the Mac).
        note("sharing window \(id)…")
        // Nothing held goes on in the new window, and nothing is tapped into it before it shows.
        onReleaseHeldInput?()
        windowAaWork?.cancel()
        pendingWindow = .init(id: id, app: window.appName, title: window.title)
        windowChoices = nil
        windowFlow.cancelledPicker()
        if phase != .inSession {
            awaitingPicture = false
            phase = .loadingPicture
        }
        syncInputGate()
        controller?.selectWindow(id)
        waitForPicture()
    }

    /// The window switcher: the next (1) or previous (-1) open window.
    func switchWindow(_ step: Int) {
        if let id = switcher.neighbor(step) { pickWindow(id) }
    }

    private func waitForPicture() {
        pictureWait?.cancel()
        pictureWait = after(Self.pictureWaitSeconds) { [weak self] in
            guard let self else { return }
            // A silent Mac may still switch. Confirm the last shown window on a fresh connection.
            if switcher.confirmedID == nil {
                windowSharingEnded()
                windowFlow.reset()
                keepSource(.window(id: nil))
            }
            reconnectNow()
        }
    }

    /// `id` is the window shared from now on: picked here, or a launched app's.
    private func windowShared(_ id: UInt32, app: String, title: String) {
        let entering = !sharesWindow
        windowChoices = nil
        if !windowFlow.userChoseSingleWindow { windowFlow.beginSession(singleWindow: true) }
        windowFlow.pickedWindow(id)
        controller?.singleWindow = windowFlow.sharingSingleWindow || windowFlow.awaitingUnlockForPicker
        sharedWindowApp = app.isEmpty ? "Window" : app
        sharedWindowTitle = title
        picker.used(.init(id: id, app: app, title: title))
        if entering { enterPaneFit() }
        keepSource(.window(id: id))
        if phase != .inSession { phase = .loadingPicture }
        windowAaFitSent = false
        // Entering, the switcher's row takes its place under the picture first: the window is sized once, for the pane
        // that leaves (`paneSettled` asks sooner).
        scheduleWindowAa(after: entering ? LayoutTransition.settleDelay + AaScale.debounce + 0.1 : AaScale.debounce)
    }

    /// On a phone and the Duo's cover a window opens at 100 %: sized for this pane by the Mac, and shown whole.
    private func enterPaneFit() {
        guard layout.isPhone || layout.isCover else { return }
        windowAa = 1.0
        guard layout.isPhone, hostSupportsWindowAa, view != .fit else { return }
        viewBeforeWindow = view
        view = .fit
    }

    /// No window is shared any more (Home, the full display, the Mac's lock, another Source).
    private func windowSharingEnded() {
        switcher.stopped()
        pendingWindow = nil
        pictureWait?.cancel()
        windowAaWork?.cancel()
        windowAaFitSent = false
        sharedWindowApp = nil
        sharedWindowTitle = nil
        if let viewBeforeWindow { view = viewBeforeWindow }
        viewBeforeWindow = nil
    }

    /// The Mac didn't share the window picked: back to the one it still shares, or to choosing.
    private func pickRefused() {
        pictureWait?.cancel()
        pendingWindow = nil
        if let next = switcher.takeQueuedPick() { pickWindow(next) }
        guard switcher.awaitingPictureForWindowID == nil else { return }
        if switcher.confirmedID == nil {
            windowSharingEnded()
            keepSource(.window(id: nil))
            windowFlow.reopenPicker()
            if phase != .inSession { phase = .choosingWindow }
            showPicker()
            requestAppsIfReady()
        } else {
            scheduleWindowAa()
        }
        syncInputGate()
    }

    /// Home: the Mac takes its window back (its own size and place, at once: `WindowAction.endSession`), and the picker
    /// opens over its full display.
    func goHomeFromSingleWindow() {
        guard sharesWindow, controller != nil, phase == .inSession else { return }
        note("the shared window goes back to the Mac")
        endWindowSharing()
        keepSource(.window(id: nil))
        listWindowsForPick()
        showPicker()
    }

    private func endWindowSharing() {
        onReleaseHeldInput?()
        controller?.releaseHeldInput()
        controller?.windowControl(action: WindowAction.endSession)
        launchUnanswered = false
        windowSharingEnded()
    }

    /// The picker's Show Full Display: a window still shared goes back to the Mac, and the display Source returns.
    func showFullDisplay() {
        if sharesWindow { endWindowSharing() }
        keepSource(.window(id: nil))
        cancelWindowPicker()
    }

    func cancelWindowPicker() {
        guard windowChoices != nil else { return }
        windowChoices = nil
        endLaunch()
        if sharesWindow {
            syncInputGate()
            return
        }
        windowFlow.cancelledPicker()
        if phase == .inSession {
            // Still sharing the whole display: back to the display Source it was.
            windowFlow.beginSession(singleWindow: false)
            controller?.singleWindow = false
            keepSource(SourceViewRules.normalized(source: sourceBeforeWindow ?? .display(.fitted(aa: aa)), view: view))
            // A session that began with a window has asked the Mac for no geometry yet.
            applyGeometry(reconnectIfNeeded: true)
            syncInputGate()
        } else {
            cancel()
        }
    }

    // MARK: Opening one of the Mac's apps

    private func appListArrived(_ list: DarkoAppList) {
        guard !macPictureLocked, list.token == appListToken, list.status == .ok else { return }
        picker.setApps(list.apps)
    }

    /// Opens an app on the Mac; its window is the one shared once it has one.
    func launch(_ app: DarkoAppEntry) {
        guard launchingApp == nil, pendingWindow == nil else { return }
        appLaunchToken &+= 1
        launchProblem = nil
        guard let launch = DarkoAppLaunch(token: appLaunchToken, shareWindow: true, bundleID: app.bundleID),
              darko.sendAppLaunch(launch) else {
            launchProblem = "This Mac can’t open apps from here."
            return
        }
        note("opening an app on the Mac…")
        launchingApp = app
        launchUnanswered = true
        launchCanvasChanged = false
        syncInputGate()
        launchWait = after(Self.launchWaitSeconds) { [weak self] in
            self?.endLaunch()
            self?.launchProblem = "The Mac didn’t answer. Try again."
            self?.syncInputGate()
        }
    }

    private func endLaunch() {
        launchWait?.cancel()
        launchingApp = nil
    }

    private func appLaunchEnded(_ result: DarkoAppLaunchResult) {
        guard result.token == appLaunchToken, launchUnanswered else { return }
        launchUnanswered = false
        let app = result.appName.isEmpty ? launchingApp?.name ?? "The app" : result.appName
        let cancelled = launchingApp == nil
        endLaunch()
        guard result.status == .ok, result.windowID != 0 else {
            if cancelled { return }
            launchProblem = Self.launchProblem(result.status, app: app)
            if result.status == .launchedNoWindow, windowChoices != nil { requestWindows() }
            syncInputGate()
            return
        }
        let id = result.windowID
        if !openWindows.contains(where: { $0.windowID == id }) {
            openWindows.append(WireWindow(windowID: id, appName: app, title: result.windowTitle,
                                          thumbFormat: WindowThumbFormat.none, thumbWidth: 0, thumbHeight: 0, thumb: []))
        }
        onReleaseHeldInput?()
        let pictureShown = launchCanvasChanged && controller?.hasPictureNow == true
        switcher.adopt(id, canvasChanged: launchCanvasChanged, pictureShown: pictureShown)
        windowChoices = nil
        if pictureShown {
            windowShared(id, app: app, title: result.windowTitle)
            apply([.presentPickedWindow])
        } else {
            pendingWindow = .init(id: id, app: app, title: result.windowTitle)
            windowFlow.cancelledPicker()
            if phase != .inSession { phase = .loadingPicture }
            waitForPicture()
        }
        syncInputGate()
    }

    static func launchProblem(_ status: DarkoAppLaunchStatus, app: String) -> String? {
        switch status {
        case .ok, .busy: nil
        case .launchedNoWindow: "“\(app)” is open, but shows no window. Choose one below once it does."
        case .notFound: "“\(app)” isn’t on the Mac any more."
        case .locked: "The Mac is locked."
        case .notAllowed: "This device may only watch this Mac."
        case .notOffered: "This Mac can’t open apps from here."
        case .failed: "“\(app)” didn’t open."
        }
    }

    // MARK: - Agents

    /// The agent driving the Mac, as the Host last said.
    var agentStatus: DarkoAgentStatus? { fakeHost?.agentStatus ?? darko.agentStatus }

    /// Stops the agent, or lets it go on. Always goes: never held behind the input gate or the lease.
    func controlAgent(_ action: DarkoAgentAction) {
        #if DEBUG
        if var status = fakeHost?.agentStatus {
            if action == .pause { status.flags.insert(.paused) } else { status.flags.remove(.paused) }
            fakeHost?.agentStatus = status
            return
        }
        #endif
        note("agent: \(action)")
        darko.sendAgentControl(action)
    }

    // MARK: - Compose & Send

    var composeDisabled: ComposeTextState.DisabledReason? {
        compose.disabledReason(.init(supported: offers(.humanText), macLocked: macPictureLocked,
                                     secureField: fakeHost?.secureInput ?? darko.hostSecureInputActive,
                                     inputOpen: fakeHost != nil || (inputGate.isOpen && darko.inputLeaseOpen)))
    }

    /// Send: `text` again, or the draft (an empty one presses Return). Typed on the Mac as keys, never through its
    /// clipboard. False when it didn't go.
    @discardableResult
    func sendComposed(_ text: String? = nil) -> Bool {
        dictation.cancel() // a guess still on its way would land in the next draft
        guard composeDisabled == nil else { return false }
        composeSeq &+= 1
        guard let message = ComposeTextState.message(text ?? compose.draft, seq: composeSeq) else { return false }
        // Nothing held (a latched ⌘) turns the text into shortcuts.
        onReleaseHeldInput?()
        controller?.releaseHeldInput()
        guard fakeHost != nil || darko.sendHumanText(message) else { return false }
        compose.sent(message)
        return true
    }

    /// The session ended or the app locked: nothing typed or said is kept.
    private func endComposing() {
        dictation.cancel()
        compose.clear()
    }

    /// The microphone hears the room: the Mac's sound here is muted from the first that opens it until the last has
    /// closed it (one may still be closing it as the other opens it).
    private func microphone(_ user: MicrophoneUser, _ open: Bool) {
        if open {
            microphoneUsers.insert(user)
        } else {
            microphoneUsers.remove(user)
        }
        darko.setMicrophoneMuted(!microphoneUsers.isEmpty)
    }

    // MARK: - This device as the Mac's microphone

    /// What a start depends on, now.
    var remoteMicConditions: RemoteMicConditions {
        RemoteMicConditions(connected: fakeHost != nil || (controller != nil && phase == .inSession),
                            negotiated: offers(.remoteMic), caps: fakeHost?.remoteMicCaps ?? darko.remoteMicCaps,
                            foreground: sceneActive && sceneUncovered, unlocked: !locked, macLocked: macPictureLocked,
                            dictating: dictation.state != .idle)
    }

    private func wireRemoteMic() {
        remoteMic.session = RemoteMicEngine.Session(
            conditions: { [weak self] in self?.remoteMicConditions ?? RemoteMicConditions() },
            macMayStart: { [weak self] in self?.macMayStartMic ?? false },
            sendStart: { [weak self] start in self?.sendRemoteMicStart(start) ?? false },
            sendAudio: { [weak self] audio in self?.sendRemoteMicAudio(audio) ?? false },
            sendStop: { [weak self] stop in self?.darko.sendRemoteMicStop(stop) ?? false },
            muteMac: { [weak self] on in self?.microphone(.remoteMic, on) },
            stopDictation: { [weak self] in
                self?.dictation.cancel()
                OnDeviceDictationEngine.cancelActive()
            },
            dictationClosed: { [weak self] in
                await self?.dictation.microphoneClosed()
                await OnDeviceDictationEngine.waitUntilClosed()
            })
    }

    private func sendRemoteMicStart(_ start: DarkoRemoteMicStart) -> Bool {
        #if DEBUG
        if fakeHost != nil {
            remoteMic.stateArrived(DarkoRemoteMicState(seq: start.seq, sessionID: start.sessionID, status: .active))
            return true
        }
        #endif
        note("the Mac is asked to use this device’s microphone")
        return darko.sendRemoteMicStart(start)
    }

    private func sendRemoteMicAudio(_ audio: DarkoRemoteMicAudio) -> Bool { darko.sendRemoteMicAudio(audio) }

    private func macLockMayHaveChanged() {
        if macPictureLocked {
            windowChoices = nil
            openWindows = []
            picker = WindowPickerState()
            windowsLoading = false
            appListNeeded = false
            appListToken &+= 1
            endLaunch()
            launchUnanswered = false
            launchProblem = nil
            remoteMic.end(.macLocked)
        } else {
            remoteMic.startForMacIfAllowed()
        }
    }

    private func hostNoticeChanged(_ code: UInt8) {
        hostNoticeCode = code
        defer { pip.refresh() }
        autoUnlock?.screenLockNoticeArrived(locked: code == HostNotice.screenLocked)
        macLockMayHaveChanged()
        switch code {
        case HostNotice.sessionOffScreen, HostNotice.screenLocked, HostNotice.none:
            // A locked Mac shares its display (the lock screen) in the window's place.
            if code == HostNotice.screenLocked, sharesWindow || pendingWindow != nil {
                windowSharingEnded()
                keepSource(.window(id: nil))
            }
            if code == HostNotice.screenLocked { _ = switcher.listed([]) }
            apply(windowFlow.receivedHostNotice(code, canvasOpen: phase == .inSession))
            syncInputGate()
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
        if wasInSession, !wrongKeyOnLink, networkRecovery != nil {
            return recoverNetworkPath()
        }
        let failedLink = pendingLink
        pendingLink = nil
        approvalLink = nil
        let awaitingApproval = !wrongKeyOnLink && failed.lastFailureAwaitsApproval && !wasInSession
        // A redial can fail before the host's key is seen, without a code; while its user is still deciding, the
        // code is the one shown.
        let code = awaitingApproval ? failed.verificationCode() : phase.approvalCode
        // Another Mac's key is no answer from this one: the dial moves on as if nothing answered.
        let presentedKey = wrongKeyOnLink ? nil : failed.observedHostFingerprint
        let reason = wrongKeyOnLink ? "another Mac answered on the link" : failed.lastFailureReason
        if code == nil, presentedKey == nil, !wasInSession, case .direct? = route { directoryDial?.stayedSilent() }
        dropController()
        windowFlow.connectionLost()
        if let failedLink {
            let kind = failedLink.candidate.kind
            if !wrongKeyOnLink, code != nil || presentedKey != nil {
                // The Mac answered on the link with its key and is asking its user (ApprovalAlert): the link works,
                // so it isn't refused (for 60 s, which would abort the approval redial), and that comes back to it.
                SessionLog.shared.write("link_awaiting_approval", "kind=\(kind.rawValue)")
                failedLink.standby?.close()
                approvalLink = (failedLink.candidate, dialHost, dialPin)
            } else {
                // Refused, so the redial doesn't loop on it.
                directLinks?.refuse(failedLink.candidate)
                // A move up to the cable that didn't come up: no other for a while (the normal plan, without it).
                if kind == .usb { upgrade.moveFailed(at: .now) }
                SessionLog.shared.write("link_failed",
                                        "kind=\(kind.rawValue) wrong_key=\(wrongKeyOnLink) reason=\"\(reason)\"")
                // A relay already connected beside it: race again at once, not after the redial's delay.
                if let standby = failedLink.standby {
                    if startRace(warmRelay: standby) { return }
                    standby.close()
                }
            }
        }
        dialFailed(code: code, presentedKey: presentedKey, wasInSession: wasInSession, reason: reason,
                   overDirectWireless: failedLink?.candidate.kind == .peerToPeer)
    }

    private func hostEndedSession(_ reason: String) {
        SessionLog.shared.write("ended_by_host", "reason=\"\(reason)\"")
        end(because: "Session ended", "“\(sessionName)” ended the session: \(reason).", kind: .info)
    }

    /// The Host presented another key than the one this dial pins.
    private func pinRefused(expected: String, presented: String) {
        if Self.wrongKeyMeansAnotherMac(route: route, pinned: !dialPin.isEmpty, linkOnly: linkOnlyDial) {
            note("another Mac answered on the nearby link: trying “\(sessionName)” another way")
            handleConnectionFailure(wrongKeyOnLink: true)
        } else {
            handleHostKeyChanged(expected: expected, presented: presented)
        }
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

    /// After a failed dial or a lost session (the controller is gone), as upstream: ask how new viewers join once per
    /// Connect, then redial (bounded). A pinned dial that never saw a key has nothing to ask (the 5 s sign-in query would
    /// only time out at that address), nor has one over Direct Wireless (its Mac can't be asked at an address, and has
    /// asked its user already). Internal for the tests.
    func dialFailed(code: String?, presentedKey: String?, wasInSession: Bool, reason: String,
                    overDirectWireless: Bool = false) {
        let pinnedSilence = code == nil && presentedKey == nil && !dialPin.isEmpty
        if !wasInSession, !askedHowToJoin, phase == .connecting, !pinnedSilence, !overDirectWireless {
            askedHowToJoin = true
            askHowToJoin(code: code, presentedKey: presentedKey, reason: reason)
            return
        }
        continueAfterFailure(code: code, wasInSession: wasInSession, reason: reason)
    }

    private func continueAfterFailure(code: String?, wasInSession: Bool, reason: String) {
        if let code {
            let started = approvalWaitStarted ?? Date()
            approvalWaitStarted = started
            if Date().timeIntervalSince(started) > Self.approvalWaitLimit {
                SessionLog.shared.write("gave_up", "reason=approval_timeout")
                return end(because: "Not allowed yet", "“\(sessionName)” didn’t allow this device. "
                    + "Connect again, then click Allow on the Mac.")
            }
            reconnect.reset()
            phase = .awaitingApproval(code: code)
        }
        guard let attempt = reconnect.nextAttempt() else {
            SessionLog.shared.write("gave_up", "attempts=\(ReconnectPolicy.maxAttempts)")
            let why = if nearby.isBlocked {
                "Darko isn’t allowed on the local network. Turn on Local Network for it in Settings › Privacy & Security."
            } else if let directoryDial, directoryDial.addresses.count > 1 {
                "None of its saved addresses answered. Check that the host app is running on that Mac and that this device can reach it (the same network, or Tailscale on both)."
            } else {
                "Check that the host app is running on that Mac and that both are on the same network."
            }
            return end(because: "Couldn’t reach “\(sessionName)”", why)
        }
        SessionLog.shared.write("reconnect", "attempt=\(attempt) of=\(ReconnectPolicy.maxAttempts)")
        if code == nil, wasInSession || phase != .connecting {
            phase = .reconnecting(attempt: attempt)
        } else if code == nil, trustingOnFirstUse {
            connectHint = "If this is your first time connecting, “\(sessionName)” may be asking its user to allow this device."
        }
        pendingRedial?.cancel()
        pendingRedial = after(ReconnectPolicy.delaySeconds) { [weak self] in self?.redialDue() }
    }

    /// A redial came due. Behind the lock (or in the background) it waits for the person instead.
    private func redialDue() {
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
        endSession()
        notice = .init(kind: .problem,
                       title: remembered ? "“\(sessionName)” has a new identity" : "The host key doesn’t match",
                       text: "It presented a different key than \(remembered ? "the one saved from earlier connections" : "the one you entered"). "
                           + "That happens when a Mac’s identity is reset, and it’s also exactly what someone listening in "
                           + "between would look like. \(advice)",
                       offersForgetKey: remembered)
    }

    /// Forget Saved Key, from the "new identity" notice: the address that presented another key forgets its pin, and
    /// the saved Mac under the key that dial pinned leaves My Hosts with each of its addresses' pins that still hold
    /// it, its saved Mac password and the address that last worked (`HostDirectoryModel.forgetKey`; its name, addresses
    /// and settings wait for the session that proves its new key). Nothing pins the old key next: the next Connect
    /// trusts the Mac's key on first use.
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
            for address in result.pinsToForget(localPin: pin) {
                try? knownHosts.forget(host: address.host, port: address.port)
            }
        }
        forgetMacPassword(fingerprint: fp)
        workingAddresses.forget(fp)
        if pinConflict.map({ HostRecordV1.canonicalFingerprint($0.record.fp) == fp }) == true { pinConflict = nil }
        // The saved Mac's dial pinned the old key: it is no dial any more, and its key leaves the connect screen.
        if directoryDial?.fingerprint == fp {
            directoryDial = nil
            nearbyRequested = false
        }
        if !fp.isEmpty, QUICIdentity.normalize(hostKey) == fp { hostKey = "" }
        notice = .init(kind: .info, title: "Saved key forgotten",
                       text: "Connect again to trust the Mac’s new key, then check the code it shows matches.")
    }

    private func handleIncompatibleHost(_ hostVersion: UInt8) {
        SessionLog.shared.write("incompatible_host", "host_wire=\(hostVersion) viewer_wire=\(WireVersion.current)")
        end(because: "Different versions", hostVersion > WireVersion.current
            ? "“\(sessionName)” runs a newer host. Update this app."
            : "“\(sessionName)” runs an older host. Update it from its menu › Check for Updates….")
    }

    // MARK: - Signing in

    private func askHowToJoin(code: String?, presentedKey: String?, reason: String) {
        let pin = dialPin.isEmpty ? (presentedKey ?? "") : dialPin
        note("asking how new viewers join…")
        send(SignInRequest(op: .query, device: Self.deviceName), pin: pin, timeout: 5) { [weak self] outcome in
            self?.handleHowToJoin(outcome, code: code, pin: pin, reason: reason)
        }
    }

    /// One sign-in exchange with the dialed Host, pinned to `pin`: its answer on main, unless this Connect is over by
    /// then or another key answered ("Key changed").
    private func send(_ request: SignInRequest, pin: String, timeout: Double = SignInClient.timeoutSeconds,
                      answer: @escaping @MainActor (SignInClient.Outcome) -> Void) {
        let generation = signInGeneration
        SignInClient.send(request, host: dialHost, port: dialPort, pinnedFingerprint: pin, identity: identity,
                          timeout: timeout) { [weak self] outcome in
            DispatchQueue.main.async {
                guard let self, self.signInGeneration == generation, self.controller == nil else { return }
                self.note("\(request.op == .query ? "join" : "sign in"): "
                    + (outcome.response.map { "\($0.status)" } ?? "no answer (\(outcome.error ?? "?"))"))
                if outcome.hostKeyMismatch, let presented = outcome.hostFingerprint {
                    self.handleHostKeyChanged(expected: pin, presented: presented)
                } else {
                    answer(outcome)
                }
            }
        }
    }

    private var signInPin = ""

    private func handleHowToJoin(_ outcome: SignInClient.Outcome, code: String?, pin: String, reason: String) {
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
        let request = SignInRequest(op: .signIn, user: signInUser.trimmingCharacters(in: .whitespaces),
                                    password: signInPassword, device: Self.deviceName)
        signInPassword = ""
        signInBusy = true
        signInError = nil
        note("signing in…")
        send(request, pin: signInPin) { [weak self] outcome in self?.handleSignIn(outcome) }
    }

    private func handleSignIn(_ outcome: SignInClient.Outcome) {
        signInBusy = false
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
        end(because: "Not accepting new viewers",
            "On “\(sessionName)”, choose who can connect in the host app › Options › New Viewers.")
    }

    // MARK: - App lifecycle and the lock

    /// The lock's state, from the window (it also gates redials and input).
    func setLocked(_ on: Bool) {
        let changed = on != locked
        if changed { locked = on }
        // Picture in Picture first: App Lock locking stops it and erases its window before anything else.
        pip.setAppLocked(on)
        // The Mac's sound stops at once with the lock (no fade, not even a 50 ms tail), and is heard again as it opens.
        darko.setAppLocked(on)
        soundAppLocked = on
        // All Screens' overview stops refreshing behind the lock (the Mac's thumbnails aren't asked for unseen).
        multiScreen.setAppLocked(on)
        guard changed else { return }
        if on {
            inputGate.close()
            controller?.releaseHeldInput()
            remoteMic.end(.appLocked)
            fileDrop.interrupt("Darko Display locked. Send the file again.")
            fileFetch.interrupt("Darko Display locked. Get the file again.")
            endComposing()
            // Behind the lock the screen may sleep.
            holdsAwake = false
            syncContentPause()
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
        sceneUncovered = false
        remoteMic.end(.leftForeground)
        fileDrop.interrupt("Darko Display went to the background. Send the file again.")
        fileFetch.interrupt("Darko Display went to the background. Get the file again.")
        // Held keys and buttons are let go before either early return below: nothing stays down on the Mac while
        // the picture plays on in Picture in Picture.
        inputGate.close()
        onReleaseHeldInput?()
        controller?.releaseHeldInput()
        dictation.cancel()
        darko.setSceneActive(false)
        // App Lock's lease starts now, so Picture in Picture is gone before a relock comes due.
        pip.appDidEnterBackground()
        if pip.state.active { return }
        if pip.offered {
            // AVKit may start Picture in Picture as the app leaves: the usual teardown waits for it.
            beginBackgroundTask()
            backgroundSettle?.cancel()
            backgroundSettle = after(PiPPolicy.startSettle) { [weak self] in self?.backgroundSettled() }
            return
        }
        enterBackground()
    }

    /// Something lies over the scene (Control Center, a system alert, the app switcher): the microphone closes. Not for
    /// the system's own question whether it may open.
    func sceneCovered() {
        sceneUncovered = false
        if !remoteMic.askingPermission { remoteMic.end(.leftForeground) }
    }

    /// `startSettle` after leaving with Picture in Picture offered: it didn't start, so the usual background path.
    private func backgroundSettled() {
        guard !sceneActive, !pip.state.active else { return }
        enterBackground()
    }

    /// The usual background path (no Picture in Picture).
    private func enterBackground() {
        // ICE doesn't live in the background (its sockets may be reclaimed): close it now, and select a path again on
        // the (lock-gated) return. A selection under way starts again then too.
        if route == .relay || selectorTask != nil {
            return leaveSession("background: closing the relay path; a path is chosen again on return")
        }
        guard controller != nil else { return }
        beginBackgroundTask()
        backgroundSettle = after(ViewerController.occlusionDebounceS) { [weak self] in
            guard let self, !self.sceneActive, !self.pip.state.active else { return }
            self.backgroundVideoPaused = true
            self.syncContentPause()
        }
    }

    /// iOS is ending the app's background time: leave the session, and come back to it on a return. Never while
    /// Picture in Picture shows it (the playback keeps the app running).
    func backgroundTimeExpired() {
        guard !pip.state.active else {
            endBackgroundTask()
            return
        }
        if controller != nil || phase.isBusy { leaveSession("background time is up: leaving the session") }
        endBackgroundTask()
    }

    /// Back in front. While the lock is up nothing resumes and nothing redials: `unlocked()` does that. The lock's
    /// state goes through `setLocked` (never straight into `locked`, which would skip it): locked, the gate shuts,
    /// held input goes, the sound stops and the screen may sleep (`holdsAwake` off).
    func willEnterForeground(locked: Bool) {
        endBackgroundTask()
        backgroundSettle?.cancel()
        pipEndSettle?.cancel()
        sceneActive = true
        sceneUncovered = true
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
        backgroundVideoPaused = false
        if controller != nil {
            syncContentPause()
            openInputIfAllowed()
            autoUnlock?.appLockPassed()
            remoteMic.startForMacIfAllowed()
        } else if resumeOnForeground || connectWhenUnlocked {
            // A launch `--connect` held for the lock's first report is a first dial, not a reconnect.
            if resumeOnForeground, phase == .idle { phase = .reconnecting(attempt: 1) }
            resumeOnForeground = false
            connectWhenUnlocked = false
            connect()
        }
    }

    /// Asks iOS to keep the app running a while: one task at a time, so a second background entry ends the first.
    private func beginBackgroundTask() {
        endBackgroundTask()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Darko session") { [weak self] in
            MainActor.assumeIsolated { self?.backgroundTimeExpired() }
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

    // MARK: - Picture in Picture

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
            backgroundSettle?.cancel()
            pipEndSettle?.cancel()
            endBackgroundTask()
            backgroundVideoPaused = false
        }
        if PiPPolicy.endsSession(from: old, to: new, appForeground: sceneActive) {
            // Ended with the app in the background: look again after `endSettle` (the PiP window's return button
            // stops it while iOS brings Darko forward, in an order iOS doesn't promise).
            backgroundVideoPaused = true
            pipEndSettle?.cancel()
            pipEndSettle = after(PiPPolicy.endSettle) { [weak self] in self?.pipEndSettled() }
        }
        syncContentPause()
    }

    private func pipEndSettled() {
        guard !sceneActive, !pip.state.active else { return }
        endBackgroundTask()
        guard controller != nil || phase.isBusy else { return }
        leaveSession("Picture in Picture ended in the background: leaving the session")
    }

    // MARK: - Nearby links

    /// The directory's Macs, for Direct Wireless's tag matching (`DirectLinks.savedHosts`).
    private func watchSavedHostsForLinks() {
        guard let links = directLinks else { return }
        onNextChange(of: { links.savedHosts = directory.hosts }) { [weak self] in self?.watchSavedHostsForLinks() }
    }

    private func watchLinks() {
        guard let links = directLinks else { return }
        onNextChange(of: { _ = links.networkListings }) { [weak self] in
            self?.linksChanged()
            self?.watchLinks()
        }
    }

    /// The links' listings changed (a cable plugged in or pulled): a saved Mac's session on another path moves up
    /// to USB once `LinkUpgradePolicy` says so (ending the session, keeping the window choice, and dialing USB first).
    func linksChanged() {
        upgradeWake?.cancel()
        guard let links = directLinks, let controller, let record = dialRecord,
              Self.mayMoveUpToCable(route: route, inSession: phase == .inSession, savedMac: directoryDial != nil,
                                    locked: locked, sceneActive: sceneActive, pipActive: pip.state.active)
        else { return }
        let cable = links.usbCandidate(for: record, nearbyName: nil)
        switch upgrade.decide(current: controller.pathInfo.kind, cableListedSince: cable?.listedSince, now: .now) {
        case .stay:
            break
        case let .wait(until):
            upgradeWake = after(ContinuousClock.now.duration(to: until) / .seconds(1)) { [weak self] in
                self?.linksChanged()
            }
        case .moveUp:
            upgrade.didMoveUp(at: .now)
            note("a USB cable to “\(sessionName)”: moving the session onto it")
            SessionLog.shared.write("link_move_up", "kind=usb")
            moveSession()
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
    /// Direct Wireless Host is remembered, so its next race looks for it there.
    private func linkReady() {
        pendingLink?.standby?.close()
        pendingLink = nil
        guard case let .link(kind)? = route else { return }
        if kind == .usb { upgrade.moveSucceeded() }
        if kind == .peerToPeer {
            let fp = dialPin.isEmpty ? (observedHostKey ?? "") : dialPin
            if !fp.isEmpty { directLinks?.rememberP2P(fp: fp) }
        }
    }

    // MARK: - The Privacy Curtain (curtain blueprint §5)

    /// The Host offers the curtain on this connection.
    var curtainAvailable: Bool { fakeCurtain != nil || curtain.isOffered }

    /// The curtain as the Host last reported it (`CURTAIN_STATE`).
    var curtainState: DarkoCurtainState? { fakeCurtain ?? curtain.state }

    /// The saved Mac this session is with (by its key), if any.
    var savedRecord: HostRecordV1? { savedMac(observedHostKey ?? dialPin) }

    /// The curtain is up, or was just asked for.
    var curtainIsOn: Bool { fakeCurtain?.active ?? curtain.isOn }

    /// Asks the Mac to raise or lower its curtain. False when the Host doesn't offer it on this connection.
    @discardableResult
    func setCurtain(_ on: Bool) -> Bool {
        #if DEBUG
        if let fake = fakeCurtain {
            // The fake Host answers at once.
            fakeCurtain = DarkoCurtainState(active: on, status: on ? .active : .off, flags: fake.flags,
                                            epoch: fake.epoch &+ (on ? 1 : 0), screens: on ? 1 : 0)
            return true
        }
        #endif
        return curtain.set(on)
    }

    // MARK: - Pausing the picture

    /// Keep the pause in force until every cover is gone. A resume goes straight to the Mac so the next capture
    /// includes changes made while the picture was paused.
    private func syncContentPause() {
        let wanted = locked || backgroundVideoPaused || PiPPolicy.frozen(pip.state) || phase == .choosingWindow
        guard wanted != contentPaused, let controller else { return }
        contentPaused = wanted
        if wanted { syncInputGate() }
        darko.setInputLeaseSuspended(wanted)
        let engine = controller.engine
        controller.queue.async { engine.setContentPaused(wanted) }
        if !wanted { syncInputGate() }
    }

    // MARK: - Mac Auto-Unlock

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
        applyFake(windows: [(windowID, app)])
    }

    /// Windows open on the fake Mac, the first of them shared.
    func applyFake(windows: [(id: UInt32, app: String)]) {
        guard let shared = windows.first else { return }
        openWindows = windows.map { WireWindow(windowID: $0.id, appName: $0.app, title: $0.app,
                                               thumbFormat: WindowThumbFormat.none, thumbWidth: 0, thumbHeight: 0,
                                               thumb: []) }
        picker.setWindows(openWindows.map { .init(id: $0.windowID, app: $0.appName, title: $0.title) })
        _ = switcher.listed(windows.map(\.id))
        switcher.adopt(shared.id, pictureShown: true)
        source = .window(id: shared.id)
        sourceChosen = true // the layout's defaults leave it alone (not saved)
        sharedWindowApp = shared.app
        sharedWindowTitle = shared.app
    }

    /// The window picker over the fake Mac's windows, with these apps to open.
    func applyFake(pickerApps apps: [DarkoAppEntry]) {
        picker.setApps(apps)
        if let shared = picker.windows.first { picker.used(shared) }
        showPicker()
    }

    /// The session controls a fake Host offers, and what it says of them.
    func applyFake(host fake: FakeHost) {
        fakeHost = fake
        remoteMic.capsArrived(fake.remoteMicCaps)
    }
    /// Its caps change, or it ends a session.
    func applyFake(remoteMicCaps caps: DarkoRemoteMicCaps) {
        fakeHost?.remoteMicCaps = caps
        remoteMic.capsArrived(caps)
    }
    func applyFake(remoteMicState status: DarkoRemoteMicStatus) {
        remoteMic.stateArrived(DarkoRemoteMicState(seq: 0, sessionID: remoteMic.policy.sessionID, status: status))
    }

    /// Tests: the Mac's answers, as they would arrive.
    func applyFake(windowList windows: [WireWindow]) { windowListArrived(windows) }
    func applyFake(launched result: DarkoAppLaunchResult) { appLaunchEnded(result) }

    func applyFake(autoUnlock unlock: AutoUnlockController) { autoUnlock = unlock }

    /// The Source a fake session shows, without saving it as this device's choice.
    func applyFake(source fake: SourceSelection) {
        source = fake
        sourceChosen = true
    }

    /// Tests: the route a dial would have taken (the path's label and away follow `applyPath`), and its link.
    func applyFake(route fake: Route?, over link: LinkCandidate? = nil) {
        route = fake
        if let link { pendingLink = (link, nil) }
    }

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

extension SessionPasteboard {
    var sharesTextOutward: Bool { false }
}
