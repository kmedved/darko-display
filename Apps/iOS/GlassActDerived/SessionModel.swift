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
import DarkoCore
import DarkoSync
import DarkoViewerEngine
import DuoDerived
import GlassActAV1Decode
import GlassActCore
import GlassActSession
import GlassActTransport
import GlassActWire
import Observation
import Security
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
        var browsesNearby = true
        var defaults: UserDefaults = .standard
        var knownHostsURL: URL = AppPaths.dataDirectory.appendingPathComponent(IdentityFiles.knownHosts)

        static var live: Services { Services() }
    }

    /// For app-hosted tests: no identity, no Bonjour, and a fresh throwaway directory, pin file and defaults suite.
    static func testing(name: String = UUID().uuidString) -> SessionModel {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("darko-tests-\(name)", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "darko.tests.\(name)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        return SessionModel(directory: .makeLocal(url: dir.appendingPathComponent("directory.json")),
                            services: Services(loadsIdentity: false, browsesNearby: false, defaults: defaults,
                                               knownHostsURL: dir.appendingPathComponent("known_host_keys")))
    }

    // MARK: Connect screen

    var host = ""
    var port = "4433"
    var hostKey = ""
    var av1 = false { didSet { save() } }
    var phase: Phase = .idle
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
    private let knownHosts: KnownHosts
    private let services: Services
    private var dialHost = ""
    private var dialPort: UInt16 = 0
    private var dialPin = ""
    private var trustingOnFirstUse = false
    private var askedHowToJoin = false
    private var signInGeneration = 0
    private var reconnect = ReconnectPolicy()
    private var approvalWaitStarted: Date?
    private static let approvalWaitLimit: TimeInterval = 180
    private var pendingRedial: DispatchWorkItem?
    private var pollTimer: Timer?
    private var pollInFlight = false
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
    init(directory: HostDirectoryModel, services: Services = .live) {
        self.services = services
        knownHosts = KnownHosts(url: services.knownHostsURL)
        self.directory = directory
        let d = services.defaults.dictionary(forKey: Self.defaultsKey) ?? [:]
        let fidelity = (d["fidelity"] as? Int).flatMap { FidelityMode(rawValue: UInt8(clamping: $0)) } ?? .default
        let audioSource = (d["audioSource"] as? Int).flatMap { AudioRequestSource(rawValue: UInt8(clamping: $0)) }
            ?? .followSharedContent
        darko = DarkoViewerSession(fidelityMode: fidelity, audioEnabled: d["audio"] as? Bool ?? true,
                                   audioSource: audioSource, av1Available: VTRegionDecoder.canDecodeAV1)
        restore(d)
        if services.loadsIdentity {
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
        if services.browsesNearby { nearby.start() }
        // The directory starts syncing once the app is in front and unlocked (`resume()`), never behind the lock.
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
        if args.contains("--connect"), phase == .idle {
            if locked { connectWhenUnlocked = true } else { connect() }
        }
    }

    private static var launchArgumentsApplied = false

    // MARK: - Persistence

    private static let defaultsKey = "darko.ios.connect"

    private func restore(_ d: [String: Any]) {
        host = d["host"] as? String ?? ""
        port = d["port"] as? String ?? "4433"
        recents = d["recents"] as? [String] ?? []
        av1 = d["av1"] as? Bool ?? false
        aa = AaScale.snapped(d["aa"] as? Double ?? AaScale.padDefault)
        if let data = d["source"] as? Data, let s = try? JSONDecoder().decode(SourceSelection.self, from: data) {
            source = s
            sourceChosen = true
        }
        if let v = (d["view"] as? String).flatMap(ViewMode.init(rawValue:)) { view = v }
        source = SourceViewRules.normalized(source: source, view: view)
    }

    private func save() {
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
        connect()
    }

    func choose(recent address: String) {
        let parts = address.split(separator: ":", maxSplits: 1)
        host = String(parts.first ?? "")
        port = parts.count > 1 ? String(parts[1]) : "4433"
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

    var aaEnabled: Bool {
        SourceViewRules.aaEnabled(source: source,
                                  hostSupportsVirtualDisplay: controller?.hostSupportsVirtualDisplay() ?? true)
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
        guard size.width > 0, size.height > 0 else { return }
        pane = size
        guard phase == .inSession else { return }
        applyGeometry(reconnectIfNeeded: false)
    }

    /// The pane before a session (the connect screen measures the window): the handshake's geometry.
    func notePane(_ size: CGSize) {
        guard size.width > 0, size.height > 0, controller == nil else { return }
        pane = size
    }

    @discardableResult
    private func applyGeometry(reconnectIfNeeded: Bool) -> GeometryGuard.Outcome {
        guard !geometryFrozen else { return .nothingToSend }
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
        guard controller == nil else { return }
        pendingRedial?.cancel()
        pendingRedial = nil
        let host = trimmedHost
        guard !host.isEmpty else { return }
        guard let port = UInt16(port.trimmingCharacters(in: .whitespaces)), port > 0 else {
            notice = .init(kind: .problem, title: "Check the port", text: "Enter a port number from 1 to 65535.")
            return
        }
        guard !locked else {
            // Never dial behind the lock: the unlock resumes it.
            resumeOnForeground = true
            return
        }
        let typed = hostKey.trimmingCharacters(in: .whitespaces)
        let fingerprint = typed.isEmpty ? (knownHosts.fingerprint(host: host, port: port) ?? "") : typed
        trustingOnFirstUse = fingerprint.isEmpty
        dialHost = host
        dialPort = port
        dialPin = fingerprint
        sessionName = displayName
        remember(port == 4433 ? host : "\(host):\(port)")
        save()
        notice = nil
        if phase == .idle { phase = .connecting }
        dialCount += 1
        if let dialHook, dialHook(host, port) { return }
        note(trustingOnFirstUse ? "connecting to a new host (trust on first use)…" : "connecting…")

        let decoders = darko.videoDecoders(base: .glassAct(av1: av1))
        let controller = ViewerController(host: host, port: port, fingerprint: fingerprint, identity: identity,
                                          videoDecoders: decoders, deviceName: Self.deviceName)
        controller.pasteboard = IPadPasteboard()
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
            self.handleHostKeyChanged(expected: expected, presented: presented)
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
        controller.onGeometryChanged = { [weak self, weak controller] _, _ in
            guard let self, let controller, self.controller === controller,
                  let grid = controller.configuredGrid() else { return }
            self.geometryChanged(grid)
        }
        controller.onDisplayPickerChanged = { [weak self, weak controller] in
            guard let self, let controller, self.controller === controller else { return }
            self.displayPicker = controller.displayPicker
        }
        controller.onWindowList = { [weak self, weak controller] windows in
            guard let self, let controller, self.controller === controller,
                  self.windowFlow.receivedWindowList() else { return }
            self.windowChoices = windows
        }
        windowFlow.beginSession(singleWindow: source.isWindow)
        controller.singleWindow = windowFlow.userChoseSingleWindow
        // QUALITY at the handshake: the stock-host fallback's floor and motion for the mode (a darko Host gets
        // FIDELITY_SET as well, from the session).
        let fallback = StockHostFallbackPolicy.fallback(for: darko.fidelityMode, av1Available: darko.av1Available)
        controller.setQualityPrefs(floor: Int(fallback.qualityFloor), motionPreference: fallback.motionPreference)
        darko.attach(to: controller, away: !sceneActive)
        self.controller = controller
        geometryGuard.sink = controller
        geometryGuard.beginSession()
        controller.start()

        // Handshake geometry: rides HELLO_OK, before any pixels.
        applyGeometry(reconnectIfNeeded: false)
        startPolling { [weak self] in self?.configurePollFired() }
    }

    /// Connect to a directory entry: always with its pinned key (no trust on first use). A different local pin for
    /// the address is "Key changed", confirmed by the person first.
    func connect(to record: HostRecordV1) {
        guard let address = HostDirectoryModel.preferredAddress(of: record) else { return }
        let local = knownHosts.fingerprint(host: address.host, port: address.port)
        switch HostDirectoryRules.checkPin(localFingerprint: local, directoryFingerprint: record.fp) {
        case let .keyChanged(localFP, _):
            pinConflict = PinConflict(record: record, address: address, localFingerprint: localFP)
            return
        case .newHost:
            for a in HostDirectoryRules.seedablePins(for: record, localPin: {
                self.knownHosts.fingerprint(host: $0.host, port: $0.port)
            }) {
                try? knownHosts.remember(host: a.host, port: a.port, fingerprint: record.fp)
            }
        case .matches:
            break
        }
        dial(record: record, address: address)
    }

    /// The person confirmed a changed key on this device: the directory's key replaces the local pin for that
    /// address, and the dial pins it.
    func confirmKeyChange() {
        guard let conflict = pinConflict else { return }
        pinConflict = nil
        try? knownHosts.forget(host: conflict.address.host, port: conflict.address.port)
        try? knownHosts.remember(host: conflict.address.host, port: conflict.address.port,
                                 fingerprint: conflict.record.fp)
        note("key for \(conflict.address.pinKey) replaced by the synced one, confirmed on this device")
        dial(record: conflict.record, address: conflict.address)
    }

    func cancelKeyChange() { pinConflict = nil }

    private func dial(record: HostRecordV1, address: HostAddress) {
        host = address.host
        port = String(address.port)
        hostKey = record.fp
        applyPrefs(record.prefs)
        connect()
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

    private func startPolling(_ fire: @escaping @MainActor () -> Void) {
        pollTimer?.invalidate()
        pollInFlight = false
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated { fire() }
        }
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
        pollInFlight = false
    }

    private func configurePollFired() {
        guard !pollInFlight, let controller else { return }
        pollInFlight = true
        controller.configuredGrid { [weak self] grid in
            guard let self else { return }
            self.pollInFlight = false
            guard grid != nil, self.controller === controller, self.pollTimer != nil else { return }
            self.configured()
        }
    }

    /// The handshake finished: wait for a picture before showing it, so the screen never sits black. Single Window
    /// asks the host for its windows first.
    private func configured() {
        approvalWaitStarted = nil
        reconnect.sessionEstablished()
        rememberHostKeyIfNew()
        recordVerifiedHost()
        geometryGuard.sessionStarted()
        stopPolling()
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
                if phase != .inSession { startPolling { [weak self] in self?.picturePollFired() } }
            case .presentPickedWindow:
                if phase != .inSession { startPolling { [weak self] in self?.picturePollFired() } }
            }
        }
    }

    private func picturePollFired() {
        guard !pollInFlight, let controller else { return }
        pollInFlight = true
        controller.hasPicture { [weak self] ready in
            guard let self else { return }
            self.pollInFlight = false
            guard ready, self.controller === controller, self.pollTimer != nil,
                  let grid = controller.configuredGrid() else { return }
            self.stopPolling()
            self.grid = grid
            self.gridGeneration += 1
            self.phase = .inSession
            self.connectHint = nil
            self.holdsAwake = true
            SessionLog.shared.write("presenting", "canvas=\(grid.width)x\(grid.height)")
            self.openInputIfAllowed()
            self.startThroughput()
            // The pane may have settled while the picture was on its way.
            self.applyGeometry(reconnectIfNeeded: false)
        }
    }

    private func geometryChanged(_ grid: TileGrid) {
        if phase == .inSession {
            self.grid = grid
            gridGeneration += 1
        } else if let action = windowFlow.receivedGeometryChanged(canvasOpen: false) {
            apply([action])
        }
    }

    /// The gate opens only with a live picture, unlocked, in front. A new session first lifts any modifier a crash
    /// may have left down on the Mac (`ConnectRelease`).
    private func openInputIfAllowed() {
        guard let controller, phase == .inSession, !locked, sceneActive else { return }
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
            }
        }
    }

    private func rememberHostKeyIfNew() {
        guard trustingOnFirstUse, let presented = controller?.observedHostFingerprint else { return }
        trustingOnFirstUse = false
        do {
            try knownHosts.remember(host: dialHost, port: dialPort, fingerprint: presented)
            note("trusted new host key \(presented) for \(dialHost):\(dialPort)")
        } catch {
            note("couldn't remember the host key: \(error.localizedDescription)")
        }
    }

    /// A verified key (pinned, or just trusted on first use) goes into the host directory with this address; another
    /// entry listing the address under a different key is surfaced ("Key changed"), never replaced.
    private func recordVerifiedHost() {
        let presented = controller?.observedHostFingerprint ?? ""
        let fp = presented.isEmpty ? dialPin : presented
        guard !fp.isEmpty else { return }
        let address = HostDirectoryModel.address(host: dialHost, port: dialPort)
        let conflicts = directory.recordConnection(fingerprint: fp, name: sessionName, address: address,
                                                   prefs: currentPrefs)
        if let other = conflicts.first {
            notice = .init(kind: .problem, title: "Key changed",
                           text: "“\(other.name)” is saved in My Hosts with a different key for \(address.host), "
                               + "so this Mac wasn’t saved there. Check which Mac this is; to save it, remove "
                               + "“\(other.name)” from My Hosts and connect again.")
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
        stopPolling()
        throughputTimer?.invalidate(); throughputTimer = nil
        aaWork?.cancel(); aaWork = nil
        inputGate.close()
        controller?.releaseHeldInput()
        darko.detach()
        controller?.stop()
        controller = nil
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
    }

    /// The window went away (closed in the app switcher): so does its session.
    func windowClosed() {
        endBackgroundTask()
        guard controller != nil || phase != .idle else { return }
        note("window closed")
        endSession()
    }

    /// Windows in a session keep the screen awake; the last one out lets it sleep again.
    private static var awakeHolders = 0
    @ObservationIgnored private var holdsAwake = false {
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
        sourceChosen = true
        save()
        note("sharing \([picked?.appName ?? "", picked?.title ?? ""].filter { !$0.isEmpty }.joined(separator: " — "))…")
        if phase != .inSession { phase = .loadingPicture }
        controller?.selectWindow(id)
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
        switch code {
        case HostNotice.sessionOffScreen, HostNotice.screenLocked, HostNotice.none:
            apply(windowFlow.receivedHostNotice(code, canvasOpen: phase == .inSession))
        default:
            break // a newer host's notice this viewer doesn't know
        }
    }

    // MARK: - Failures

    private func handleConnectionFailure() {
        guard let failed = controller else { return }
        let wasInSession = phase == .inSession
        let awaitingApproval = failed.lastFailureAwaitsApproval && !wasInSession
        // A redial can fail before the host's key is seen, without a code; while its user is still deciding, the
        // code is the one shown.
        let code = awaitingApproval ? failed.verificationCode() : phase.approvalCode
        let presentedKey = failed.observedHostFingerprint
        let reason = failed.lastFailureReason
        stopPolling()
        throughputTimer?.invalidate(); throughputTimer = nil
        inputGate.close()
        darko.detach()
        failed.stop()
        controller = nil
        geometryGuard.beginSession()
        windowFlow.connectionLost()
        windowChoices = nil
        if !wasInSession, !askedHowToJoin, phase == .connecting {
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
            endSession()
            notice = .init(kind: .problem, title: "Couldn’t reach “\(name)”",
                           text: blocked
                               ? "Darko isn’t allowed on the local network. Turn on Local Network for it in Settings › Privacy & Security."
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

    private func handleHostKeyChanged(expected: String, presented: String) {
        let remembered = knownHosts.fingerprint(host: dialHost, port: dialPort) == expected
        let name = sessionName
        endSession()
        notice = .init(kind: .problem,
                       title: remembered ? "“\(name)” has a new identity" : "The host key doesn’t match",
                       text: "It presented a different key than \(remembered ? "the one saved from earlier connections" : "the one you entered"). "
                           + "That happens when a Mac’s identity is reset, and it’s also exactly what someone listening in "
                           + "between would look like. Only continue if you know why it changed.",
                       offersForgetKey: remembered)
    }

    func forgetSavedKey() {
        guard let port = UInt16(port.trimmingCharacters(in: .whitespaces)) else { return }
        try? knownHosts.forget(host: trimmedHost, port: port)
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
        guard on != locked else { return }
        locked = on
        if on {
            inputGate.close()
            controller?.releaseHeldInput()
        } else {
            unlocked()
        }
    }

    /// Backgrounded: pause the picture (the Mac stops sending it), lift everything held and close the gate; keep the
    /// session for as long as iOS lets the app run; past that, leave cleanly and dial again on a return.
    func didEnterBackground() {
        sceneActive = false
        inputGate.close()
        controller?.releaseHeldInput()
        darko.setSceneActive(false)
        guard let controller else { return }
        controller.windowVisibilityChanged(visible: false)
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Darko session") { [weak self] in
            MainActor.assumeIsolated { self?.backgroundTimeExpired() }
        }
    }

    /// iOS is ending the app's background time: leave the session, and come back to it on a return.
    func backgroundTimeExpired() {
        if controller != nil || phase.isBusy {
            note("background time is up: leaving the session")
            let name = sessionName
            endSession(keepWindowChoice: true)
            sessionName = name
            resumeOnForeground = true
        }
        endBackgroundTask()
    }

    /// Back in front. While the lock is up nothing resumes and nothing redials: `unlocked()` does that.
    func willEnterForeground(locked: Bool) {
        endBackgroundTask()
        sceneActive = true
        self.locked = locked
        guard !locked else {
            inputGate.close()
            return
        }
        resume()
    }

    /// The lock opened: resume the session, or redial one the background ended.
    func unlocked() {
        locked = false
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

    /// Paste to Mac: this device's clipboard text becomes the Mac's, ready for ⌘V.
    func sendClipboard(_ text: String) {
        guard inputGate.isOpen else { return }
        controller?.session.sendClipboard(format: 1, data: Array(text.utf8))
    }

    var verificationCode: String? { controller?.verificationCode() }
}
