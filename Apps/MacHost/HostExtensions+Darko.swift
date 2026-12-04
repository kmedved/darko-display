// Darko Host's extensions (vendor/glassact Apps/Host/HostExtensionPoint.swift). Compiled in place of upstream's
// HostExtensions+Default.swift, which returns none.

import AppKit
import DarkoAudioHost
import DarkoCore
import DarkoHostEngine

@MainActor
func makeHostExtensions() -> [any HostExtension] { [DarkoHostExtension()] }

/// darko-display on the Host: the session bridge (`DarkoHostBridge`), per-window Aa's resizer and its crash safety
/// (`HostWindowAa`), AAC-ELD warmed at launch, the screen lock and wake for the sound, the input lease and per-window
/// Aa, Auto-Unlock (`HostUnlockService`), the Zero-VPN relay (`HostRelay`), Direct Wireless (`HostDirect`), the Mac's
/// menu bar on the device (`HostMenuBar`), the Privacy Curtain (`HostCurtain`), and what the status menu says about all
/// of it.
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
    private var observers: [any NSObjectProtocol] = []
    private var workspaceObservers: [any NSObjectProtocol] = []

    var session: (any HostSessionExtension)? { bridge }

    func hostDidLaunch(_ controller: HostController) {
        let log: @MainActor (String) -> Void = { [weak controller] line in controller?.onStatus(line) }
        // First, before anything can move a window: what a crash left moved goes back (the ledger), then Quit and
        // the signals put every window back. The stage display is Glass Act's `VirtualDisplay`, never mirrored. Both
        // lift the Privacy Curtain before anything else (synchronous: the screen is lit whatever the restore does).
        let windowAa = HostWindowAa(log: log)
        windowAa.recoverAndArmShutdown(beforeRestore: { [curtain] in curtain.liftNow() })
        self.windowAa = windowAa

        // The first AAC-ELD encoder of a process loads the codec: 13–53 ms, but 1.9–3.3 s on a loaded Mac. In the
        // background now, so the first viewer doesn't wait for it.
        DarkoHostSession.warmUpAudio()
        let darko = bridge.launch(controls: controller, windowAa: windowAa) { [weak controller] line in
            controller?.onStatus(line)
        }

        // Sound stops while the screen is locked and follows the wanted source again at the unlock; `LOCK_STATE`
        // follows it; per-window Aa retries a way back that a lock held up; the menu mirror answers `locked`; the
        // curtain's rule reads the lock (an unlock by someone at this Mac lifts it).
        let monitor = ScreenLockMonitor()
        monitor.onChange = { [bridge, weak windowAa, menuBar, curtain] locked in
            bridge.screenLockChanged(locked)
            windowAa?.screenLockChanged(locked)
            menuBar.screenLockChanged(locked)
            curtain.screenLockChanged(locked)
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
        darko.isPeerViewOnly = { [weak controller] _ in
            guard let controller else { return true }
            return controller.agentAccess.admit(agentInput: false) != nil
        }
        menuBar.start(controls: controller, darko: darko, locked: monitor.isLocked, log: log)
        curtain.start(controller: controller, darko: darko, locked: monitor.isLocked,
                      stageDisplayID: { [weak windowAa] in windowAa?.stageBridge.current?.displayID }, log: log)
        direct.start(controller: controller)
        bridge.attach(direct: direct, menuBar: menuBar, curtain: curtain)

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

        // Options › Bandwidth is a default (`HostController.bandwidthLimitMbit`): its setter stores it, which posts
        // this synchronously, then queues its own engine update. Ours goes from the next main-queue turn, behind it.
        // Any defaults write re-applies the same limit, which costs one engine-queue hop.
        observers.append(NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: UserDefaults.standard, queue: nil
        ) { [bridge] _ in
            DispatchQueue.main.async { bridge.bandwidthSettingChanged() }
        })
        // Quit: the curtain lifts first, synchronously, whichever observer runs first (per-window Aa's lifts it too).
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.curtain.liftNow()
                self?.relay.stop()
            }
        })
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
