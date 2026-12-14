// Darko Viewer's extensions (vendor/glassact Apps/Viewer/ViewerExtensionPoint.swift). Compiled in place of
// upstream's ViewerExtensions+Default.swift, which returns none.

import AppKit
import DarkoCore
import DarkoRelay
import DarkoSync
import DarkoViewerEngine
import DuoDerived
import GlassActCore
import GlassActSession
import GlassActTransport
import GlassActWire
import Observation
import SwiftUI

@MainActor
func makeViewerExtensions() -> [any ViewerExtension] { [DarkoViewerExtension()] }

/// Darko Viewer's command line, run before the app starts (`ViewerAppDelegate.main`): `--fleet <verb>`
/// (`ViewerFleetCLI`) exits with its code; anything else launches the Viewer.
@MainActor
func handleViewerCLI(_ args: [String]) -> Int32? {
    FleetCLIRunner.fleetArguments(args).map(ViewerFleetCLI.run)
}

/// darko-display on the Mac Viewer: the fidelity mode and the Mac's sound (`DarkoViewerSession`, attached to each
/// dial before it starts), the Zero-VPN relay or Direct Wireless link a saved Mac's Connect races for
/// (`ViewerPathDial`), All Screens and Next / Previous Screen (`AllScreensPanel`), Auto-Unlock (`MacAutoUnlock`), the
/// Privacy Curtain (`PrivacyCurtainControl`), the input lease's pause (`InputLeaseHUD`), their settings and View menu
/// items, the host directory in the connect window, and for the fleet command line and support, `viewer-status.json`
/// (`ViewerStatusWriter`) and Copy Diagnostics (for AI)… (`DiagnosticsSheet.swift`).
@MainActor
final class DarkoViewerExtension: ViewerExtension {
    let settings: DarkoViewerSettings
    let directory: HostDirectoryModel
    /// The session's path and round trip (Settings › Picture, the View menu).
    let live = DarkoLiveConnection()
    let screens: AllScreensPanel
    let curtain: PrivacyCurtainControl
    private let leaseHUD = InputLeaseHUD()
    private var statusWriter: ViewerStatusWriter?
    /// Auto-Unlock for the dial in progress (a pinned dial to a Mac with it on).
    private(set) var autoUnlock: MacAutoUnlock?
    private var session: DarkoViewerSession { settings.session }
    /// The dial in progress, from `sessionWillStart` to `sessionDidEnd`.
    private var dial: (controller: ViewerController, host: String, port: UInt16)?
    /// What `makeController(for:)` was last asked for: the dial's pin ("" = trust on first use) and identity.
    private var lastTarget: ViewerDialTarget?
    /// The dial's controller reported a lost connection (the Viewer redials), as opposed to an ended session.
    private var dialFailed = false
    /// Bumped at every dial's start and end: a HELLO watch for an older dial is dropped.
    private var dialGeneration = 0
    /// Stock Hosts this Viewer already redialed without video by itself (address keys): once each, never a loop.
    private var tileOnlyRedials: Set<String> = []
    private var observers: [any NSObjectProtocol] = []
    private lazy var menu = DarkoViewMenu(settings: settings, live: live, screens: screens, curtain: curtain,
                                          autoUnlockNotice: { [weak self] in self?.autoUnlock?.notice })

    init() {
        settings = DarkoViewerSettings()
        directory = HostDirectoryModel()
        screens = AllScreensPanel(darko: settings.session)
        curtain = PrivacyCurtainControl(session: settings.session)
        session.onLog = { line in
            print("darko-viewer: \(line)")
            SessionLog.shared.text("darko", line)
        }
        curtain.onLog = { [weak self] line in self?.session.onLog?(line) }
        wireSession()
    }

