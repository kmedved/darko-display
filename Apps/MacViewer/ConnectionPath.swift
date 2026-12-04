// Darko Viewer: the Zero-VPN path (transport blueprint §3.4), Direct Wireless (M3 blueprint §4.4, phase C) and how
// the session's path reads. A saved Mac's Connect races its direct addresses — and, for a Mac reached over Direct
// Wireless before or when the user asked to search nearby, a peer-to-peer Wi-Fi (AWDL) link between the LAN and
// Tailscale steps — against an ICE session pre-warmed over the relay (`HostDirectoryModel.connect`,
// `ConnectionPathSelector`). When the relay or a link wins, its path is held here until the Viewer's dial asks for
// its controller (`ViewerExtension.makeController(for:)` → `ViewerController(path:)`). A direct winner is dialed as
// the Viewer's own `ViewerController(host:)`. A Mac-to-Mac cable is a Thunderbolt Bridge, so it is already LAN: the
// Mac Viewer has no USB step.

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

/// A path that won a saved Mac's race (the relay's ICE session, or a Direct Wireless link), waiting for its dial, and
/// the one under the live session.
@MainActor
final class ViewerPathDial {
    /// A held path nobody dialed within this long is closed (a relay's `bye` revokes its TURN credentials).
    static let pendingLifetime: Duration = .seconds(30)

    /// What a held or live dial runs over.
    enum Path {
        /// The relay's ICE session: its path carries the session, and its teardown sends `bye`.
        case relay(ICESession)
        /// A Direct Wireless link, dialed as `NWPacketTransport.dial(candidate)` when its controller is made (the
        /// controller owns that transport and cancels it). `standby`: the relay session that had already connected
        /// when the link was found (`ConnectionPathSelector.Outcome.link`). A Bonjour listing proves nothing until the
        /// pinned QUIC handshake over it completes, so the relay stays warm until then (`sessionReady`, then `bye`),
        /// and carries the Viewer's redial if the link fails (`sessionEnded`).
        case link(LinkCandidate, standby: ICESession?)
    }

    private struct Held {
        /// Canonical.
        var fingerprint: String
        var record: HostRecordV1
        /// The address the dial is made with (`ViewerAppControls.connect` needs one; the path ignores it).
        var address: HostAddress
        var path: Path
    }

    /// The Viewer's nearby links (Direct Wireless only here): `refuse` after a failed link, `rememberP2P` once one
    /// reached the Host.
    let links: DirectLinks
    private var pending: (id: Int, held: Held)?
    private var nextID = 0
    /// The path under the live controller (closed or failed over when the session ends).
    private var live: Held?
    /// This Viewer's identity (the dials' `ViewerDialTarget.identity`), which signs relay hellos.
    private var identity: SecIdentity?
    private var signer: (any RelaySigning)?
    private var signerFailed = false
    /// The relay pre-warm in flight for the Viewer's own redial after a lost session (`sessionEnded`). Cancelled (its
    /// ICE attempt ends, `bye`) once something supersedes it: another pre-warm, a path held or taken, a dial to
    /// another Mac or address, a Connect, a session that reached its Host, or a deliberate end.
    private var prewarmTask: Task<Void, Never>?
    /// The saved Mac (canonical key) and address `prewarmTask` warms the relay for.
    private var prewarmTarget: (fingerprint: String, address: HostAddress)?

    init(links: DirectLinks) {
        self.links = links
    }

    /// The live session came through the relay.
    var isRelayDial: Bool {
        if case .relay = live?.path { return true }
        return false
    }

