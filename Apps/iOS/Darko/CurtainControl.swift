// darko-display (MIT). The session's Privacy Curtain switch (M3 blueprint §5): darkens the Mac's own screens while
// this device keeps seeing them (the Host leaves its curtain windows out of the capture, and says `active` only once
// that holds, so the picture here never goes black). Shown when the Host offers `.privacyCurtain` on this connection;
// the Host's `CURTAIN_STATE` says what it did (up, under the Mac's lock screen, taken back by someone at the Mac, …).
//
// iOS 27.2: a menu inside an interactive glass effect crashes; the session's capsule is plain `.regular` glass.
import DarkoCore
import SwiftUI

struct CurtainControl: View {
    let model: SessionModel

    private var state: DarkoCurtainState? { model.curtainState }

    var body: some View {
        Menu {
            Toggle(isOn: Binding(get: { model.curtainWanted }, set: { model.setCurtain($0) })) {
                Label("Curtain the Mac’s Screen", systemImage: "eye.slash")
            }
            .disabled(!Self.canRaise(state))
            Section {
                Text(Self.statusLine(state, wanted: model.curtainWanted))
                if let state, let detail = Self.detail(state) { Text(detail) }
            }
        } label: {
            Label("Privacy Curtain", systemImage: state?.active == true ? "eye.slash.fill" : "eye.slash")
        }
        .accessibilityIdentifier("darko.curtain")
        .accessibilityValue(Self.statusLine(state, wanted: model.curtainWanted))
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

/// Remembers a Privacy Curtain choice across automatic redials of the same Mac (USB move-up, warm-relay failover,
/// network switch). Mirrors Mac Viewer's `PrivacyCurtainControl`:
/// - `dialWillStart(hostKey:)`: keeps `wanted` for the same Mac; resets on another Mac (or empty key).
/// - `recordChoice(_:hostKey:)`: stores a manual raise/lower for the current Mac.
/// - `curtainStateArrived(_:)`: `.takenBack` sets `wanted = false` so a subsequent redial never raises it again.
/// - `shouldRaiseOnConnect(savedDefault:)`: once per dial, uses `wanted ?? savedDefault`.
/// - `sessionEnded(keepChoice:)`: clears on Disconnect / window close; preserves on redial (`keepChoice: true`).
struct CurtainRedialMemory: Sendable, Equatable {
    private(set) var hostKey: String?
    private(set) var wanted: Bool?
    private(set) var handledThisDial = false

    mutating func dialWillStart(hostKey: String?) {
        handledThisDial = false
        let normalized = hostKey.flatMap { $0.isEmpty ? nil : $0 }
        if normalized == nil || normalized != self.hostKey {
            self.hostKey = normalized
            self.wanted = nil
        }
    }

    mutating func noteResolvedHostKey(_ hostKey: String?) {
        guard let key = hostKey, !key.isEmpty else { return }
        if self.hostKey == nil || self.wanted != nil {
            self.hostKey = key
        }
    }

    mutating func recordChoice(_ on: Bool, hostKey: String?) {
        if let key = hostKey, !key.isEmpty { self.hostKey = key }
        wanted = on
    }

    /// Returns `false` when the Mac cleared/refused the curtain (e.g. taken back locally) so UI can sync.
    mutating func curtainStateArrived(_ state: DarkoCurtainState) -> Bool? {
        if state.status == .takenBack {
            wanted = false
            return false
        }
        return nil
    }

    mutating func shouldRaiseOnConnect(savedDefault: Bool) -> Bool {
        guard !handledThisDial else { return false }
        handledThisDial = true
        return wanted ?? savedDefault
    }

    mutating func sessionEnded(keepChoice: Bool) {
        handledThisDial = false
        guard !keepChoice else { return }
        hostKey = nil
        wanted = nil
    }
}
