// Darko Viewer: the Zero-VPN path (transport blueprint §3.4) and how the session's path reads. A saved Mac's Connect
// races its direct addresses against an ICE session pre-warmed over the relay (`HostDirectoryModel.connect`,
// `ConnectionPathSelector`); when the relay wins, its path is held here until the Viewer's dial asks for its
// controller (`ViewerExtension.makeController(for:)` → `ViewerController(path:)`). A direct winner is dialed as the
// Viewer's own `ViewerController(host:)`.

import DarkoRelay
import DarkoSync
import DarkoViewerEngine
import Foundation
import GlassActSession
import GlassActTransport
import Observation
import Security
import SwiftUI

// MARK: - The relay dial

/// A relay path that won a saved Mac's race, waiting for its dial, and the one under the live session.
@MainActor
final class ViewerRelayDial {
    /// A held path nobody dialed within this long is closed (`bye`, so its TURN credentials are revoked).
    static let pendingLifetime: Duration = .seconds(30)

    private struct Pending {
        var id: Int
        /// Canonical.
        var fingerprint: String
        var record: HostRecordV1
        /// The address the dial is made with (`ViewerAppControls.connect` needs one; the path ignores it).
        var address: HostAddress
        var session: ICESession
    }

    private var pending: Pending?
    private var nextID = 0
    /// The relay session under the live controller (its path's owner; closed when the session ends).
    private var live: (session: ICESession, record: HostRecordV1, address: HostAddress)?
    /// This Viewer's identity (the dials' `ViewerDialTarget.identity`), which signs relay hellos.
    private var identity: SecIdentity?
    private var signer: (any RelaySigning)?
    private var signerFailed = false

    /// The live session came through the relay.
    var isRelayDial: Bool { live != nil }

    /// The Viewer's identity, as each dial carries it.
    func noteIdentity(_ identity: SecIdentity?) {
        guard let identity, self.identity == nil else { return }
        self.identity = identity
    }

    /// The relay for a saved Mac: nil when it is off (here or for that Mac), no signaling Worker is configured, or
    /// there is no key to sign with.
    func configuration(for record: HostRecordV1, deviceName: String) -> RelayDialConfiguration? {
        guard RelayDefaults.isRelayEnabled(for: record.relay), let signer = relaySigner() else { return nil }
        return RelayDialConfiguration(record: record, signer: signer, deviceName: deviceName)
    }

    /// The Viewer's own identity key (`QUICIdentity.loadForApp`, as `ViewerAppDelegate` loads it): relay hellos are
    /// signed with the key the Host approved.
    private func relaySigner() -> (any RelaySigning)? {
        if let signer { return signer }
        guard !signerFailed else { return nil }
        let loaded = identity ?? (try? QUICIdentity.loadForApp(directory: AppPaths.dataDirectory, name: "viewer-identity",
                                                              commonName: "glassact-viewer"))?.identity
        guard let loaded, let made = try? SecIdentityRelaySigner(identity: loaded) else {
            signerFailed = true
            return nil
        }
        identity = loaded
        signer = made
        return made
    }

    /// A relay path won the race for `record`: held for the dial `HostDirectoryModel` makes next, at `address`.
    func hold(_ session: ICESession, record: HostRecordV1, address: HostAddress) {
        discardPending()
        nextID += 1
        let id = nextID
        pending = Pending(id: id, fingerprint: HostRecordV1.canonicalFingerprint(record.fp), record: record,
                          address: address, session: session)
        Task { [weak self] in
            try? await Task.sleep(for: Self.pendingLifetime)
            guard let self, self.pending?.id == id else { return }
            self.discardPending()
        }
    }

    /// The dial for a held path (same key, same address): its controller over the ICE path. Nil otherwise: the
    /// Viewer dials directly.
    func takeController(for target: ViewerDialTarget) -> ViewerController? {
        guard let held = pending, held.address.host == target.host, held.address.port == target.port,
              HostRecordV1.canonicalFingerprint(target.fingerprint) == held.fingerprint else { return nil }
        pending = nil
        guard let path = held.session.transport, !path.isCancelled else {
            held.session.close()
            return nil
        }
        endLive()
        live = (held.session, held.record, held.address)
        return ViewerController(path: path, fingerprint: target.fingerprint, identity: target.identity,
                                cursorMetadata: target.cursorMetadata, videoDecoders: target.videoDecoders,
                                deviceName: target.deviceName)
    }

