// Darko Host: the Zero-VPN relay (transport blueprint §3.4). DarkoRelay's `RelayHost` keeps this Host's room open at
// the signaling Worker, publishes the approved viewers, answers each one with an ICE session, and hands the connected
// path to Glass Act (`HostControls.attachRemotePath`: approved non-agent keys only, never a prompt or sign-in). The
// Host's key never leaves `HostController`: hellos are signed through `signWithHostKey`.
//
// On when the device setting is on (`RelayDefaults.relayEnabledKey`, unset = on) and a signaling Worker is configured
// (`RelayDefaults.signalingBaseURL`: this Mac's override, else the build's default).

import AppKit
import DarkoRelay
import Foundation
import GlassActTransport

@MainActor
final class HostRelay {
    private(set) var relay: RelayHost?
    /// The Worker `relay` talks to.
    private(set) var baseURL: URL?
    /// Why the relay isn't running although it is on and set up.
    private(set) var problem: String?
    private weak var controller: HostController?
    private var observingApprovals = false

    /// Starts (or restarts) the relay for this Host. Main, at launch.
    func start(controller: HostController) {
        self.controller = controller
        if !observingApprovals {
            observingApprovals = true
            // Kept for the Host's lifetime: every approval, sign-in, forget or view-only change re-publishes.
            controller.addApprovalsObserver { [weak self] in self?.approvalsChanged() }
        }
        settingsChanged()
    }

    /// The device setting or the Worker URL changed: stop, then start again if on.
    func settingsChanged() {
        guard let controller else { return }
        let base = RelayDefaults.signalingBaseURL()
        guard RelayDefaults.isRelayEnabled(), let base else {
            stop()
            problem = nil
            return
        }
        if let relay, base == baseURL {
            relay.setAllowedViewers(controller.remoteViewerFingerprints)
            return
        }
        stop()
        guard let publicKey = controller.hostPublicKeyX963 else {
            problem = "This Mac’s key isn’t loaded"
            return
        }
        let signer: ClosureRelaySigner
        do {
            signer = try ClosureRelaySigner(publicKeyX963: publicKey) { [weak controller] message in
                controller?.signWithHostKey(message)
            }
        } catch {
            problem = "This Mac’s key can’t sign for the relay"
            return
        }
        let relay = RelayHost(
            configuration: RelayHost.Configuration(baseURL: base, deviceName: HostPresence.computerName),
            signer: signer,
            attachRemotePath: { [weak controller] transport in
                guard let controller else { return transport.cancel() }
                controller.attachRemotePath(transport)
            })
        relay.onLog = { [weak controller] line in controller?.onStatus("darko relay: \(line)") }
        relay.start(allowedViewers: controller.remoteViewerFingerprints)
        self.relay = relay
        baseURL = base
        problem = nil
        controller.onStatus("darko relay: starting (\(base.host ?? base.absoluteString))")
    }

    /// Quit or the relay switched off: every relay session ends with `bye` (revoking its TURN credentials).
    func stop() {
        relay?.stop()
        relay = nil
        baseURL = nil
    }

    private func approvalsChanged() {
        guard let relay, let controller else { return }
        relay.setAllowedViewers(controller.remoteViewerFingerprints)
    }

    // MARK: Settings

    /// The device's own switch (unset: on), apart from whether a Worker is configured.
    static var deviceSettingOn: Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: RelayDefaults.relayEnabledKey) == nil
            || defaults.bool(forKey: RelayDefaults.relayEnabledKey)
    }

    static func setDeviceSetting(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: RelayDefaults.relayEnabledKey)
    }

    /// The URL as this Mac has it set (its override), else the build's default.
    static var configuredURLText: String {
        UserDefaults.standard.string(forKey: RelayDefaults.signalingURLOverrideKey)
            ?? RelayDefaults.signalingURL?.absoluteString ?? ""
    }

    // MARK: Status (the status menu)

    var menuStatus: (title: String, detail: String, symbol: String) {
        guard Self.deviceSettingOn else {
            return ("Zero-VPN Relay: Off", "Viewers reach this Mac on its network or Tailscale only", "network.slash")
        }
        guard let relay, let baseURL else {
            if let problem { return ("Zero-VPN Relay: Not Available", problem, "exclamationmark.triangle") }
            return ("Zero-VPN Relay: Not Set Up", "Set a signaling server URL to reach this Mac from anywhere",
                    "network")
        }
        let server = baseURL.host ?? baseURL.absoluteString
        guard relay.isOnline else { return ("Zero-VPN Relay: Connecting…", server, "network") }
        let viewers = relay.allowedViewers.count
        let sessions = relay.liveSessionCount
        var detail = "\(server) · \(viewers) approved viewer\(viewers == 1 ? "" : "s")"
        if sessions > 0 { detail += " · \(sessions) relayed session\(sessions == 1 ? "" : "s")" }
        return ("Zero-VPN Relay: Online", detail, "network")
    }

    /// "Set Signaling Server URL…": a simple prompt; a URL that isn't ws(s)/http(s) is refused. Empty clears this
    /// Mac's override.
    func promptForSignalingURL() {
        let alert = NSAlert()
        alert.messageText = "Signaling Server URL"
        alert.informativeText = "The Darko signaling Worker this Mac keeps its relay room open at, such as "
            + "wss://darko-signaling.example.workers.dev. Leave it empty to use the default."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
        field.stringValue = Self.configuredURLText
        field.placeholderString = "wss://darko-signaling.example.workers.dev"
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard RelayDefaults.setSignalingURLOverride(field.stringValue) else {
            let refused = NSAlert()
            refused.messageText = "That Isn’t a Signaling Server URL"
            refused.informativeText = "Use a wss:// or https:// address, like wss://darko-signaling.example.workers.dev."
            refused.runModal()
            return
        }
        settingsChanged()
    }
}
