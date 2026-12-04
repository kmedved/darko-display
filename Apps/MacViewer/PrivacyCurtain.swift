// Darko Viewer: the Privacy Curtain (M3 blueprint §4.4). While connected to a Darko Host that offers it
// (`DarkoFeatures.privacyCurtain`), View › Curtain the Mac's Screen darkens the Mac's own screens: opaque black
// windows above everything but the lock screen, left out of the capture, so this Viewer keeps seeing the picture. The
// Host answers every `CURTAIN_SET` with `CURTAIN_STATE` (`onCurtainState`), and reports `active` only once the capture
// exclusion holds. A saved Mac's "Curtain Screen While Connected" (`HostRecordV1.curtainOnConnect`) asks for it right
// after each session's `EXT_HELLO`. A choice made during a session carries over to the Viewer's own redials of that
// Mac (the Host keeps the curtain up through a short grace when the session drops); a new Connect starts from the
// saved Mac's setting, and a curtain taken back at the Mac is never raised again by a redial.

import AppKit
import DarkoCore
import DarkoSync
import DarkoViewerEngine
import Observation
import SwiftUI

@MainActor
@Observable
final class PrivacyCurtainControl {
    let session: DarkoViewerSession
    /// What this run of dials last asked for (nil: nothing yet, so the saved Mac's setting applies).
    private(set) var wanted: Bool?
    /// The `seq` of a `CURTAIN_SET` the Host hasn't answered yet.
    private(set) var pendingSeq: UInt16?
    @ObservationIgnored private var seq: UInt16 = 0
    /// Which Mac the run of dials is for (canonical fingerprint; nil for a trust-on-first-use dial).
    @ObservationIgnored private var hostFingerprint: String?
    /// This dial's `EXT_HELLO` was already answered.
    @ObservationIgnored private var appliedThisDial = false
    @ObservationIgnored var onLog: ((String) -> Void)?

    init(session: DarkoViewerSession) {
        self.session = session
    }

    /// The Host offers the curtain on this connection (both `EXT_HELLO`s carry the bit).
    var isOffered: Bool { session.activeFeatures.contains(.privacyCurtain) }

    /// Up on the Mac now (as the Host last said), or the answer to what was just asked is still on its way.
    var isOn: Bool {
        if pendingSeq != nil, let wanted { return wanted }
        return session.curtainState?.active ?? false
    }

    // MARK: The dial

    /// A dial began (`sessionWillStart`). One to another Mac than the last starts from that Mac's saved setting.
    func dialWillStart(fingerprint: String?) {
        appliedThisDial = false
        pendingSeq = nil
        let fp = fingerprint.flatMap { $0.isEmpty ? nil : HostRecordV1.canonicalFingerprint($0) }
        if fp == nil || fp != hostFingerprint {
            hostFingerprint = fp
            wanted = nil
        }
    }

    /// The dial's controller stopped. A session the user ended (not a lost one, which the Viewer redials) ends the
    /// run: the next Connect starts from the saved setting.
    func dialEnded(failed: Bool) {
        pendingSeq = nil
        guard !failed else { return }
        hostFingerprint = nil
        wanted = nil
    }

    /// The Host's `EXT_HELLO` arrived: once a dial, ask for the curtain when this run wants it (a choice made on an
    /// earlier dial of it, else the saved Mac's `curtainOnConnect`). Nothing is sent to leave it off.
    func extHelloArrived(curtainOnConnect: Bool) {
        guard isOffered, !appliedThisDial else { return }
        appliedThisDial = true
        guard wanted ?? curtainOnConnect else { return }
        send(enabled: true)
    }

    // MARK: Asking

    /// View › Curtain the Mac's Screen, Settings › Picture.
    func toggle() {
        set(!isOn)
    }

    func set(_ enabled: Bool) {
        guard isOffered else { return }
        send(enabled: enabled)
    }

    private func send(enabled: Bool) {
        seq = seq == .max ? 1 : seq + 1 // 0 is the Host's unsolicited state
        guard session.sendCurtainSet(DarkoCurtainSet(seq: seq, enabled: enabled)) else { return }
        wanted = enabled
        pendingSeq = seq
        onLog?("darko: privacy curtain \(enabled ? "on" : "off") asked (seq \(seq))")
    }

    /// Every `CURTAIN_STATE` (`DarkoViewerSession.onCurtainState`; the session also keeps it as `curtainState`).
    func stateArrived(_ state: DarkoCurtainState) {
        if let pending = pendingSeq, state.seq == pending { pendingSeq = nil }
        // Someone unlocked at the Mac: it stays theirs, and no redial of this run raises the curtain again.
        if state.status == .takenBack { wanted = false }
        onLog?("darko: privacy curtain \(state.active ? "up" : "down"): \(state.status) seq \(state.seq) "
            + "epoch \(state.epoch) screens \(state.screens) flags 0x\(String(state.flags.rawValue, radix: 16))")
    }

    // MARK: What it says

    /// The menu's and Settings' status line (nil: nothing to say).
    var statusText: String? {
        guard isOffered else { return nil }
        if pendingSeq != nil, let wanted {
            return wanted ? "Curtaining the Mac’s screen…" : "Lifting the curtain…"
        }
        return session.curtainState.flatMap(Self.describe)
    }

    /// One `CURTAIN_STATE` in words (nil: off, nothing to say).
    nonisolated static func describe(_ state: DarkoCurtainState) -> String? {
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

// MARK: - View menu

extension DarkoViewMenu {
    /// View › Privacy: Curtain the Mac's Screen (enabled while the Host offers it) and its status line.
    func curtainItems() -> [NSMenuItem] {
        let toggle = NSMenuItem(title: "Curtain the Mac’s Screen", action: #selector(toggleCurtain(_:)), keyEquivalent: "")
        toggle.target = self
        toggle.toolTip = "Darken the Mac’s own screens while you work on it from here. The picture here stays as it is."
        let status = NSMenuItem(title: "", action: #selector(curtainStatus(_:)), keyEquivalent: "")
        status.target = self
        status.image = NSImage(systemSymbolName: "eye.slash", accessibilityDescription: nil)
        return [.sectionHeader(title: "Privacy"), toggle, status]
    }

    @objc func toggleCurtain(_ sender: NSMenuItem) {
        curtain.toggle()
    }

    @objc func curtainStatus(_ sender: NSMenuItem) {}

    func validateCurtain(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleCurtain(_:)):
            item.state = curtain.isOn ? .on : .off
            return curtain.isOffered
        default: // the status line
            let text = curtain.statusText
            item.isHidden = text == nil
            item.title = text ?? ""
            return false
        }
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
