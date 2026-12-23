// Darko Viewer: what the Privacy Curtain (`PrivacyCurtainControl`) says in the View menu, and its rows in Settings ›
// Picture.

import DarkoCore
import DarkoViewerEngine
import SwiftUI

extension PrivacyCurtainControl {
    /// The menu's and Settings' status line (nil: nothing to say).
    var statusText: String? {
        guard isOffered else { return nil }
        if let asked { return asked ? "Curtaining the Mac’s screen…" : "Lifting the curtain…" }
        return state.flatMap(Self.describe)
    }

    /// One `CURTAIN_STATE` in words (nil: off, nothing to say).
    static func describe(_ state: DarkoCurtainState) -> String? {
        let text: String? = switch state.status {
        case .off: nil
        case .active, .virtualDisplay:
            state.screens == 1 ? "The Mac’s screen is curtained" : "The Mac’s \(state.screens) screens are curtained"
        case .locked: "Curtained under the Mac’s lock screen"
        case .noPermission: "The Mac needs Screen Recording permission to curtain its screen"
        case .unsupported: "The Mac can’t curtain this picture"
        case .takenBack: "Someone at the Mac took it back"
        case .disabledOnHost: "The Mac doesn’t allow the Privacy Curtain"
        case .notAllowed: "This device may not curtain the Mac"
        case .liftPending: "The curtain lifts soon"
        }
        guard let text else { return nil }
        return state.flags.contains(.dryRun) ? "\(text) (test run: nothing shown)" : text
    }
}

// MARK: - Settings › Picture

/// The Privacy Curtain while connected to a Host that offers it: the switch and what the Host last said.
struct PrivacyCurtainRows: View {
    let curtain: PrivacyCurtainControl

    var body: some View {
        if curtain.isOffered {
            Toggle("Curtain the Mac’s Screen", isOn: Binding(get: { curtain.isOn }, set: { curtain.set($0) }))
                .help("Darken the Mac’s own screens while you work on it from here. Each saved Mac can also do this "
                    + "every time you connect (Your Macs, its context menu).")
            if let status = curtain.statusText {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
