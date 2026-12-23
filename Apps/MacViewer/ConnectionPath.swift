// Darko Viewer: the path a saved Mac's race won, held until the Viewer's dial asks for its controller, and how the live
// session's path reads. A Mac-to-Mac cable is a Thunderbolt Bridge, so it is already LAN: the Mac Viewer has no USB
// path.

import DarkoDirect
import DarkoRelay
import DarkoSync
import DarkoViewerEngine
import Foundation
import GlassActSession
import GlassActTransport
import Observation
import Security
import SwiftUI

// MARK: - The held path

/// A path a race won, waiting for its dial, and the one under the live session. The Viewer dials an address of its own
/// choosing; a dial of the one a path is held for runs over that path instead.
@MainActor
final class ViewerPathDial {
    typealias Path = ConnectionPathSelector.Winner<ICESession>

    private struct Held {
        /// Canonical.
        var fingerprint: String
        var host: String
        var port: UInt16
        var path: Path
    }

    let links: DirectLinks
    private var pending: (id: Int, held: Held)?
    private var nextID = 0
    /// The path under the live controller, when it is not the address the Viewer dialed.
    private var live: Held?
    private var signer: RelaySigner?
    /// This Viewer's identity: the one `ViewerAppDelegate` loaded, once a dial has carried it (`noteIdentity`), else
    /// loaded as it does. The Host approved its key, so relay hellos are signed with it.
    private(set) lazy var identity: SecIdentity? = try? QUICIdentity.loadForApp(
        directory: AppPaths.dataDirectory, name: "viewer-identity", commonName: "glassact-viewer").identity

    init(links: DirectLinks) {
        self.links = links
    }

    var isHolding: Bool { pending != nil }

    /// The live session came over the relay or a link: it says nothing about the address the Viewer dialed.
    var bypassesAddresses: Bool {
        switch live?.path {
        case .relay?, .link?: true
        default: false
        }
    }

    /// The live session's address, when a redial's race moved it from the one the Viewer dialed.
    var movedTo: HostAddress? {
        if case .direct(let address)? = live?.path { return address }
        return nil
    }

    func noteIdentity(_ identity: SecIdentity?) {
        if let identity { self.identity = identity }
    }

    /// The relay for a saved Mac: nil when it is off (here or for that Mac), no signaling Worker is configured, or
    /// there is no key to sign with.
    func relay(to record: HostRecordV1) -> RelayDialConfiguration? {
        guard RelayDefaults.isRelayEnabled(for: record.relay) else { return nil }
        if signer == nil { signer = identity.flatMap { try? RelaySigner(identity: $0) } }
        return signer.flatMap {
            RelayDialConfiguration(record: record, signer: $0, deviceName: ViewerSession.computerName)
        }
    }

    /// `path` won the race to the Mac with `fingerprint`: held for the Viewer's dial of `host:port`, which comes next.
    /// Nobody dialing it, it is closed: a relay while its Host still keeps it, anything else after 30 s.
    func hold(_ path: Path, fingerprint: String, host: String, port: UInt16) {
        discardPending()
        nextID += 1
        let id = nextID
        pending = (id, Held(fingerprint: HostRecordV1.canonicalFingerprint(fingerprint), host: host, port: port,
                            path: path))
        let lifetime: Duration = if case .relay = path { ConnectionPathSelector.maxPrewarmAge } else { .seconds(30) }
        Task { [weak self] in
            try? await Task.sleep(for: lifetime)
            guard let self, self.pending?.id == id else { return }
            self.discardPending()
        }
    }

    /// The controller over the held path, for the dial it is held for. Nil: the Viewer dials `target` itself.
    func takeController(for target: ViewerDialTarget) -> ViewerController? {
        guard let held = pending?.held, held.host == target.host, held.port == target.port,
              held.fingerprint == HostRecordV1.canonicalFingerprint(target.fingerprint) else { return nil }
        pending = nil
        // The pin on the record's key is the identity check on every path; the controller owns the path.
        func controller(over path: any PacketTransport) -> ViewerController {
            ViewerController(path: path, fingerprint: target.fingerprint, identity: target.identity,
                             cursorMetadata: target.cursorMetadata, videoDecoders: target.videoDecoders,
                             deviceName: target.deviceName)
        }
        let made: ViewerController
        switch held.path {
        case .direct(let address):
            made = ViewerController(host: address.host, port: address.port, fingerprint: target.fingerprint,
                                    identity: target.identity, cursorMetadata: target.cursorMetadata,
                                    videoDecoders: target.videoDecoders, deviceName: target.deviceName)
        case .link(let candidate, _):
            made = controller(over: NWPacketTransport.dial(candidate))
        case .relay(let session):
            guard let path = session.usablePath() else { return nil }
            made = controller(over: path)
        case .unanswered:
            return nil
        }
        live = held
        return made
    }

    /// The live session reached the Host (its HELLO: the pinned handshake passed). A link's standby relay is no
    /// longer needed (`bye`), and a session that ran over peer-to-peer Wi-Fi makes the Host a remembered Direct
    /// Wireless Host, whose Connects look for it there.
    func sessionReady(pathKind: PacketPathInfo.Kind) {
        guard let current = live, case .link(let candidate, let standby) = current.path else { return }
        standby?.close()
        live?.path = .link(candidate, standby: nil)
        if pathKind == .peerToPeer { links.rememberP2P(fp: current.fingerprint) }
    }

    /// The dial's controller stopped: a relay session ends (`bye`). A link that failed, rather than ended, is refused
    /// for a while, so the redial doesn't loop on it, and the relay still warm beside it is returned for the redial's
    /// race.
    func sessionEnded(failed: Bool) -> ICESession? {
        let ended = live?.path
        live = nil
        guard failed, case .link(let candidate, let standby)? = ended else {
            ended?.discard()
            return nil
        }
        links.refuse(candidate)
        return standby
    }

    func discardPending() {
        pending?.held.path.discard()
        pending = nil
    }
}

// MARK: - The live session's path

/// The session now, for the path badge and the round trip (View menu, Settings › Picture).
@MainActor
@Observable
final class DarkoLiveConnection {
    @ObservationIgnored private(set) weak var controller: ViewerController?
    /// The session's address (over the relay or a link: the saved one its dial was made with).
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

    /// "Direct · LAN", "Direct · Tailscale", "Direct · P2P Wi-Fi", "Internet · P2P", "Internet · Relayed (UDP)", …
    var pathText: String? {
        guard let controller else { return nil }
        return RelayPathLabel.text(for: controller.pathInfo, directHost: host)
    }

    /// The path is relayed through TURN.
    var isRelayed: Bool { controller?.pathInfo.route == .relayed }

    /// The path's symbol: relayed, peer-to-peer Wi-Fi (Direct Wireless), or any other.
    var pathSymbol: String {
        if isRelayed { return "network" }
        return controller?.pathInfo.kind == .peerToPeer ? "antenna.radiowaves.left.and.right"
            : "point.3.connected.trianglepath.dotted"
    }

    /// QUIC's smoothed round trip, e.g. "3.2 ms" (nil until the first ACK).
    var rttText: String? {
        controller?.transportRTTMedianUS.map(Self.formatRTT)
    }

    nonisolated static func formatRTT(_ us: UInt64) -> String {
        let ms = Double(us) / 1000
        return ms < 10 ? String(format: "%.1f ms", ms) : "\(Int(ms.rounded())) ms"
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
                        Label(live.pathText ?? "—", systemImage: live.pathSymbol)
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