    func viewerDidLaunch(_ app: any ViewerAppControls) {
        directory.start(app: app)
        leaseHUD.attach(app)
        let writer = ViewerStatusWriter(session: { [weak self] in self?.diagnosticsSession() ?? .idle },
                                        directory: { [weak self] in self?.directory.diagnostics
                                            ?? .init(syncStatus: .off, savedHostCount: 0) })
        directory.onChange = { [weak writer] in writer?.poke() }
        writer.start()
        statusWriter = writer
        // The sound's timing follows the panel's refresh rate: ProMotion, or the window moved to another display.
        for name in [NSApplication.didChangeScreenParametersNotification, NSWindow.didChangeScreenNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.displayRefreshChanged() }
            })
        }
    }

    func connectSection() -> AnyView? {
        AnyView(CloudHostsSection(model: directory))
    }

    func settingsPictureSection() -> AnyView? {
        AnyView(DarkoPictureSettings(settings: settings, live: live, curtain: curtain) { [weak self] in
            self?.showDiagnostics()
        })
    }

    func viewMenuItems() -> [NSMenuItem] {
        menu.items()
    }

    func helpMenuItems() -> [NSMenuItem] {
        [ViewerActionMenuItem(title: "Copy Diagnostics (for AI)…") { [weak self] in self?.showDiagnostics() }]
    }

    /// A typed address that is plainly one saved Mac runs that Mac's LAN-first race (`HostDirectoryModel.connectTyped`).
    func connectTyped(_ request: ViewerTypedConnect) -> Bool {
        directory.connectTyped(request)
    }

    /// The connect window's Connect or Cancel: a saved Mac's probe still running dials nothing (Wave 10B-2 review).
    func connectsSuperseded() {
        directory.cancelProbe()
    }

    /// Forget Saved Key: the saved Mac under that key leaves Your Macs with its addresses' pins, its settings kept for
    /// the session that proves its new key (`HostDirectoryModel.hostKeyForgotten`).
    func hostKeyForgotten(host: String, port: UInt16, fingerprint: String) {
        directory.hostKeyForgotten(host: host, port: port, fingerprint: fingerprint)
    }

    /// Strict Lossless against a stock Glass Act Host offers no video, so that Host sends lossless tiles only. Which
    /// Hosts are stock is remembered per address from their HELLOs; an address not seen yet is dialed as a darko
    /// Host, and if it turns out stock in Strict Lossless the session asks for one redial without video
    /// (`onStockHostNeedsTileOnlyReconnect`, `redialWithoutVideo`).
    func videoDecoders(_ decoders: ViewerVideoDecoders, host: String, port: UInt16) -> ViewerVideoDecoders {
        let known = settings.hostSpeaksDarko(host: host, port: port)
        return session.videoDecoders(base: decoders, knownStockHost: known.map { !$0 } ?? false)
    }

    /// A saved Mac's Connect that the relay or a Direct Wireless link won (`HostDirectoryModel.connect`), or the
    /// Viewer's redial after a link failed over to its standby relay: its controller over that path. Every other dial
    /// is the Viewer's own `ViewerController(host:)`.
    func makeController(for target: ViewerDialTarget) -> ViewerController? {
        lastTarget = target
        directory.pathDial.noteIdentity(target.identity)
        return directory.pathDial.takeController(for: target)
    }

    func sessionWillStart(_ controller: ViewerController, host: String, port: UInt16) {
        dialGeneration += 1
        let generation = dialGeneration
        dial = (controller, host, port)
        dialFailed = false
        // Carbon B.2: the sound's away from what the app knows (a Tailscale, MagicDNS or WAN address; an ICE or
        // relayed path), then from every path change. Set before `attach`, which chains it.
        controller.onPathChange = { [weak self] info in
            self?.pathChanged(info, generation: generation)
        }
        // Before `start()`: the engine's HELLO hook carries the mode and the sound ahead of HELLO_OK.
        session.attach(to: controller, away: Self.isAway(host: host, path: controller.pathInfo))
        displayRefreshChanged()
        // After the Viewer's own: a lost connection (the relay pre-warms again for the redial), and the display list.
        let failed = controller.onConnectionFailed
        controller.onConnectionFailed = { [weak self, weak controller] in
            if let self, let controller, self.dial?.controller === controller { self.dialFailed = true }
            failed?()
        }
        let pickerChanged = controller.onDisplayPickerChanged
        controller.onDisplayPickerChanged = { [weak self] in
            pickerChanged?()
            self?.screens.displaysChanged()
        }
        // Upstream's screen-lock notice: a Host that never follows it with `LOCK_STATE` can't auto-unlock.
        let hostNotice = controller.onHostNotice
        controller.onHostNotice = { [weak self] code in
            hostNotice?(code)
            guard code == HostNotice.screenLocked || code == HostNotice.none else { return }
            self?.autoUnlock?.screenLockNoticeArrived(locked: code == HostNotice.screenLocked)
        }
        live.begin(controller, host: host)
        screens.attach(controller)
        autoUnlock = makeAutoUnlock(controller, host: host, port: port)
        curtain.dialWillStart(fingerprint: dialTarget(host: host, port: port)?.fingerprint)
        // Nothing browses peer-to-peer Wi-Fi while a session is up: AWDL would cost it jitter (`NearbyPolicy`).
        directory.links.setConnected(true)
        watchForHello(generation: generation)
        watchForExtHello(generation: generation)
        statusWriter?.sessionStarted()
    }

    func sessionDidEnd() {
        let failed = dialFailed
        dialFailed = false
        dialGeneration += 1
        dial = nil
        session.detach()
        live.end()
        screens.sessionEnded()
        leaseHUD.hide()
        autoUnlock?.sessionEnded()
        autoUnlock = nil
        curtain.dialEnded(failed: failed)
        directory.pathDial.sessionEnded(failed: failed, deviceName: lastTarget?.deviceName ?? ViewerSession.computerName)
        directory.links.setConnected(false)
        statusWriter?.sessionEnded()
    }

    // MARK: The session's callbacks (set once; each reads the dial in progress)

    private func wireSession() {
        let session = self.session
        session.onStockHostNeedsTileOnlyReconnect = { [weak self] in self?.redialWithoutVideo() }
        session.onInputLeasePaused = { [weak self] _ in self?.leasePauseChanged() }
        session.onInputLeaseResumed = { [weak self] in self?.leasePauseChanged() }
        session.onOverviewState = { [weak self] state in self?.screens.overviewStateArrived(state) }
        session.onOverviewThumb = { [weak self] thumbnail in self?.screens.thumbnailArrived(thumbnail) }
        session.onWindowAaCaps = { [weak self] _ in self?.screens.displaysChanged() }
        session.onLockState = { [weak self] state in self?.lockStateArrived(state) }
        session.onUnlockResult = { [weak self] result in self?.autoUnlock?.unlockResultArrived(result) }
        session.onCurtainState = { [weak self] state in self?.curtain.stateArrived(state) }
    }

    /// Carbon B.2: Tailscale, MagicDNS and any WAN or relayed path are away for the sound's jitter target.
    static func isAway(host: String, path: PacketPathInfo) -> Bool {
        DarkoViewerSession.isAwayPath(path) || RelayPathLabel.inferredKind(forHost: host) != .lan
    }

    private func pathChanged(_ info: PacketPathInfo, generation: Int) {
        guard generation == dialGeneration, let dial else { return }
        session.setAway(Self.isAway(host: dial.host, path: info))
        // Auto-Unlock's relayed rule follows the path live, not just its reading at HELLO: refused as soon as a
        // relay takes over, asked again once the path is direct.
        autoUnlock?.pathChanged(Self.autoUnlockPath(info))
    }

    private func displayRefreshChanged() {
        guard dial != nil else { return }
        session.setDisplayRefresh(Double(NSScreen.main?.maximumFramesPerSecond ?? 60))
    }

    /// "Connection paused" / "Resyncing with the Mac…" while the input lease holds input back.
    private func leasePauseChanged() {
        if session.inputLeasePaused, let reason = session.inputLeasePauseReason {
            leaseHUD.show(reason)
        } else {
            leaseHUD.hide()
        }
        statusWriter?.poke()
    }

    /// What `makeController(for:)` was asked for this dial (nil: another address's).
    private func dialTarget(host: String, port: UInt16) -> ViewerDialTarget? {
        guard let target = lastTarget, target.host == host, target.port == port else { return nil }
        return target
    }

    // MARK: Auto-Unlock

    /// Only for a pinned dial (never trust on first use) to a Mac whose Auto-Unlock is on here.
    private func makeAutoUnlock(_ controller: ViewerController, host: String, port: UInt16) -> MacAutoUnlock? {
        guard let target = dialTarget(host: host, port: port), !target.fingerprint.isEmpty,
              AutoUnlockRules.isOn(target.fingerprint, in: .standard) else { return nil }
        let fp = HostRecordV1.canonicalFingerprint(target.fingerprint)
        let name = directory.hosts.first { $0.fp == fp }?.name ?? HostDirectoryModel.defaultName(for: host)
        return MacAutoUnlock(fingerprint: fp, hostName: name, darko: session, viewer: controller) { [weak self] line in
            self?.session.onLog?(line)
        }
    }

    private var unlockPath: AutoUnlockRules.Path {
        dial.map { Self.autoUnlockPath($0.controller.pathInfo) } ?? .direct
    }

    private static func autoUnlockPath(_ info: PacketPathInfo) -> AutoUnlockRules.Path {
        info.route == .relayed ? .relayed : .direct
    }

    private func lockStateArrived(_ state: DarkoLockState) {
        autoUnlock?.lockStateArrived(state, features: session.activeFeatures, path: unlockPath)
    }

    // MARK: The Host's HELLO

    /// Waits for the Host's HELLO on this dial (`hostCapsKnown`): the TLS handshake proved the key by then.
    private func watchForHello(generation: Int) {
        withObservationTracking {
            _ = session.hostCapsKnown
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.helloStateChanged(generation: generation) }
            }
        }
    }

    private func helloStateChanged(generation: Int) {
        guard generation == dialGeneration, let dial else { return }
        guard session.hostCapsKnown else { return watchForHello(generation: generation) }
        settings.noteHost(host: dial.host, port: dial.port, speaksDarko: session.hostSupportsDarko)
        let observed = dial.controller.observedHostFingerprint
        // A relay or Direct Wireless win is dialed at the record's first address, which that Connect never reached:
        // it isn't the address that worked (`lastWorkingAddress`), and it proves nothing about which key that
        // address holds (no "Key Changed" for it). The path's pinned handshake proved the record's own key.
        let viaHeldPath = directory.pathDial.isRelayDial || directory.pathDial.isLinkDial
        if let observed, !viaHeldPath {
            directory.sessionVerified(host: dial.host, port: dial.port, fingerprint: observed)
        }
        // The pinned handshake passed: a link's standby relay ends (`bye`), and a Mac reached over peer-to-peer
        // Wi-Fi is remembered for Direct Wireless.
        directory.pathDial.sessionReady(pathKind: dial.controller.pathInfo.kind)
        autoUnlock?.sessionReady(features: session.activeFeatures, path: unlockPath, observedFingerprint: observed)
        statusWriter?.poke()
    }

    // MARK: The Host's EXT_HELLO

    /// Waits for the Host's `EXT_HELLO` on this dial (it follows the HELLO): the features in force are known then.
    private func watchForExtHello(generation: Int) {
        withObservationTracking {
            _ = session.hostExtHello
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.extHelloChanged(generation: generation) }
            }
        }
    }

    /// The saved Mac's "Curtain Screen While Connected" goes out once the Host has said it offers the curtain.
    private func extHelloChanged(generation: Int) {
        guard generation == dialGeneration, let dial else { return }
        guard session.hostExtHello != nil else { return watchForExtHello(generation: generation) }
        let record = dialTarget(host: dial.host, port: dial.port).flatMap { target in
            target.fingerprint.isEmpty ? nil : directory.record(fingerprint: target.fingerprint)
        }
        curtain.extHelloArrived(curtainOnConnect: record?.curtainOnConnect == true)
    }

    /// Carbon A.1: Strict Lossless's first dial to a Host not seen before offered video, and the Host turned out to be
    /// stock (the session asks, at most once a dial). The address is noted stock, so the Viewer's own redial
    /// (`onConnectionFailed`, its only redial seam) gets no video decoders from `videoDecoders`: lossless tiles only.
    /// Once per address, so it can never loop; a live switch to Strict keeps the "Reconnect to apply" hint instead.
    private func redialWithoutVideo() {
        guard let dial else { return }
        settings.noteHost(host: dial.host, port: dial.port, speaksDarko: false)
        guard tileOnlyRedials.insert(KnownHosts.key(host: dial.host, port: dial.port)).inserted else { return }
        session.onLog?("darko: stock Glass Act Host in Strict Lossless: reconnecting once without video")
        let generation = dialGeneration
        let controller = dial.controller
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                // Still that dial (the Viewer may have ended it meanwhile).
                guard let self, self.dialGeneration == generation else { return }
                controller.onConnectionFailed?()
            }
        }
    }
}

