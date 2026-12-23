// darko-display (MIT). "Copy Diagnostics (for AI)…" on iPhone and iPad: the allowlisted `RedactedDiagnostics` text,
// read from the session and the saved Macs without changing either, shown exactly as it would be copied. From the
// session's Connection info and from Settings; neither shows over the app lock.
import DarkoCore
import DarkoSync
import DarkoViewerEngine
import GlassActTransport
import SwiftUI
import UIKit

/// The diagnostics in a sheet of its own (the session's Connection info).
struct DiagnosticsSheet: View {
    let model: SessionModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            DiagnosticsView(model: model)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
        }
    }
}

/// The text, what it leaves out, and Copy to Clipboard (pushed from Settings, or inside `DiagnosticsSheet`).
struct DiagnosticsView: View {
    let model: SessionModel
    @State private var text = ""
    @State private var copied = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(text)
                    .font(.footnote.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
                    .accessibilityIdentifier("darko.diagnosticsText")
                Text("Only what you see above is copied: counts, states, timings, the app version and a shortened key. "
                     + "No addresses, Mac names, full keys, passwords, clipboard contents or logs.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button(copied ? "Copied" : "Copy to Clipboard", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    UIPasteboard.general.string = text
                    copied = true
                }
                .buttonStyle(.borderedProminent)
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("darko.copyDiagnostics")
            }
            .padding()
        }
        .navigationTitle("Diagnostics for AI")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Refresh", systemImage: "arrow.clockwise") { refresh() }
            }
        }
        .onAppear(perform: refresh)
    }

    private func refresh() {
        text = Self.diagnostics(model).formattedText()
        copied = false
    }

    /// The diagnostics now. Reads only.
    static func diagnostics(_ model: SessionModel) -> RedactedDiagnostics {
        let session = model.darko.diagnostics(controller: model.phase == .inSession ? model.controller : nil) {
            routeClass(model.route, path: $0)
        }
        let directory = model.directory.diagnostics
        let info = Bundle.main.infoDictionary ?? [:]
        let build = RedactedDiagnostics.sanitizedBuild(version: info["CFBundleShortVersionString"] as? String,
                                                       build: info["CFBundleVersion"] as? String, commit: nil)
        return RedactedDiagnostics(app: .iOSViewer, build: build,
                                   localKey: model.viewerFingerprint.isEmpty ? nil
                                       : QUICIdentity.keyString(model.viewerFingerprint),
                                   session: session, directory: directory, hints: directory.hints + session.hints)
    }

    /// How this session reaches its Mac, as a class: the dial's route, with a relayed packet path counted as the relay
    /// and an internet ICE pair through the relay's signaling as direct.
    static func routeClass(_ route: SessionModel.Route?, path: PacketPathInfo) -> RedactedDiagnostics.RouteClass {
        if path.route == .relayed { return .relay }
        switch route {
        case .relay?: return path.kind == .ice ? .direct : .relay
        case .link(.usb)?: return .usb
        case .link(.peerToPeer)?: return .awdl
        case .link?: return .direct
        case .direct(let kind)?: return kind == .lan ? .lan : .tailscale
        case nil: return .direct
        }
    }
}
