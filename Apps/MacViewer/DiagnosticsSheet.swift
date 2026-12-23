// Darko Viewer: "Copy Diagnostics (for AI)…" (Help menu, Settings › Picture). A window shows exactly the text that
// would be copied: the allowlisted `RedactedDiagnostics`, read from the session and the saved Macs without changing
// either.

import AppKit
import DarkoCore
import DarkoRelay
import DarkoSync
import DarkoViewerEngine
import GlassActTransport
import SwiftUI

extension DarkoViewerExtension {
    /// The diagnostics now.
    func redactedDiagnostics() -> RedactedDiagnostics {
        let session = diagnosticsSession()
        let directory = self.directory.diagnostics
        let key = (try? QUICIdentity.existingForApp(directory: AppPaths.dataDirectory, name: "viewer-identity"))?
            .flatMap { try? QUICIdentity.fingerprint(of: $0.identity) }
        return RedactedDiagnostics(app: .macViewer, build: BuildInfo.fleetStamp,
                                   localKey: key.map(QUICIdentity.keyString), session: session, directory: directory,
                                   hints: directory.hints + session.hints)
    }

    func diagnosticsSession() -> RedactedDiagnostics.Session {
        settings.session.diagnostics(controller: live.controller) { Self.routeClass($0, host: live.host) }
    }

    /// The path as a class: relayed, peer-to-peer Wi-Fi, USB, an internet ICE pair, or a direct address's kind.
    static func routeClass(_ path: PacketPathInfo, host: String?) -> RedactedDiagnostics.RouteClass {
        if path.route == .relayed { return .relay }
        switch path.kind {
        case .peerToPeer: return .awdl
        case .usb: return .usb
        case .ice: return .direct
        case .udp: return (host.map(HostAddress.Kind.inferred(forHost:)) ?? .lan) == .lan ? .lan : .tailscale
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
