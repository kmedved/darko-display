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
    FleetCLI.arguments(args).map(ViewerFleetCLI.cli.run)
}

/// darko-display on the Mac Viewer: attaches `DarkoViewerSession` to each dial before it starts, and wires it to the
/// parts around it, their settings and menu items, and the saved Macs in the connect window.
@MainActor
final class DarkoViewerExtension: ViewerExtension {
    let settings: DarkoViewerSettings
    let directory: HostDirectoryModel
    /// The session's path and round trip (Settings › Picture, the View menu).
    let live = DarkoLiveConnection()
    let screens: AllScreensPanel
    let curtain: PrivacyCurtainControl
    private let leaseHUD = InputLeaseHUD()
    private var statusWriter: StatusFileWriter<ViewerFleetFiles.Status>?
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
    /// Sequence counter for lease-checked `HUMAN_TEXT_SEND` frames forwarded from synthetic Unicode typing.
    private var humanTextSeq: UInt16 = 0
    private var observers: [any NSObjectProtocol] = []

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
        directory.onRedialPathFound = { [weak self] in self?.giveUpUnansweredDial() }
        leaseHUD.attach(app)
        let writer = StatusFileWriter<ViewerFleetFiles.Status>(ViewerFleetFiles.statusURL) { [weak self] in
            guard let self else { return nil }
            return ViewerFleetFiles.Status(pid: getpid(), updatedAt: Date(), build: BuildInfo.fleetStamp,
                                           session: self.diagnosticsSession(), directory: self.directory.diagnostics)
        }
        directory.onChange = { [weak writer] in writer?.poke() }
        writer.poke()
        statusWriter = writer
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak writer] _ in
            MainActor.assumeIsolated { writer?.stop() }
        })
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

    func helpMenuItems() -> [NSMenuItem] {
        [ActionMenuItem("Copy Diagnostics (for AI)…") { [weak self] in self?.showDiagnostics() }]
    }

    /// A typed address that is plainly one saved Mac runs that Mac's race (`HostDirectoryModel.connectTyped`).
    func connectTyped(_ request: ViewerTypedConnect) -> Bool {
        directory.connectTyped(request)
    }

    /// The connect window's Connect or Cancel: a saved Mac's race still running dials nothing.
    func connectsSuperseded() {
        directory.connectsSuperseded()
    }

    func redialsEnded() {
        directory.cancelProbe()
        curtain.dialEnded(redials: false)
    }

    /// Forget Saved Key: the saved Mac under that key leaves Your Macs with its addresses' pins, its settings kept for
    /// the session that proves its new key (`HostDirectoryModel.hostKeyForgotten`).
    func hostKeyForgotten(host: String, port: UInt16, fingerprint: String) {
        directory.hostKeyForgotten(host: host, port: port, fingerprint: fingerprint)
    }

    /// Synthetic Unicode typing (`keyCode == 0` with Unicode payload, e.g. `CGEventKeyboardSetUnicodeString`):
    /// sends on Darko's lease-checked `HUMAN_TEXT_SEND` path instead of forwarding virtual keyCode 0 (`a`).
    func sendSyntheticText(_ text: String) -> Bool {
        guard session.activeFeatures.contains(.humanText), !text.isEmpty else { return false }
        let chunks = Self.humanTextChunks(text)
        guard !chunks.isEmpty else { return false }
        dial?.controller.noteHumanInput()
        for chunk in chunks {
            humanTextSeq &+= 1
            if humanTextSeq == 0 { humanTextSeq = 1 }
            guard let message = DarkoHumanTextSend(seq: humanTextSeq, text: chunk, pressReturn: false) else { continue }
            _ = session.sendHumanText(message)
        }
        return true
    }

    /// Splits typable text into UTF-8 chunks that each fit `DarkoHumanTextSend.maxTextBytes`, or returns `[]`
    /// if any character is rejected by `DarkoHumanTextSend.isTypable`.
    private static func humanTextChunks(_ text: String) -> [String] {
        guard let probe = DarkoHumanTextSend(seq: 1, text: text, pressReturn: false) else {
            var chunks: [String] = []
            var current = ""
            for scalar in text.unicodeScalars {
                let s = String(scalar)
                guard DarkoHumanTextSend(seq: 1, text: s, pressReturn: false)?.isTypable == true else { return [] }
                if current.utf8.count + s.utf8.count > DarkoHumanTextSend.maxTextBytes {
                    if !current.isEmpty { chunks.append(current) }
                    current = s
                } else {
                    current.append(s)
                }
            }
            if !current.isEmpty { chunks.append(current) }
            return chunks
        }
        return probe.isTypable ? [text] : []
    }

    /// Strict Lossless against a stock Glass Act Host offers no video, so that Host sends lossless tiles only. Which
    /// Hosts are stock is remembered per address from their HELLOs; an address not seen yet is dialed as a darko
    /// Host, and if it turns out stock in Strict Lossless the session asks for one redial without video
    /// (`onStockHostNeedsTileOnlyReconnect`, `redialWithoutVideo`).
    func videoDecoders(_ decoders: ViewerVideoDecoders, host: String, port: UInt16) -> ViewerVideoDecoders {
        let known = settings.hostSpeaksDarko(host: host, port: port)
        return session.videoDecoders(base: decoders, knownStockHost: known.map { !$0 } ?? false)
    }

    /// The controller over the path a saved Mac's race holds for this dial (`ViewerPathDial`). Every other dial is the
    /// Viewer's own `ViewerController(host:)`.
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
        // The sound's away from what the app knows (a Tailscale, MagicDNS or WAN address; an ICE or relayed path),
        // then from every path change. Set before `attach`, which chains it.
        controller.onPathChange = { [weak self] info in
            self?.pathChanged(info, generation: generation)
        }
        // Before `start()`: the engine's HELLO hook carries the mode and the sound ahead of HELLO_OK.
        session.attach(to: controller, away: Self.isAway(host: host, path: controller.pathInfo))
        displayRefreshChanged()
        // After the Viewer's own: a lost connection (its paths are raced again for the redial).
        let failed = controller.onConnectionFailed
        controller.onConnectionFailed = { [weak self, weak controller] in
            if let self, let controller, self.dial?.controller === controller { self.dialFailed = true }
            failed?()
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
        autoUnlock = makeAutoUnlock(controller, host: host)
        curtain.dialWillStart(fingerprint: lastTarget?.fingerprint)
        when({ [session] in session.hostCapsKnown }, generation: generation) { [weak self] in self?.helloArrived() }
        when({ [session] in session.hostExtHello != nil }, generation: generation) { [weak self] in
            self?.extHelloArrived()
        }
        statusWriter?.write(every: 5)
    }

    func sessionDidEnd() {
        let failed = dialFailed
        // Later redials of a Mac still asking its user often fail without saying so.
        let awaitsApproval = dial?.controller.lastFailureAwaitsApproval == true || directory.isAwaitingApproval
        dialFailed = false
        dialGeneration += 1
        dial = nil
        session.detach()
        live.end()
        screens.sessionEnded()
        leaseHUD.hide()
        autoUnlock?.sessionEnded()
        autoUnlock = nil
        curtain.dialEnded(redials: failed)
        let warmRelay = directory.pathDial.sessionEnded(failed: failed, awaitsApproval: awaitsApproval)
        directory.links.setConnected(false)
        if failed, awaitsApproval {
            // The address or the link that asked the Mac's user works, and only redialing it tells the answer.
            directory.cancelRace()
        } else if failed, let lastTarget {
            directory.raceForRedial(of: lastTarget, warmRelay: warmRelay)
        } else {
            warmRelay?.close()
            directory.cancelProbe()
        }
        statusWriter?.write(every: nil)
    }

    // MARK: The session's callbacks (set once; each reads the dial in progress)

    private func wireSession() {
        let session = self.session
        session.onStockHostNeedsTileOnlyReconnect = { [weak self] in self?.redialWithoutVideo() }
        session.onInputLeasePaused = { [weak self] _ in self?.leasePauseChanged() }
        session.onInputLeaseResumed = { [weak self] in self?.leasePauseChanged() }
        session.onOverviewState = { [weak self] state in self?.screens.model.overviewStateArrived(state) }
        session.onOverviewThumb = { [weak self] thumbnail in self?.screens.model.overviewThumbArrived(thumbnail) }
        session.onWindowAaCaps = { [weak self] caps in self?.screens.model.stageDisplayID = caps.stageDisplayID }
        session.onLockState = { [weak self] state in self?.lockStateArrived(state) }
        session.onUnlockResult = { [weak self] result in self?.autoUnlock?.unlockResultArrived(result) }
        session.onCurtainState = { [weak self] state in self?.curtain.stateArrived(state) }
        session.onAgentStatus = { [weak self] status in self?.dial?.controller.viewOnly = !status.canStop }
    }

    /// The redial's race found the Mac, and the Viewer is still dialing an address that hasn't answered: that dial
    /// fails now, not at its timeout, and the redial a second later goes the way that was found.
    private func giveUpUnansweredDial() {
        guard let dial, dial.controller.observedHostFingerprint == nil else { return }
        dial.controller.onConnectionFailed?()
    }

    /// Tailscale, MagicDNS and any WAN or relayed path are away for the sound's jitter target.
    static func isAway(host: String, path: PacketPathInfo) -> Bool {
        DarkoViewerSession.isAwayPath(path) || HostAddress.Kind.inferred(forHost: host) != .lan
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

    // MARK: Auto-Unlock

    /// Only for a pinned dial (never trust on first use) to a Mac whose Auto-Unlock is on here.
    private func makeAutoUnlock(_ controller: ViewerController, host: String) -> MacAutoUnlock? {
        guard let target = lastTarget, !target.fingerprint.isEmpty,
              AutoUnlockRules.isOn(target.fingerprint, in: .standard) else { return nil }
        let fp = HostRecordV1.canonicalFingerprint(target.fingerprint)
        let name = directory.hosts.first { $0.fp == fp }?.name ?? HostRecordV1.defaultName(for: host)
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

    // MARK: The Host's HELLO and EXT_HELLO

    /// Runs `run` once `ready` turns true during this dial.
    private func when(_ ready: @escaping @MainActor () -> Bool, generation: Int, run: @escaping @MainActor () -> Void) {
        withObservationTracking {
            _ = ready()
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, generation == self.dialGeneration else { return }
                    if ready() { run() } else { self.when(ready, generation: generation, run: run) }
                }
            }
        }
    }

    /// The TLS handshake proved the key by now.
    private func helloArrived() {
        guard let dial else { return }
        // Nothing browses peer-to-peer Wi-Fi while a session is up: AWDL would cost it jitter (`NearbyPolicy`). Not
        // before: a redial still looks for the Mac there beside the address it dials.
        directory.links.setConnected(true)
        settings.noteHost(host: dial.host, port: dial.port, speaksDarko: session.hostSupportsDarko)
        let observed = dial.controller.observedHostFingerprint
        // A relay or a link is dialed as the record's first address, which was never reached: it isn't the address that
        // worked (`workingAddresses`), and nothing was proved about which key it holds (no "Key Changed" for it).
        if let observed, !directory.pathDial.bypassesAddresses {
            directory.sessionVerified(host: dial.host, port: dial.port, fingerprint: observed)
        }
        directory.cancelProbe()
        directory.pathDial.sessionReady(pathKind: dial.controller.pathInfo.kind)
        autoUnlock?.sessionReady(features: session.activeFeatures, path: unlockPath, observedFingerprint: observed)
        statusWriter?.poke()
    }

    /// The features in force are known: the saved Mac's "Curtain Screen While Connected" goes out if the Host offers
    /// the curtain.
    private func extHelloArrived() {
        let record = lastTarget.flatMap { directory.record(fingerprint: $0.fingerprint) }
        curtain.extHelloArrived(fingerprint: dial?.controller.observedHostFingerprint,
                                curtainOnConnect: record?.curtainOnConnect == true)
    }

    /// Strict Lossless's first dial to a Host not seen before offered video, and the Host turned out to be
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
        static let audioEnabled = "darko.viewer.audioEnabled"
        static let audioSource = "darko.viewer.audioSource"
        static let audioMuted = "darko.viewer.audioMuted"
        static let hostSpeaksDarko = "darko.viewer.hostSpeaksDarko"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let mode = (defaults.object(forKey: Key.fidelityMode) as? Int).flatMap { UInt8(exactly: $0) }
            .flatMap(FidelityMode.init(rawValue:)) ?? .default
        let source = (defaults.object(forKey: Key.audioSource) as? Int).flatMap { UInt8(exactly: $0) }
            .flatMap(AudioRequestSource.init(rawValue:)) ?? .followSharedContent
        session = DarkoViewerSession(fidelityMode: mode,
                                     audioEnabled: defaults.object(forKey: Key.audioEnabled) as? Bool ?? true,
                                     audioSource: source)
        session.audioMuted = defaults.bool(forKey: Key.audioMuted)
    }

    var fidelityMode: FidelityMode {
        get { session.fidelityMode }
        set {
            session.fidelityMode = newValue
            defaults.set(Int(newValue.rawValue), forKey: Key.fidelityMode)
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
