// darko-display (MIT). Fidelity (UI blueprint §11, engine blueprint §4): Hybrid (Auto), Strict Lossless or Compressed,
// sent as FIDELITY_SET to a darko Host (which answers FIDELITY_STATE, exact or not). A stock Glass Act Host can't be
// told: the session falls back (`StockHostFallbackPolicy`), so Strict Lossless there reads "Lossless (best effort)",
// and a switch that needs other decoders offers to reconnect.
import DarkoCore
import DarkoViewerEngine
import SwiftUI

struct FidelityMenu: View {
    let model: SessionModel

    private var darko: DarkoViewerSession { model.darko }

    var body: some View {
        Menu {
            Picker("Fidelity", selection: Binding(get: { darko.fidelityMode }, set: { model.setFidelity($0) })) {
                ForEach(FidelityMode.allCases, id: \.self) { mode in
                    Label(mode.title, systemImage: Self.symbol(mode)).tag(mode)
                }
            }
            .pickerStyle(.inline)
            Section {
                if darko.fidelityMode == .compressed { Text(Self.dataSaverNote) }
                Text(statusLine)
                if darko.needsReconnectForStockFallback {
                    Button("Reconnect to Apply", systemImage: "arrow.clockwise") { model.reconnectNow() }
                }
            }
        } label: {
            Label("Fidelity: \(label)", systemImage: Self.symbol(darko.fidelityMode))
                .overlay(alignment: .topTrailing) { badge }
        }
        .accessibilityIdentifier("darko.fidelityMenu")
        .accessibilityValue(statusLine)
    }

    /// The mode's name, with the stock-host caveat.
    private var label: String {
        darko.isBestEffortStrictLossless ? Self.bestEffortTitle : darko.fidelityMode.title
    }

    static let bestEffortTitle = "Lossless (best effort)"

    /// What Compressed is for: the Data Saver preset.
    static let dataSaverNote = "Data Saver: fewer bytes for metered or slow networks, motion smoother than sharp"

    /// Exact or not, as the Host last reported it.
    private var statusLine: String {
        if darko.isBestEffortStrictLossless { return StockHostFallbackPolicy.bestEffortLosslessBadge }
        guard model.controller != nil else { return "Applies when connected" }
        guard let state = darko.fidelityState else {
            return darko.hostSupportsDarko ? "Waiting for the Mac…" : "This Mac runs Glass Act Host"
        }
        switch state.status {
        case .notNow: return "The Mac can’t apply it right now"
        case .partial: return state.exact ? "Exact (partly applied)" : "Not exact (partly applied)"
        case .applied: return state.exact ? "Exact: every pixel matches the Mac" : "Not exact right now"
        }
    }

    @ViewBuilder private var badge: some View {
        if let state = darko.fidelityState, model.controller != nil {
            Circle()
                .fill(state.exact ? Color.green : Color.orange)
                .frame(width: 8, height: 8)
                .offset(x: 4, y: -4)
                .accessibilityHidden(true)
        } else if darko.isBestEffortStrictLossless {
            Circle().fill(Color.yellow).frame(width: 8, height: 8).offset(x: 4, y: -4).accessibilityHidden(true)
        }
    }

    static func symbol(_ mode: FidelityMode) -> String {
        switch mode {
        case .hybridAuto: "sparkles.tv"
        case .strictLossless: "checkmark.seal"
        case .compressed: "gauge.with.dots.needle.33percent"
        }
    }
}
