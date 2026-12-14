// Darko Viewer: the fidelity mode (UI blueprint §11) in Settings › Picture and the View menu, and what the session
// says about it.

import AppKit
import DarkoCore
import DarkoViewerEngine
import SwiftUI

/// Settings › Picture: the mode, what it does, and (while connected) how the picture is now.
struct FidelityPicker: View {
    @Bindable var settings: DarkoViewerSettings

    var body: some View {
        Picker("Fidelity", selection: $settings.fidelityMode) {
            ForEach(FidelityMode.allCases, id: \.self) { mode in
                Text(mode.title).tag(mode)
            }
        }
        Text(settings.fidelityMode.explanation)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        if let status = FidelityStatus(session: settings.session) {
            LabeledContent("Picture now") {
                VStack(alignment: .trailing, spacing: 2) {
                    StatusBadge(text: status.text, tone: status.tone)
                    if let hint = status.hint {
                        Text(hint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                }
            }
        }
    }
}

extension FidelityMode {
    /// What the mode does, for Settings.
    var explanation: String {
        switch self {
        case .hybridAuto:
            "Lossless while the screen is still, video for motion: Glass Act’s own picture."
        case .strictLossless:
            "Every pixel exactly as the Mac draws it: no video, nothing lossy first. Motion uses more bandwidth."
        case .compressed:
            "Data Saver for metered or slow networks (a phone hotspot, a train’s Wi-Fi): video and tiles kept to a "
                + "lower rate and a smaller picture, motion smoother than sharp."
        }
    }
}

/// How the picture is now, from the session: the Host's `FIDELITY_STATE`, or on a stock Glass Act Host the
/// best-effort fallback. Nil while not connected. Pure over the session's readings.
struct FidelityStatus: Equatable {
    var text: String
    var tone: StatusBadge.Tone
    var hint: String?

    @MainActor
    init?(session: DarkoViewerSession) {
        guard session.isAttached, session.hostCapsKnown else { return nil }
        guard session.hostSupportsDarko else {
            let reconnect = session.needsReconnectForStockFallback
                ? "Reconnect to apply \(session.fidelityMode.title): this Mac runs Glass Act Host." : nil
            if session.fidelityMode == .strictLossless {
                self.init(text: StockHostFallbackPolicy.bestEffortLosslessBadge, tone: .caution, hint: reconnect)
            } else {
                self.init(text: "Glass Act Host: its own picture", tone: .neutral, hint: reconnect)
            }
            return
        }
        guard let state = session.fidelityState else {
            self.init(text: "Settling…", tone: .neutral)
            return
        }
        let size = "\(state.captureWidth)×\(state.captureHeight)"
        if state.mode != session.fidelityMode {
            self.init(text: "Switching to \(session.fidelityMode.title)…", tone: .neutral)
        } else if state.exact {
            self.init(text: "Exact", tone: .exact, hint: "Every pixel as captured · \(size)")
        } else if state.status == .notNow {
            self.init(text: "Not applied yet", tone: .neutral, hint: "The host applies it when it can")
        } else if state.status == .partial {
            self.init(text: "Returning to full size…", tone: .neutral, hint: size)
        } else if state.rungHalved {
            self.init(text: "Half size", tone: .caution, hint: "The network is slow · \(size)")
        } else if state.videoActive {
            self.init(text: "Video for motion", tone: .neutral, hint: size)
        } else {
            self.init(text: "Settling to exact…", tone: .neutral, hint: size)
        }
    }

    init(text: String, tone: StatusBadge.Tone, hint: String? = nil) {
        self.text = text
        self.tone = tone
        self.hint = hint
    }
}

/// A short status in a capsule.
struct StatusBadge: View {
    enum Tone { case exact, neutral, caution }

    let text: String
    let tone: Tone

    var body: some View {
        Label(text, systemImage: symbol)
            .font(.callout)
            .foregroundStyle(color)
    }

    private var symbol: String {
        switch tone {
        case .exact: "checkmark.seal.fill"
        case .neutral: "circle.dotted"
        case .caution: "exclamationmark.triangle.fill"
        }
    }

    private var color: Color {
        switch tone {
        case .exact: .green
        case .neutral: .secondary
        case .caution: .orange
        }
    }
}

// MARK: - View menu

extension DarkoViewMenu {
    /// View › Picture Fidelity: the three modes, switched live.
    func fidelityItems() -> [NSMenuItem] {
        var items: [NSMenuItem] = [.sectionHeader(title: "Picture Fidelity")]
        for mode in FidelityMode.allCases {
            let item = NSMenuItem(title: mode.title, action: #selector(chooseFidelity(_:)), keyEquivalent: "")
            item.target = self
            item.tag = Int(mode.rawValue)
            item.toolTip = mode.explanation
            items.append(item)
        }
        return items
    }

    @objc func chooseFidelity(_ sender: NSMenuItem) {
        guard let raw = UInt8(exactly: sender.tag), let mode = FidelityMode(rawValue: raw) else { return }
        settings.fidelityMode = mode
    }

    func validateFidelity(_ item: NSMenuItem) {
        item.state = item.tag == Int(settings.fidelityMode.rawValue) ? .on : .off
    }
}
