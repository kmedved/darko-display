// Darko Viewer: the Mac's sound in Settings › Picture, and the View menu's darko-display items. On and its source are
// asked of the Host (`AUDIO_SET`); mute is local only, so unmuting is instant.

import AppKit
import DarkoCore
import DarkoViewerEngine
import SwiftUI

/// Settings › Picture: the sound's rows.
struct AudioSettingsRows: View {
    @Bindable var settings: DarkoViewerSettings

    var body: some View {
        Toggle("Play the Mac’s audio", isOn: $settings.audioEnabled)
        Toggle("Keep This Mac Quiet", isOn: $settings.keepMacQuiet)
            .disabled(!settings.session.canKeepMacQuiet)
        if let line = settings.session.quietStatusText { Text(line).foregroundStyle(.secondary) }
        Picker("Audio from", selection: $settings.audioSource) {
            ForEach(AudioRequestSource.allCases, id: \.self) { source in
                Text(source.title).tag(source)
            }
        }
        .disabled(!settings.audioEnabled)
        .help(settings.audioSource.explanation)
        Toggle("Mute audio on this Mac", isOn: $settings.audioMuted)
            .disabled(!settings.audioEnabled)
        if let status = AudioStatus(session: settings.session) {
            LabeledContent("Audio now") {
                Text(status.text)
                    .foregroundStyle(status.isProblem ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .multilineTextAlignment(.trailing)
            }
        }
    }
}

extension AudioRequestSource {
    var title: String {
        switch self {
        case .followSharedContent: "Follow Shared Content"
        case .wholeMac: "Whole Mac"
        }
    }

    var explanation: String {
        switch self {
        case .followSharedContent:
            "A shared window’s app (all its windows), or the whole Mac while sharing a display."
        case .wholeMac:
            "Everything the Mac plays, whatever is shared."
        }
    }
}

/// What the sound is doing now, from the Host's `AUDIO_STATE`. Nil while not connected or with the sound off here.
struct AudioStatus: Equatable {
    var text: String
    var isProblem = false

    @MainActor
    init?(session: DarkoViewerSession) {
        guard session.isAttached, session.hostCapsKnown else { return nil }
        guard session.hostSupportsDarko else {
            self.init(text: "This host runs Glass Act Host, which sends no audio")
            return
        }
        guard session.audioEnabled else { return nil }
        guard let state = session.audioState else {
            self.init(text: "Waiting for the host…")
            return
        }
        let what = state.source == .app ? "\(state.label) (all its windows)" : state.label
        switch state.status {
        case .capturing:
            self.init(text: session.audioMuted ? "Muted here · \(what)" : "Playing · \(what)")
        case .starting:
            self.init(text: what.isEmpty ? "Starting…" : "Starting · \(what)")
        case .off:
            self.init(text: state.problem.isEmpty ? "Off on the host" : state.problem, isProblem: !state.problem.isEmpty)
        case .failed:
            self.init(text: state.problem.isEmpty ? "The host couldn’t capture audio" : state.problem, isProblem: true)
        case .locked:
            self.init(text: state.problem.isEmpty ? "The host’s screen is locked" : state.problem, isProblem: true)
        }
    }

    init(text: String, isProblem: Bool = false) {
        self.text = text
        self.isProblem = isProblem
    }
}

// MARK: - View menu

extension DarkoViewerExtension {
    /// Built once, at launch (the View menu's end); each item brings itself up to date as the menu opens.
    func viewMenuItems() -> [NSMenuItem] {
        let settings = settings, live = live, screens = screens, curtain = curtain
        let session = settings.session
        let audioFrom = NSMenuItem(title: "Audio From", action: nil, keyEquivalent: "")
        audioFrom.submenu = NSMenu(title: "Audio From")
        audioFrom.submenu?.items = AudioRequestSource.allCases.map { source in
            ActionMenuItem(source.title, toolTip: source.explanation) {
                settings.audioSource = source
            } refresh: { item in
                item.isOn = settings.audioSource == source
                return settings.audioEnabled
            }
        }
        func step(_ title: String, key: Int, forward: Bool) -> NSMenuItem {
            ActionMenuItem(title, key: String(Character(UnicodeScalar(key)!)),
                           modifiers: [.control, .option, .command]) {
                screens.step(forward: forward)
            } refresh: { _ in
                screens.canPick && screens.neighbor(forward: forward) != nil
            }
        }
        return [
            .separator(),
            .sectionHeader(title: "Picture Fidelity"),
        ] + FidelityMode.allCases.map { mode in
            ActionMenuItem(mode.title, toolTip: mode.explanation) {
                settings.fidelityMode = mode
            } refresh: { item in
                item.isOn = settings.fidelityMode == mode
                return true
            }
        } + [
            .separator(),
            .sectionHeader(title: "Audio"),
            ActionMenuItem("Play Audio") {
                settings.audioEnabled.toggle()
            } refresh: { item in
                item.isOn = settings.audioEnabled
                return true
            },
            ActionMenuItem("Keep This Mac Quiet") {
                settings.keepMacQuiet.toggle()
            } refresh: { item in
                item.isOn = settings.keepMacQuiet
                return session.canKeepMacQuiet
            },
            ActionMenuItem("", refresh: { item in
                item.title = session.quietStatusText ?? ""
                item.isHidden = session.quietStatusText == nil
                return false
            }),
            ActionMenuItem("Mute Audio") {
                settings.audioMuted.toggle()
            } refresh: { item in
                item.isOn = settings.audioMuted
                return settings.audioEnabled
            },
            audioFrom,

            // Status lines, hidden while there is nothing to say.
            .separator(),
            .sectionHeader(title: "Connection"),
            ActionMenuItem("Not Connected", refresh: { item in
                item.title = live.pathText ?? "Not Connected"
                item.subtitle = live.rttText.map { "Round trip \($0)" }
                item.image = NSImage(systemSymbolName: live.pathSymbol, accessibilityDescription: nil)
                return false
            }),
            ActionMenuItem("Connection Paused", symbol: "pause.circle",
                           subtitle: "Input is held back until the Mac catches up", refresh: { item in
                item.isHidden = !session.inputLeasePaused
                item.title = session.inputLeasePauseReason ?? "Connection Paused"
                return false
            }),
            ActionMenuItem("Auto-Unlock", symbol: "lock", refresh: { [weak self] item in
                item.subtitle = self?.autoUnlock?.notice
                item.isHidden = item.subtitle == nil
                return false
            }),

            .separator(),
            .sectionHeader(title: "Privacy"),
            ActionMenuItem("Curtain the Mac’s Screen", toolTip: "Darken the Mac’s own screens while you work on it "
                + "from here. The picture here stays as it is.") {
                curtain.set(!curtain.isOn)
            } refresh: { item in
                item.isOn = curtain.isOn
                return curtain.isOffered
            },
            ActionMenuItem("", symbol: "eye.slash", refresh: { item in
                item.title = curtain.statusText ?? ""
                item.isHidden = curtain.statusText == nil
                return false
            }),

            .separator(),
            .sectionHeader(title: "Screens"),
            ActionMenuItem("All Screens…") { screens.open() } refresh: { _ in screens.canPick },
            step("Next Screen", key: NSRightArrowFunctionKey, forward: true),
            step("Previous Screen", key: NSLeftArrowFunctionKey, forward: false),
        ]
    }
}
