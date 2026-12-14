// Darko Host's extensions (vendor/glassact Apps/Host/HostExtensionPoint.swift). Compiled in place of upstream's
// HostExtensions+Default.swift, which returns none.

import AppKit
import DarkoAudioHost
import DarkoCore
import DarkoHostEngine

@MainActor
func makeHostExtensions() -> [any HostExtension] { [DarkoHostExtension()] }

/// Darko Host's command line, run before the app starts (`HostAppDelegate.main`): `--fleet <verb>` (`HostFleetCLI`)
/// exits with its code; anything else launches the Host.
@MainActor
func handleHostCLI(_ args: [String]) -> Int32? {
    FleetCLIRunner.fleetArguments(args).map(HostFleetCLI.run)
}

/// darko-display on the Host: the session bridge (`DarkoHostBridge`), per-window Aa's resizer and its crash safety
/// (`HostWindowAa`), AAC-ELD warmed at launch, the screen lock and wake for the sound, the input lease and per-window
/// Aa, Auto-Unlock (`HostUnlockService`), the Zero-VPN relay (`HostRelay`), Direct Wireless (`HostDirect`), the Mac's
/// menu bar on the device (`HostMenuBar`), the Privacy Curtain (`HostCurtain`), what the status menu says about all
/// of it, and the fleet command line's live half (`HostApprovalsWatcher`, `HostStatusWriter`).
@MainActor
final class DarkoHostExtension: HostExtension {
    /// "Allow Darko Devices to Unlock This Mac" (default on).
    static let allowUnlockKey = "darko.host.allowUnlock"

    private let bridge = DarkoHostBridge()
    private var windowAa: HostWindowAa?
    private var lockMonitor: ScreenLockMonitor?
    private let relay = HostRelay()
    private let direct = HostDirect()
    private let menuBar = HostMenuBar()
    private let curtain = HostCurtain()
    private var approvalsWatcher: HostApprovalsWatcher?
    private var statusWriter: HostStatusWriter?
    private var observers: [any NSObjectProtocol] = []
    private var workspaceObservers: [any NSObjectProtocol] = []

    var session: (any HostSessionExtension)? { bridge }