// MARK: - Settings

/// darko-display's Viewer settings, persisted in the user defaults and applied to the session live: a change while
/// connected reaches a darko Host at once (`FIDELITY_SET` / `AUDIO_SET`).
@MainActor
@Observable
final class DarkoViewerSettings {
    let session: DarkoViewerSession
    private let defaults: UserDefaults

    private enum Key {
        static let fidelityMode = "darko.viewer.fidelityMode"
        static let compressedParams = "darko.viewer.compressedParams"
        static let audioEnabled = "darko.viewer.audioEnabled"
        static let audioSource = "darko.viewer.audioSource"
        static let audioMuted = "darko.viewer.audioMuted"
        static let hostSpeaksDarko = "darko.viewer.hostSpeaksDarko"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let mode = (defaults.object(forKey: Key.fidelityMode) as? Int).flatMap { UInt8(exactly: $0) }
            .flatMap(FidelityMode.init(rawValue:)) ?? .default
        let params = defaults.data(forKey: Key.compressedParams)
            .flatMap { try? JSONDecoder().decode(CompressedParams.self, from: $0) } ?? .default
        let source = (defaults.object(forKey: Key.audioSource) as? Int).flatMap { UInt8(exactly: $0) }
            .flatMap(AudioRequestSource.init(rawValue:)) ?? .followSharedContent
        // AV1 is the Viewer's own setting (Settings › Use AV1 video), offered on every dial when it is on; the
        // stock-host fallback never asks to redial for it.
        session = DarkoViewerSession(fidelityMode: mode, compressedParams: params,
                                     audioEnabled: defaults.object(forKey: Key.audioEnabled) as? Bool ?? true,
                                     audioSource: source, av1Available: false)
        session.audioMuted = defaults.bool(forKey: Key.audioMuted)
    }

