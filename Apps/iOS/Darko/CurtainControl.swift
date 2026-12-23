// darko-display (MIT). The session's Privacy Curtain switch: darkens the Mac's own screens while this device keeps
// seeing them. Shown when the Host offers `.privacyCurtain` on this connection; its `CURTAIN_STATE` says what it did.
//
// iOS 27.2: a menu inside an interactive glass effect crashes; the session's capsule is plain `.regular` glass.
import DarkoCore
import SwiftUI

struct CurtainControl: View {
    let model: SessionModel

    private var state: DarkoCurtainState? { model.curtainState }

    var body: some View {
        Menu {
            Toggle(isOn: Binding(get: { model.curtainIsOn }, set: { model.setCurtain($0) })) {
                Label("Curtain the Mac’s Screen", systemImage: "eye.slash")
            }
            .disabled(!Self.canRaise(state))
            Section {
                Text(Self.statusLine(state, wanted: model.curtainIsOn))
                if let state, let detail = Self.detail(state) { Text(detail) }
            }
        } label: {
            Label("Privacy Curtain", systemImage: state?.active == true ? "eye.slash.fill" : "eye.slash")
        }
        .accessibilityIdentifier("darko.curtain")
        .accessibilityValue(Self.statusLine(state, wanted: model.curtainIsOn))
    }

    /// Whether asking for it can do anything now (not taken back for the session, nor refused for this connection).
    static func canRaise(_ state: DarkoCurtainState?) -> Bool {
        switch state?.status {
        case .takenBack?, .disabledOnHost?, .notAllowed?: false
        default: true
        }
    }

    /// The curtain as the Mac reported it.
    static func statusLine(_ state: DarkoCurtainState?, wanted: Bool) -> String {
        guard let state else { return wanted ? "Asking the Mac…" : "Off" }
        switch state.status {
        case .off: return wanted ? "Asking the Mac…" : "Off"
        case .active:
            return state.screens > 1 ? "Up on \(state.screens) screens" : "Up"
        case .noPermission: return "The Mac needs Screen Recording for Darko Host first"
        case .locked: return "Up, under the Mac’s lock screen"
        case .unsupported: return "Not available with this sharing"
        case .virtualDisplay: return "Up, over the virtual display"
        case .takenBack: return "Taken back at the Mac for this session"
        case .disabledOnHost: return "Turned off in Darko Host on the Mac"
        case .notAllowed: return "Not allowed for this connection"
        case .liftPending: return "Lifting soon"
        }
    }

    /// What the curtain does to someone at the Mac.
    static func detail(_ state: DarkoCurtainState) -> String? {
        guard state.active else { return nil }
        if state.flags.contains(.locksOnLocalInput) { return "A key or a click at the Mac locks it." }
        if state.flags.contains(.locksOnLift) { return "The Mac locks before the curtain lifts." }
        return nil
    }
}