    func hostDidLaunch(_ controller: HostController) {
        let log: @MainActor (String) -> Void = { [weak controller] line in controller?.onStatus(line) }
        // The connected peer's plain input is admitted (no View Only key, a session loaded): Glass Act's live verdict,
        // which an approval change can turn mid-session (`setViewerViewOnly`). Fails closed without the controller.
        let peerHasControl: @MainActor () -> Bool = { [weak controller] in
            guard let controller else { return false }
            return controller.agentAccess.admit(agentInput: false) == nil
        }
        // First, before anything can move a window: what a crash left moved goes back (the ledger), then Quit and
        // the signals put every window back. The stage display is Glass Act's `VirtualDisplay`, never mirrored. Both
        // lift the Privacy Curtain before anything else (synchronous: the screen is lit whatever the restore does),
        // with "Lock This Mac When the Curtain Lifts" locking this Mac first (`HostCurtain.liftNow`), so SIGTERM, SIGINT,
        // SIGHUP and Quit never bare an unlocked Mac. A View Only key sizes no window.
        let windowAa = HostWindowAa(log: log)
        windowAa.recoverAndArmShutdown(beforeRestore: { [curtain] in curtain.liftNow() })
        windowAa.mayResize = peerHasControl
        self.windowAa = windowAa

        // The first AAC-ELD encoder of a process loads the codec: 13–53 ms, but 1.9–3.3 s on a loaded Mac. In the
        // background now, so the first viewer doesn't wait for it.
        DarkoHostSession.warmUpAudio()
        let darko = bridge.launch(controls: controller, windowAa: windowAa) { [weak controller] line in
            controller?.onStatus(line)
        }

        // Sound stops while the screen is locked and follows the wanted source again at the unlock; `LOCK_STATE`
        // follows it; per-window Aa retries a way back that a lock held up; the menu mirror answers `locked`. The
        // curtain's rule reads the monitor's own three states (`ScreenLockState`: locked and off console told apart,
        // from the session dictionary; an unlock by someone at this Mac lifts it), at every change of any of them.
        let monitor = ScreenLockMonitor()
        monitor.onChange = { [bridge, weak windowAa, menuBar] locked in
            bridge.screenLockChanged(locked)
            windowAa?.screenLockChanged(locked)
            menuBar.screenLockChanged(locked)
        }
        monitor.onStateChange = { [weak curtain] lockState in
            curtain?.screenLockChanged(lockState)
        }
        monitor.start()
        if monitor.isLocked {
            bridge.screenLockChanged(true)
            windowAa.screenLockChanged(true)
        }
        lockMonitor = monitor

        // The M3 extras. The mirror and the curtain read the lock now (and from the monitor after); Direct Wireless
        // advertises when its setting is on (the key is loaded by now: `HostController.loadIdentity`).
        // Live View Only check for Mac Menu Bar (mirrors Auto-Unlock & Curtain): fails closed if controller is gone.
        darko.isPeerViewOnly = { _ in !peerHasControl() }
        menuBar.start(controls: controller, darko: darko, locked: monitor.isLocked, peerMayUseMenus: peerHasControl,
                      log: log)
        curtain.start(controller: controller, darko: darko, lockState: monitor.state,
                      stageDisplayID: { [weak windowAa] in windowAa?.stageBridge.current?.displayID }, log: log)
        direct.start(controller: controller)
        bridge.attach(direct: direct, menuBar: menuBar, curtain: curtain)

        // Glass Act's hooks for the curtain. The Viewer's input at the lock screen (its password typed by hand
        // included, which loginwindow's Secure Event Input hides from the curtain's tap): the unlock that follows is
        // the Viewer's, so it never reads as someone here taking the Mac back (Glass Act never tells a pointer move;
        // the curtain's own tap counts only keys). A reconcile of Glass Act's own that
        // can't leave the curtain out any more: the curtain hears it as a refusal instead of streaming black.
        controller.onRemoteInputWhileLocked = { [weak curtain] in curtain?.remoteInputAtLockScreen() }
        controller.onCaptureExclusionLost = { [weak curtain] in curtain?.captureExclusionLost() }
        // Per-window Aa's stage warping the cursor home: the curtain takes the moves that follow as the Host's own.
        windowAa.resizer.onWarp = { [weak curtain] in curtain?.hostWarpedCursor() }

        // View Only mid-session (an approval switched at this Mac, `setViewerViewOnly`): Glass Act's observer runs
        // after every approvals change (a last-seen note too); while a session is up and its plain input is no
        // longer admitted, the curtain refuses (`notAllowed`; its session's end still lifts by its rule), the menu
        // mirror lets go of its subscription, and per-window Aa puts back what it sized. Each does nothing when it
        // has nothing of the peer's (a key View Only from the start), so the observer firing again changes nothing.
        controller.addApprovalsObserver { [bridge, weak windowAa, menuBar, curtain] in
            guard bridge.inSession, !peerHasControl() else { return }
            curtain.peerDemotedToViewOnly()
            menuBar.peerDemotedToViewOnly()
            windowAa?.peerDemotedToViewOnly()
        }

        // A wake: input from before the sleep is never injected after it (a new lease generation).
        workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [bridge] _ in
            bridge.invalidateInputGeneration(reason: .wake)
        })

        // Auto-Unlock: never for agents or view-only keys (the Host's own verdict as well as the key's), never with
        // the setting off. The curtain hears of the Host's own typing at the lock screen first
        // (`remoteInputAtLockScreen`): the unlock that follows is the Viewer's, not someone's at this Mac.
        UserDefaults.standard.register(defaults: [Self.allowUnlockKey: true])
        var unlockEnvironment = HostUnlockService.Environment.live(
            settingEnabled: { UserDefaults.standard.bool(forKey: DarkoHostExtension.allowUnlockKey) },
            isViewOnly: { [weak controller] _ in
                // Any denial for plain (non-agent) input: view only, or no session loaded. Fails closed.
                guard let controller else { return true }
                return controller.agentAccess.admit(agentInput: false) != nil
            })
        unlockEnvironment.typer = curtain.notingRemoteInput(unlockEnvironment.typer)
        darko.unlockService = HostUnlockService(environment: unlockEnvironment)

        // The Zero-VPN relay, when on and a signaling Worker is configured.
        relay.start(controller: controller)

        // The fleet command line (HostFleetCLI.swift): approvals changed outside the Host are taken in and confirmed
        // (after the relay started, so a revocation waits for its ack), and `host-status.json` follows the Host.
        startFleet(controller)

        // Options › Bandwidth is a default (`HostController.bandwidthLimitMbit`): its setter stores it, which posts
        // this synchronously, then queues its own engine update. Ours goes from the next main-queue turn, behind it.
        // Any defaults write re-applies the same limit, which costs one engine-queue hop.
        observers.append(NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: UserDefaults.standard, queue: nil
        ) { [bridge] _ in
            DispatchQueue.main.async { bridge.bandwidthSettingChanged() }
        })
        // Quit: the curtain lifts first, synchronously, whichever observer runs first (per-window Aa's lifts it too),
        // this Mac locked before it with Lock on Lift (only the first call locks).
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.curtain.liftNow()
                self?.relay.stop()
                self?.approvalsWatcher?.stop()
                self?.statusWriter?.stop()
            }
        })
    }

    // MARK: Fleet

    private func startFleet(_ controller: HostController) {
        let watcher = HostApprovalsWatcher(controller: controller, relay: relay)
        let writer = HostStatusWriter(controller: controller, relay: relay,
                                      session: { [weak self] in self?.fleetSession() ?? .idle },
                                      appliedRevision: { [weak watcher] in watcher?.appliedRevision })
        watcher.onApplied = { [weak writer] in writer?.poke() }
        controller.addApprovalsObserver { [weak writer] in writer?.poke() }
        let phaseChanged = controller.onPhase
        controller.onPhase = { [weak writer] phase in
            phaseChanged(phase)
            writer?.poke()
        }
        approvalsWatcher = watcher
        statusWriter = writer
        writer.start()
        watcher.start()
    }

    /// The session's picture and path, for `host-status.json` (`RedactedDiagnostics`: no address or key).
    private func fleetSession() -> RedactedDiagnostics.Session {
        guard bridge.inSession, let darko = bridge.darko else { return .idle }
        var session = RedactedDiagnostics.Session(connected: true, routeClass: darko.isRelayedPath ? .relay : .direct)
        if darko.viewerSpeaksDarko {
            session.fidelityMode = .init(darko.fidelity.mode)
            session.apply(darko.lastSentFidelityState)
        }
        return session
    }

    // MARK: Status menu

    func statusMenuItems() -> [NSMenuItem] {
        guard let darko = bridge.darko else { return [] }
        let status = DarkoHostStatus(inSession: bridge.inSession, speaksDarko: darko.viewerSpeaksDarko,
                                     mode: darko.fidelity.mode, state: darko.lastSentFidelityState,
                                     relayed: darko.isRelayedPath, audio: darko.audioState)
        var items: [NSMenuItem] = [
            .separator(),
            .sectionHeader(title: "Darko Display"),
            Self.item(status.fidelityTitle, symbol: status.fidelitySymbol, subtitle: status.fidelityDetail),
            Self.item(status.soundTitle, symbol: status.soundSymbol, subtitle: status.soundDetail),
        ]
        if let aa = windowAa?.menuStatus {
            items.append(Self.item(aa.title, symbol: "textformat.size", subtitle: aa.detail))
        }
        if let lease = darko.inputLeaseStatus, bridge.inSession, lease.awaitingResync {
            items.append(Self.item("Input: Paused", symbol: "pause.circle",
                                   subtitle: "Waiting for the viewer to catch up (generation \(lease.generation))"))
        }

        let relayStatus = relay.menuStatus
        items.append(Self.item(relayStatus.title, symbol: relayStatus.symbol, subtitle: relayStatus.detail))
        items.append(ActionMenuItem(title: "Use Zero-VPN Relay", isOn: HostRelay.deviceSettingOn) { [relay] in
            HostRelay.setDeviceSetting(!HostRelay.deviceSettingOn)
            relay.settingsChanged()
        })
        items.append(ActionMenuItem(title: "Set Signaling Server URL…") { [relay] in
            relay.promptForSignalingURL()
        })

        // Direct Wireless (default off): the checkmark, then, while it is on, the 5-minute window for new devices.
        let directOn = direct.isEnabled
        let directItem = ActionMenuItem(title: "Direct Wireless Connection", isOn: directOn) { [direct] in
            direct.setEnabled(!directOn)
        }
        directItem.image = NSImage(systemSymbolName: "dot.radiowaves.left.and.right", accessibilityDescription: nil)
        directItem.subtitle = direct.menuDetail
        directItem.toolTip = "Approved devices nearby connect straight to this Mac over Wi-Fi, with no network or "
            + "router between them. Off by default: while it is on, other connections can stutter."
        items.append(directItem)
        if directOn, direct.host != nil {
            let pairingOpen = direct.pairingRemaining != nil
            let pairing = ActionMenuItem(title: direct.pairingTitle, isOn: pairingOpen) { [direct] in
                if pairingOpen { direct.cancelPairingWindow() } else { direct.startPairingWindow() }
            }
            pairing.toolTip = "For 5 minutes, a new device nearby can ask to connect over Direct Wireless; you approve "
                + "it here as usual. Choose it again to stop early."
            items.append(pairing)
        }

        let unlockOn = UserDefaults.standard.bool(forKey: Self.allowUnlockKey)
        let unlock = ActionMenuItem(title: "Allow Darko Devices to Unlock This Mac", isOn: unlockOn) { [weak darko] in
            UserDefaults.standard.set(!unlockOn, forKey: DarkoHostExtension.allowUnlockKey)
            // `LOCK_STATE.canUnlock` follows the setting at the next lock reading.
            darko?.unlockService?.refresh()
        }
        unlock.toolTip = "Lets a Darko device you approved type this Mac’s password at its lock screen. Never for "
            + "view-only keys or agents."
        items.append(unlock)

        if let windowAa {
            let stage = ActionMenuItem(title: "Per-Window Aa on a Separate Display", isOn: windowAa.prefersStage) {
                [weak windowAa] in
                guard let windowAa else { return }
                windowAa.prefersStage.toggle()
            }
            stage.toolTip = "A shared window sized for the viewer moves to a display of its own, so this Mac’s own "
                + "windows stay as they are. Off: the window is resized where it is."
            items.append(stage)
        }

        items += curtain.menuItems()
        return items
    }

    /// A line of status: no action, so clicking it does nothing.
    private static func item(_ title: String, symbol: String, subtitle: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        item.subtitle = subtitle
        return item
    }
}

