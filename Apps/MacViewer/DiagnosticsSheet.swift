// Darko Viewer: "Copy Diagnostics (for AI)…" (Help menu, Settings › Picture). A window shows exactly the text that
// would be copied: the allowlisted `RedactedDiagnostics` (no address, host name, full key, token, clipboard or log
// line), read from the session and the saved Macs without changing either. Copy to Clipboard copies that text only.

import AppKit
import DarkoCore
import DarkoRelay
import DarkoSync
import DarkoViewerEngine
import GlassActTransport
import SwiftUI

extension DarkoViewerExtension {
    /// The diagnostics now. Reads only.
    func redactedDiagnostics() -> RedactedDiagnostics {
        let session = diagnosticsSession()
        let directory = self.directory.diagnostics
        var hints = directory.hints
        if session.connected {
            if session.routeClass == .relay { hints.append(.relayedPath) }
            if (session.rttMs ?? 0) > 100 { hints.append(.slowLink) }
            if (session.inputLease?.totalDropped ?? 0) > 0 { hints.append(.inputLeaseDrops) }
        }
        let key = (try? QUICIdentity.existingForApp(directory: AppPaths.dataDirectory, name: "viewer-identity"))?
            .flatMap { try? QUICIdentity.fingerprint(of: $0.identity) }
        return RedactedDiagnostics(app: .macViewer, build: ViewerFleetFiles.buildStamp,
                                   localKey: key.map(QUICIdentity.keyString), session: session, directory: directory,
                                   hints: hints)
    }

    /// The session's path class, picture, timing and input lease, as diagnostics.
    func diagnosticsSession() -> RedactedDiagnostics.Session {
        let darko = settings.session
        let counters = darko.inputLeaseCounters
        let lease = RedactedDiagnostics.InputLease(
            droppedAwaitingFirstLease: counters.droppedAwaitingFirstLease,
            droppedLeaseExpired: counters.droppedLeaseExpired,
            droppedGenerationChanged: counters.droppedGenerationChanged,
            droppedDetached: counters.droppedDetached, droppedByAppGate: counters.droppedByAppGate,
            leasesDroppedWaiting: counters.leasesDroppedWaiting,
            lastRecoveryMs: darko.inputLeaseRecovery?.durationUS.map { Int($0 / 1000) })
        guard live.connected, let controller = live.controller else {
            return RedactedDiagnostics.Session(connected: false, routeClass: .none, inputLease: lease)
        }
        var session = RedactedDiagnostics.Session(
            connected: true, routeClass: Self.routeClass(controller.pathInfo, host: live.host),
            fidelityMode: .init(darko.fidelityMode), rttMs: controller.transportRTTMedianUS.map { Double($0) / 1000 },
            processingMs: controller.glassToGlassMedianMS(), inputLease: lease)
        session.apply(darko.fidelityState)
        if darko.isBestEffortStrictLossless { session.fidelityStatus = .bestEffort }
        return session
    }

    /// The path as a class: relayed, peer-to-peer Wi-Fi, USB, an internet ICE pair, or a direct address's kind.
    static func routeClass(_ path: PacketPathInfo, host: String?) -> RedactedDiagnostics.RouteClass {
        if path.route == .relayed { return .relay }
        switch path.kind {
        case .peerToPeer: return .awdl
        case .usb: return .usb
        case .ice: return .direct
        case .udp: return (host.map(RelayPathLabel.inferredKind(forHost:)) ?? .lan) == .lan ? .lan : .tailscale
        }
    }

    /// Opens (or brings forward) the diagnostics window with the diagnostics as they are now.
    func showDiagnostics() {
        DiagnosticsWindow.shared.show(text: redactedDiagnostics().formattedText()) { [weak self] in
            self?.redactedDiagnostics().formattedText() ?? ""
        }
    }
}

/// The one diagnostics window.
@MainActor
final class DiagnosticsWindow {
    static let shared = DiagnosticsWindow()
    private var window: NSWindow?

    func show(text: String, refresh: @escaping @MainActor () -> String) {
        let view = DiagnosticsView(text: text, refresh: refresh)
        if let window {
            window.contentViewController = NSHostingController(rootView: view)
        } else {
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "Diagnostics for AI"
            window.styleMask = [.titled, .closable, .resizable]
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 620, height: 520))
            window.center()
            self.window = window
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}

/// The text to copy, what it leaves out, and Copy to Clipboard.
struct DiagnosticsView: View {
    @State var text: String
    let refresh: @MainActor () -> String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Paste this into a chat with an AI assistant to get help with Darko.", systemImage: "stethoscope")
                .font(.headline)
            ScrollView {
                Text(text)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
            Text("Only what you see above is copied: counts, states, timings, the app version and a shortened key. "
                + "No addresses, Mac names, full keys, passwords, clipboard contents or logs.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Refresh", systemImage: "arrow.clockwise") {
                    text = refresh()
                    copied = false
                }
                Spacer()
                if copied { Label("Copied", systemImage: "checkmark").foregroundStyle(.secondary) }
                Button("Copy to Clipboard", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    copied = true
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(minWidth: 480, minHeight: 360)
    }
}

/// A menu item that runs a closure.
@MainActor
final class ViewerActionMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(title: String, handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(ViewerActionMenuItem.fire(_:)), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("ViewerActionMenuItem is made in code")
    }

    @objc private func fire(_ sender: Any?) {
        handler()
    }
}
