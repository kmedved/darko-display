// Darko Host: Direct Wireless (AWDL), the app's glue (MIT; M3 blueprint §3.1, §3.3). DarkoDirect's
// `DirectWirelessHost` keeps the `_darko-p2p._udp` listener up only while the setting is on and the Host has no session
// or an AWDL one, and hands each connection it accepts on awdl*/llw* to Glass Act as a `PacketTransport`:
// `HostControls.attachRemotePath` (approved non-agent keys only, never a prompt or sign-in), or, while the 5-minute
// pairing window is open, `HostControls.attachLocalPath` (the LOCAL policy: the approval prompt and sign-in too).
// Sessions admitted in the window outlive it.
//
// Off by default (`DirectWirelessHost.enabledDefaultsKey`, "DarkoDirect.hostEnabled"): AWDL costs every session on
// the radio jitter. Turning it off also ends a live AWDL session (its socket would keep AWDL up). A session on any
// other path takes the listener down; its end brings it back 1.5 s later (`DirectWirelessHostCore.advertiseDelay`).

import AppKit
import DarkoDirect
import Foundation
import GlassActTransport

@MainActor
final class HostDirect {
    /// The listener's coordinator, once this Mac's key is loaded.
    private(set) var host: DirectWirelessHost?
    /// Why Direct Wireless can't run although it is on.
    private(set) var problem: String?
    private weak var controller: HostController?

    /// Starts Direct Wireless for this Host (the persisted setting decides whether it advertises). Main, at launch.
    func start(controller: HostController) {
        self.controller = controller
        guard host == nil else { return }
        let fingerprint = controller.fingerprint
        guard !fingerprint.isEmpty else {
            // `loadIdentity` failed at launch: no key, so no TXT tag and no listener (the QUIC one isn't up either).
            problem = "This Mac’s key isn’t loaded"
            return
        }
        let hooks = DirectWirelessHost.Hooks(
            attachLocalPath: { [weak controller] path in
                guard let controller else { return path.cancel() }
                controller.attachLocalPath(path)
            },
            attachRemotePath: { [weak controller] path in
                guard let controller else { return path.cancel() }
                controller.attachRemotePath(path)
            },
            cancelLiveSession: { [weak controller] in
                // The person here switched it off: no lock after it (`disconnectViewer`), as for the menu's own
                // Disconnect.
                controller?.disconnectViewer(status: "Direct Wireless turned off: its viewer was disconnected")
            },
            onStatus: { [weak controller] line in controller?.onStatus("darko \(line)") })
        let host = DirectWirelessHost(fingerprint: fingerprint, hooks: hooks)
        host.start()
        self.host = host
        problem = nil
    }

    // MARK: Session (DarkoHostBridge)

    /// A session began on a path of `kind` (`QUICTransport.pathInfo.kind`): anything but AWDL takes the listener
    /// down for its length.
    func sessionBegan(kind: PacketPathInfo.Kind) {
        host?.sessionBegan(kind: kind)
    }

    /// The session ended: the listener comes back after the advertise delay (still up for an AWDL session's).
    func sessionEnded() {
        host?.sessionEnded()
    }

    // MARK: Settings

    /// "Direct Wireless Connection" (default off).
    var isEnabled: Bool {
        host?.isEnabled ?? UserDefaults.standard.bool(forKey: DirectWirelessHost.enabledDefaultsKey)
    }

    /// The checkmark: persisted; off cancels the listener, any pairing window and a live AWDL session.
    func setEnabled(_ on: Bool) {
        if let host {
            host.setEnabled(on)
        } else {
            UserDefaults.standard.set(on, forKey: DirectWirelessHost.enabledDefaultsKey)
        }
    }

    /// "Allow New Devices Over Direct Wireless (5 min)": new devices nearby get the approval prompt for 5 minutes.
    func startPairingWindow() {
        host?.openPairingWindow()
    }

    func cancelPairingWindow() {
        host?.closePairingWindow()
    }

    /// The pairing window's time left, while it is open.
    var pairingRemaining: Duration? {
        guard let host, let until = host.core.pairingUntil else { return nil }
        let left = until - ContinuousClock.now
        return left > .zero ? left : nil
    }

    // MARK: Status (the status menu)

    /// The pairing item's title: "(5 min)" while closed, the time left ("4:32 left") while open.
    var pairingTitle: String {
        guard let left = pairingRemaining else { return "Allow New Devices Over Direct Wireless (5 min)" }
        return "Allow New Devices Over Direct Wireless (\(Self.countdown(left)) left)"
    }

    /// "m:ss", rounded up (a window with 0.4 s left still says 0:01).
    static func countdown(_ left: Duration) -> String {
        let components = left.components
        let seconds = max(0, Int(components.seconds) + (components.attoseconds > 0 ? 1 : 0))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    /// The checkmark item's subtitle.
    var menuDetail: String {
        guard isEnabled else { return "Off: viewers reach this Mac on a network only" }
        guard let host else { return problem ?? "Not available" }
        if pairingRemaining != nil { return "New devices nearby can ask to connect" }
        if host.core.listening { return "Approved devices nearby can connect without a network" }
        if case .live(let kind) = host.core.session, kind != .peerToPeer {
            return "Paused while a viewer is connected another way"
        }
        return "Starting…"
    }
}