/// A menu item that runs a closure, optionally with a checkmark.
@MainActor
final class ActionMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(title: String, isOn: Bool? = nil, handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(ActionMenuItem.fire(_:)), keyEquivalent: "")
        target = self
        if let isOn { state = isOn ? .on : .off }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("ActionMenuItem is made in code")
    }

    @objc private func fire(_ sender: Any?) {
        handler()
    }
}

/// What the status menu says about the session, from `DarkoHostSession`'s readings. Pure.
struct DarkoHostStatus: Equatable {
    var inSession: Bool
    /// The Viewer spoke darko-display's extension (a stock Glass Act Viewer never does).
    var speaksDarko: Bool
    var mode: FidelityMode
    /// The last `FIDELITY_STATE` sent to the Viewer.
    var state: FidelityState?
    /// The session's packet path is relayed (TURN): Hybrid and Compressed are capped.
    var relayed = false
    /// The last `AUDIO_STATE` sent to the Viewer.
    var audio: DarkoAudioState?

    private var darkoSession: Bool { inSession && speaksDarko }

    var fidelityTitle: String {
        darkoSession ? "Picture: \(mode.title)" : "Picture"
    }

    var fidelitySymbol: String {
        guard darkoSession else { return "photo" }
        switch mode {
        case .hybridAuto: return "wand.and.stars"
        case .strictLossless: return "checkmark.seal"
        case .compressed: return "arrow.down.right.and.arrow.up.left"
        }
    }