    var fidelityMode: FidelityMode {
        get { session.fidelityMode }
        set {
            session.fidelityMode = newValue
            defaults.set(Int(newValue.rawValue), forKey: Key.fidelityMode)
        }
    }

    /// Compressed mode's caps: the measured default (3.5 Mbit/s video, 1.5 Mbit/s tiles, 75 % scale) until tuned;
    /// stored so a tuned value survives relaunch.
    var compressedParams: CompressedParams {
        get { session.compressedParams }
        set {
            session.compressedParams = newValue
            defaults.set(try? JSONEncoder().encode(newValue), forKey: Key.compressedParams)
        }
    }

    var audioEnabled: Bool {
        get { session.audioEnabled }
        set {
            session.audioEnabled = newValue
            defaults.set(newValue, forKey: Key.audioEnabled)
        }
    }

    var audioSource: AudioRequestSource {
        get { session.audioSource }
        set {
            session.audioSource = newValue
            defaults.set(Int(newValue.rawValue), forKey: Key.audioSource)
        }
    }

    /// Local only: the Host keeps sending, so unmuting is instant.
    var audioMuted: Bool {
        get { session.audioMuted }
        set {
            session.audioMuted = newValue
            defaults.set(newValue, forKey: Key.audioMuted)
        }
    }