    /// The live session runs over a Direct Wireless link.
    var isLinkDial: Bool {
        if case .link = live?.path { return true }
        return false
    }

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
        hold(.relay(session), record: record, address: address)
    }

    /// A Direct Wireless link won the race for `record` (with the relay that had already connected, if any, as its
    /// standby): held for the dial `HostDirectoryModel` makes next, at `address`.
    func hold(link candidate: LinkCandidate, standby: ICESession?, record: HostRecordV1, address: HostAddress) {
        hold(.link(candidate, standby: standby), record: record, address: address)
    }

    private func hold(_ path: Path, record: HostRecordV1, address: HostAddress) {
        cancelPrewarm() // a pre-warm finishing later would replace (and close) this path
        discardPending()
        nextID += 1
        let id = nextID
        pending = (id, Held(fingerprint: HostRecordV1.canonicalFingerprint(record.fp), record: record,
                            address: address, path: path))
        let lifetime: Duration = switch path {
        case .relay: ConnectionPathSelector.maxPrewarmAge
        case .link: Self.pendingLifetime
        }
        Task { [weak self] in
            try? await Task.sleep(for: lifetime)
            guard let self, self.pending?.id == id else { return }
            self.discardPending()
        }
    }

    /// The dial for a held path (same key, same address): its controller over the ICE path or the link. Nil
    /// otherwise: the Viewer dials directly.
    func takeController(for target: ViewerDialTarget) -> ViewerController? {
        let fingerprint = HostRecordV1.canonicalFingerprint(target.fingerprint)
        guard let held = pending?.held, held.address.host == target.host, held.address.port == target.port,
              fingerprint == held.fingerprint else {
            // The Viewer dials directly. Its own redial to the Mac and address a pre-warm is for keeps it (the
            // redial comes a second after the loss, before the relay is ready; the next one takes it); any other
            // dial supersedes it.
            if let warming = prewarmTarget, warming.fingerprint != fingerprint || warming.address.host != target.host
                || warming.address.port != target.port {
                cancelPrewarm()
            }
            return nil
        }
        pending = nil
        cancelPrewarm() // this dial has its path
        endLive() // a session this dial supersedes: its relay (and a link's standby) send `bye`
        let path: any PacketTransport
        switch held.path {
        case .relay(let session):
            guard let transport = Self.livePath(of: session) else { return nil }
            path = transport
            live = held
        case .link(let candidate, let standby):
            // The QUIC handshake's pin on the record's key is the identity check; the controller owns the path.
            path = NWPacketTransport.dial(candidate)
            live = Held(fingerprint: held.fingerprint, record: held.record, address: held.address,
                        path: .link(candidate, standby: standby.flatMap { Self.livePath(of: $0) == nil ? nil : $0 }))
        }
        return ViewerController(path: path, fingerprint: target.fingerprint, identity: target.identity,
                                cursorMetadata: target.cursorMetadata, videoDecoders: target.videoDecoders,
                                deviceName: target.deviceName)
    }

    /// The live session reached the Host (its HELLO: the pinned handshake passed). A link's standby relay is no
    /// longer needed (`bye`, as `Selection.discardStandbyRelay()`); a session that ran over peer-to-peer Wi-Fi makes
    /// the Host a remembered Direct Wireless Host, so its next Connect includes that step.
    func sessionReady(pathKind: PacketPathInfo.Kind) {
        cancelPrewarm() // the session is up: no redial for a pre-warm to carry
        guard let current = live, case .link(let candidate, let standby) = current.path else { return }
        standby?.close()
        live?.path = .link(candidate, standby: nil)
        if pathKind == .peerToPeer { links.rememberP2P(fp: current.record.fp) }
    }

    /// The dial's controller stopped. A relay session is closed (`bye`). If the session was lost (`failed`) rather
    /// than ended: a link is refused for a while (`DirectLinks.refuse`, so the redial doesn't loop on it) and its
    /// standby relay, when still connected, is held for the Viewer's own redial (as `Selection.standbyController`:
    /// no signaling again); otherwise a new relay path is pre-warmed for that redial, held as a Connect's would be.
    func sessionEnded(failed: Bool, deviceName: String) {
        // Ended on purpose: no redial is coming for a pre-warm to carry. (A lost direct redial, with no `live` path,
        // keeps the one in flight for the redial after it.)
        if !failed { cancelPrewarm() }
        guard let ended = live else { return }
        live = nil
        switch ended.path {
        case .relay(let session):
            session.close()
        case .link(let candidate, let standby):
            if failed {
                links.refuse(candidate)
                if let standby, Self.livePath(of: standby) != nil {
                    hold(standby, record: ended.record, address: ended.address)
                    return
                }
            } else {
                standby?.close()
            }
        }
        guard failed, let config = configuration(for: ended.record, deviceName: deviceName),
              let prewarm = ConnectionPathSelector.viewerRacers(hostFingerprint: ended.record.fp, deviceName: deviceName,
                                                                relay: config).prewarmRelay else { return }
        let record = ended.record, address = ended.address
        cancelPrewarm()
        prewarmTarget = (ended.fingerprint, address)
        prewarmTask = Task { [weak self] in
            // Cancelling this task cancels the ICE attempt (`ICESession.connect`, which sends `bye`): nil then.
            guard let session = await prewarm() else { return }
            // Superseded meanwhile, or nobody left to hold it: `bye`.
            guard let self, !Task.isCancelled else { return session.close() }
            self.prewarmTask = nil
            self.prewarmTarget = nil
            self.hold(session, record: record, address: address)
        }
    }

    /// Ends the relay pre-warm in flight, if any (its ICE attempt is cancelled, with `bye`; a session it already
    /// connected is closed rather than held).
    func cancelPrewarm() {
        prewarmTask?.cancel()
        prewarmTask = nil
        prewarmTarget = nil
    }

    /// A relay session's packet path while it still carries packets and hasn't aged past the Host's attach window;
    /// nil (and the session closed, `bye`) once it has ended or gone stale.
    private static func livePath(of session: ICESession) -> (any PacketTransport)? {
        guard let path = session.transport, !path.isCancelled else {
            session.close()
            return nil
        }
        if let connectedAt = session.connectedAt,
           ContinuousClock.now - connectedAt > ConnectionPathSelector.maxPrewarmAge {
            session.close()
            return nil
        }
        return path
    }

    private func endLive() {
        guard let ended = live else { return }
        live = nil
        Self.close(ended.path)
    }

    private func discardPending() {
        guard let held = pending?.held else { return }
        pending = nil
        Self.close(held.path)
    }

    /// Ends what a path holds open: the relay session, or a link's standby (a link that was never dialed holds
    /// nothing else).
    private static func close(_ path: Path) {
        switch path {
        case .relay(let session): session.close()
        case .link(_, let standby): standby?.close()
        }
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
