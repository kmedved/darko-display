// Darko Host's extensions (vendor/glassact Apps/Host/HostExtensionPoint.swift). Compiled in place of upstream's
// HostExtensions+Default.swift, which returns none.

import AppKit
import DarkoAudioHost
import DarkoCore
import DarkoHostEngine

@MainActor
func makeHostExtensions() -> [any HostExtension] { [DarkoHostExtension()] }

/// darko-display on the Host: the session bridge (`DarkoHostBridge`), AAC-ELD warmed at launch, the screen lock for
/// the sound, and what the status menu says about the picture and the sound.
@MainActor
final class DarkoHostExtension: HostExtension {
    private let bridge = DarkoHostBridge()
    private var lockMonitor: ScreenLockMonitor?
    private var defaultsObserver: (any NSObjectProtocol)?

    var session: (any HostSessionExtension)? { bridge }

    func hostDidLaunch(_ controller: HostController) {
        // The first AAC-ELD encoder of a process loads the codec: 13–53 ms, but 1.9–3.3 s on a loaded Mac. In the
        // background now, so the first viewer doesn't wait for it.
        DarkoHostSession.warmUpAudio()
        let darko = bridge.launch(controls: controller) { [weak controller] line in controller?.onStatus(line) }
        // Sound stops while the screen is locked and follows the wanted source again at the unlock.
        let monitor = ScreenLockMonitor()
        monitor.onChange = { [weak darko] locked in darko?.screenLockChanged(locked) }
        monitor.start()
        if monitor.isLocked { darko.screenLockChanged(true) }
        lockMonitor = monitor
        // Options › Bandwidth is a default (`HostController.bandwidthLimitMbit`): its setter stores it, which posts
        // this synchronously, then queues its own engine update. Ours goes from the next main-queue turn, behind it.
        // Any defaults write re-applies the same limit, which costs one engine-queue hop.
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: UserDefaults.standard, queue: nil
        ) { [bridge] _ in
            DispatchQueue.main.async { bridge.bandwidthSettingChanged() }
        }
    }

    func statusMenuItems() -> [NSMenuItem] {
        guard let darko = bridge.darko else { return [] }
        let status = DarkoHostStatus(inSession: bridge.inSession, speaksDarko: darko.viewerSpeaksDarko,
                                     mode: darko.fidelity.mode, state: darko.lastSentFidelityState,
                                     audio: darko.audioState)
        return [
            .separator(),
            .sectionHeader(title: "Darko Display"),
            Self.item(status.fidelityTitle, symbol: status.fidelitySymbol, subtitle: status.fidelityDetail),
            Self.item(status.soundTitle, symbol: status.soundSymbol, subtitle: status.soundDetail),
        ]
    }

    /// A line of status: no action, so clicking it does nothing.
    private static func item(_ title: String, symbol: String, subtitle: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        item.subtitle = subtitle
        return item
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
        guard let state else { return "Settling…" }
        let size = "\(state.captureWidth)×\(state.captureHeight)"
        if state.exact { return "Exact: every pixel as captured · \(size)" }
        if state.status == .partial { return "Not exact yet: returning to full size · \(size)" }
        if state.rungHalved { return "Not exact: half size on a slow link · \(size)" }
        if state.videoActive { return "Not exact: video for motion · \(size)" }
        return "Settling to exact · \(size)"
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