    /// What the Host at an address said at its last HELLO: true for darko-display's extension, false for a stock
    /// Glass Act Host, nil when never seen.
    func hostSpeaksDarko(host: String, port: UInt16) -> Bool? {
        defaults.dictionary(forKey: Key.hostSpeaksDarko)?[KnownHosts.key(host: host, port: port)] as? Bool
    }

    func noteHost(host: String, port: UInt16, speaksDarko: Bool) {
        var known = defaults.dictionary(forKey: Key.hostSpeaksDarko) ?? [:]
        let key = KnownHosts.key(host: host, port: port)
        guard known[key] as? Bool != speaksDarko else { return }
        known[key] = speaksDarko
        defaults.set(known, forKey: Key.hostSpeaksDarko)
    }
}

// MARK: - Settings › Picture

/// The rows at the end of Settings › Picture: the fidelity mode, the sound, the session's path, the Privacy Curtain
/// (while the Host offers it), the Zero-VPN relay, and Copy Diagnostics (for AI)….
struct DarkoPictureSettings: View {
    let settings: DarkoViewerSettings
    let live: DarkoLiveConnection
    let curtain: PrivacyCurtainControl
    let showDiagnostics: () -> Void

    var body: some View {
        FidelityPicker(settings: settings)
        AudioSettingsRows(settings: settings)
        ConnectionStatusRows(live: live, session: settings.session)
        if live.connected {
            PrivacyCurtainRows(curtain: curtain)
        }
        RelaySettingsRows()
        LabeledContent("Troubleshooting") {
            Button("Copy Diagnostics (for AI)…", action: showDiagnostics)
                .help("Shows what would be copied first: counts, states and timings, never addresses, names or keys.")
        }
    }
}