    var fidelityDetail: String {
        guard inSession else { return "No viewer connected" }
        guard speaksDarko else { return "Glass Act viewer: Glass Act’s own picture" }
        let relay = relayed ? " · Relayed" : ""
        guard let state else { return "Settling…" + relay }
        let size = "\(state.captureWidth)×\(state.captureHeight)"
        if state.exact { return "Exact: every pixel as captured · \(size)" + relay }
        if state.status == .partial { return "Not exact yet: returning to full size · \(size)" + relay }
        if state.rungHalved { return "Not exact: half size on a slow link · \(size)" + relay }
        if state.videoActive { return "Not exact: video for motion · \(size)" + relay }
        return "Settling to exact · \(size)" + relay
    }

    var soundTitle: String {
        guard darkoSession, let audio else { return "Sound: Off" }
        switch audio.status {
        case .off: return "Sound: Off"
        case .starting: return "Sound: Starting…"
        case .capturing: return "Sound: On"
        case .failed: return "Sound: Not Available"
        case .locked: return "Sound: Paused"
        }
    }

    var soundSymbol: String {
        guard darkoSession, let audio else { return "speaker.slash" }
        switch audio.status {
        case .off: return "speaker.slash"
        case .starting, .capturing: return "speaker.wave.2"
        case .failed: return "speaker.badge.exclamationmark"
        case .locked: return "lock"
        }
    }

    var soundDetail: String {
        guard inSession else { return "No viewer connected" }
        guard speaksDarko else { return "Glass Act viewers don’t play sound" }
        guard let audio else { return "The viewer hasn’t asked for sound" }
        switch audio.status {
        case .capturing, .starting:
            return audio.source == .app ? "\(audio.label) (all its windows)" : audio.label
        case .off, .failed, .locked:
            return audio.problem.isEmpty ? "Turned off in the viewer" : audio.problem
        }
    }
}
