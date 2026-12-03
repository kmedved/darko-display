// Darko Viewer: the Mac's sound (UI blueprint §11) in Settings › Picture and the View menu. On and its source are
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

/// The View menu's darko-display items (fidelity, sound): the target of their actions, which sets their checkmarks
/// as the menu opens.
@MainActor
final class DarkoViewMenu: NSObject, NSMenuItemValidation {
    let settings: DarkoViewerSettings

    init(settings: DarkoViewerSettings) {
        self.settings = settings
        super.init()
    }

    /// Built once, at launch (the View menu's end).
    func items() -> [NSMenuItem] {
        [NSMenuItem.separator()] + fidelityItems() + [NSMenuItem.separator()] + audioItems()
    }

    private func audioItems() -> [NSMenuItem] {
        let play = NSMenuItem(title: "Play Audio", action: #selector(toggleAudio(_:)), keyEquivalent: "")
        play.target = self
        let mute = NSMenuItem(title: "Mute Audio", action: #selector(toggleMute(_:)), keyEquivalent: "")
        mute.target = self
        let sources = NSMenu(title: "Audio From")
        for source in AudioRequestSource.allCases {
            let item = NSMenuItem(title: source.title, action: #selector(chooseAudioSource(_:)), keyEquivalent: "")
            item.target = self
            item.tag = Int(source.rawValue)
            item.toolTip = source.explanation
            sources.addItem(item)
        }
        let from = NSMenuItem(title: "Audio From", action: nil, keyEquivalent: "")
        from.submenu = sources
        return [.sectionHeader(title: "Audio"), play, mute, from]
    }

    @objc private func toggleAudio(_ sender: NSMenuItem) {
        settings.audioEnabled.toggle()
    }

    @objc private func toggleMute(_ sender: NSMenuItem) {
        settings.audioMuted.toggle()
    }

    @objc private func chooseAudioSource(_ sender: NSMenuItem) {
        guard let raw = UInt8(exactly: sender.tag), let source = AudioRequestSource(rawValue: raw) else { return }
        settings.audioSource = source
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(chooseFidelity(_:)):
            validateFidelity(item)
            return true
        case #selector(toggleAudio(_:)):
            item.state = settings.audioEnabled ? .on : .off
            return true
        case #selector(toggleMute(_:)):
            item.state = settings.audioMuted ? .on : .off
            return settings.audioEnabled
        case #selector(chooseAudioSource(_:)):
            item.state = item.tag == Int(settings.audioSource.rawValue) ? .on : .off
            return settings.audioEnabled
        default:
            return true
        }
    }
}