    /// The dial's controller stopped. A relay session is closed (`bye`); if it was lost (`failed`) rather than ended,
    /// a new relay path is pre-warmed for the Viewer's own redial, held as a Connect's would be.
    func sessionEnded(failed: Bool, deviceName: String) {
        guard let ended = live else { return }
        endLive()
        guard failed, let config = configuration(for: ended.record, deviceName: deviceName),
              let prewarm = ConnectionPathSelector.viewerRacers(hostFingerprint: ended.record.fp, deviceName: deviceName,
                                                                relay: config).prewarmRelay else { return }
        let record = ended.record, address = ended.address
        Task { [weak self] in
            guard let session = await prewarm() else { return }
            guard let self else { return session.close() }
            self.hold(session, record: record, address: address)
        }
    }

    private func endLive() {
        live?.session.close()
        live = nil
    }

    private func discardPending() {
        pending?.session.close()
        pending = nil
    }
}

// MARK: - The live session's path

/// The session now, for the path badge and the round trip (View menu, Settings › Picture).
@MainActor
@Observable
final class DarkoLiveConnection {
    @ObservationIgnored private(set) weak var controller: ViewerController?
    /// The address dialed (a relayed session's is the saved address its dial was made with).
    private(set) var host: String?
    private(set) var connected = false

    func begin(_ controller: ViewerController, host: String) {
        self.controller = controller
        self.host = host
        connected = true
    }

    func end() {
        controller = nil
        host = nil
        connected = false
    }

    /// "Direct · LAN", "Direct · Tailscale", "Internet · P2P", "Internet · Relayed (UDP)", …
    var pathText: String? {
        guard let controller else { return nil }
        return RelayPathLabel.text(for: controller.pathInfo, directHost: host)
    }

    /// The path is relayed through TURN.
    var isRelayed: Bool { controller?.pathInfo.route == .relayed }

    /// QUIC's smoothed round trip, e.g. "3.2 ms" (nil until the first ACK).
    var rttText: String? {
        controller?.transportRTTMedianUS.map(Self.formatRTT)
    }

    nonisolated static func formatRTT(_ us: UInt64) -> String {
        let ms = Double(us) / 1000
        return ms < 10 ? String(format: "%.1f ms", ms) : "\(Int(ms.rounded())) ms"
    }

    /// "Direct · LAN · 3.2 ms round trip".
    var summary: String? {
        guard let path = pathText else { return nil }
        return rttText.map { "\(path) · \($0) round trip" } ?? path
    }
}

// MARK: - Settings › Picture

/// The session's path and round trip, and the input lease while it holds input back.
struct ConnectionStatusRows: View {
    let live: DarkoLiveConnection
    let session: DarkoViewerSession

    var body: some View {
        if live.connected {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                LabeledContent("Connection") {
                    VStack(alignment: .trailing, spacing: 2) {
                        Label(live.pathText ?? "—", systemImage: live.isRelayed ? "network" : "point.3.connected.trianglepath.dotted")
                        if let rtt = live.rttText {
                            Text("Round trip \(rtt)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if session.inputLeasePaused {
                LabeledContent("Input") {
                    Label(session.inputLeasePauseReason ?? "Connection paused", systemImage: "pause.circle.fill")
                        .foregroundStyle(.orange)
                }
            }
        }
    }
}

/// "Enable Zero-VPN Relay" and the signaling Worker's URL (`RelayDefaults`), this Mac's own settings.
struct RelaySettingsRows: View {
    @AppStorage(RelayDefaults.relayEnabledKey) private var relayOn = true
    @State private var urlText = UserDefaults.standard.string(forKey: RelayDefaults.signalingURLOverrideKey) ?? ""
    @State private var problem: String?

    var body: some View {
        Toggle("Enable Zero-VPN Relay", isOn: $relayOn)
            .help("Reach your saved Macs from anywhere through an internet relay when no direct address answers.")
        HStack {
            TextField("Signaling Server URL", text: $urlText,
                      prompt: Text(RelayDefaults.signalingURL?.absoluteString ?? "wss://darko-signaling.example.workers.dev"))
                .onSubmit(save)
            Button("Save", action: save)
        }
        .disabled(!relayOn)
        Text(problem ?? status)
            .font(.caption)
            .foregroundStyle(problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
            .fixedSize(horizontal: false, vertical: true)
    }

    private var status: String {
        guard relayOn else { return "Saved Macs are reached on your network or Tailscale only." }
        guard let base = RelayDefaults.signalingBaseURL() else {
            return "Enter the URL of your Darko signaling Worker to use the relay."
        }
        return "Saved Macs are tried directly first, then through \(base.host ?? base.absoluteString)."
    }

    private func save() {
        guard RelayDefaults.setSignalingURLOverride(urlText) else {
            problem = "Use a wss:// or https:// address, like wss://darko-signaling.example.workers.dev."
            return
        }
        problem = nil
        urlText = UserDefaults.standard.string(forKey: RelayDefaults.signalingURLOverrideKey) ?? ""
    }
}
