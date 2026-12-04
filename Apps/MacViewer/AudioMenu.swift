// Darko Viewer: the Mac's sound (UI blueprint §11) in Settings › Picture and the View menu. On and its source are
// asked of the Host (`AUDIO_SET`); mute is local only, so unmuting is instant. The View menu's darko-display items
// live here too: the connection's path, round trip and pauses, and All Screens with Next / Previous Screen.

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

/// The View menu's darko-display items (fidelity, sound, the connection, the Privacy Curtain, All Screens): the
/// target of their actions, which sets their checkmarks and status lines as the menu opens.
@MainActor
final class DarkoViewMenu: NSObject, NSMenuItemValidation {
    let settings: DarkoViewerSettings
    let live: DarkoLiveConnection
    let screens: AllScreensPanel
    let curtain: PrivacyCurtainControl
    /// What Auto-Unlock has to say for the session in progress (nil: nothing).
    let autoUnlockNotice: () -> String?

    init(settings: DarkoViewerSettings, live: DarkoLiveConnection, screens: AllScreensPanel,
         curtain: PrivacyCurtainControl, autoUnlockNotice: @escaping () -> String?) {
        self.settings = settings
        self.live = live
        self.screens = screens
        self.curtain = curtain
        self.autoUnlockNotice = autoUnlockNotice
        super.init()
    }

    /// Built once, at launch (the View menu's end).
    func items() -> [NSMenuItem] {
        [NSMenuItem.separator()] + fidelityItems() + [NSMenuItem.separator()] + audioItems()
            + [NSMenuItem.separator()] + connectionItems() + [NSMenuItem.separator()] + curtainItems()
            + [NSMenuItem.separator()] + screenItems()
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

    // MARK: Connection

    /// Status lines, refreshed as the menu opens (`validateMenuItem`): the path and round trip, the input lease while
    /// it holds input back, and Auto-Unlock's notice. Hidden while there is nothing to say.
    private func connectionItems() -> [NSMenuItem] {
        let path = NSMenuItem(title: "Not Connected", action: #selector(connectionStatus(_:)), keyEquivalent: "")
        path.target = self
        path.image = NSImage(systemSymbolName: "point.3.connected.trianglepath.dotted", accessibilityDescription: nil)
        let lease = NSMenuItem(title: "Connection Paused", action: #selector(inputLeaseStatus(_:)), keyEquivalent: "")
        lease.target = self
        lease.image = NSImage(systemSymbolName: "pause.circle", accessibilityDescription: nil)
        let unlock = NSMenuItem(title: "Auto-Unlock", action: #selector(autoUnlockStatus(_:)), keyEquivalent: "")
        unlock.target = self
        unlock.image = NSImage(systemSymbolName: "lock", accessibilityDescription: nil)
        return [.sectionHeader(title: "Connection"), path, lease, unlock]
    }

    @objc private func connectionStatus(_ sender: NSMenuItem) {}
    @objc private func inputLeaseStatus(_ sender: NSMenuItem) {}
    @objc private func autoUnlockStatus(_ sender: NSMenuItem) {}

    // MARK: Screens

    private func screenItems() -> [NSMenuItem] {
        let all = NSMenuItem(title: "All Screens…", action: #selector(showAllScreens(_:)), keyEquivalent: "")
        all.target = self
        let next = NSMenuItem(title: "Next Screen", action: #selector(nextScreen(_:)),
                              keyEquivalent: String(Character(UnicodeScalar(NSRightArrowFunctionKey)!)))
        next.keyEquivalentModifierMask = [.control, .option, .command]
        next.target = self
        let previous = NSMenuItem(title: "Previous Screen", action: #selector(previousScreen(_:)),
                                  keyEquivalent: String(Character(UnicodeScalar(NSLeftArrowFunctionKey)!)))
        previous.keyEquivalentModifierMask = [.control, .option, .command]
        previous.target = self
        return [.sectionHeader(title: "Screens"), all, next, previous]
    }

    @objc private func showAllScreens(_ sender: NSMenuItem) {
        screens.open()
    }

    @objc private func nextScreen(_ sender: NSMenuItem) {
        screens.step(forward: true)
    }

    @objc private func previousScreen(_ sender: NSMenuItem) {
        screens.step(forward: false)
    }

    // MARK: Actions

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
        case #selector(connectionStatus(_:)):
            item.title = live.pathText ?? "Not Connected"
            item.subtitle = live.rttText.map { "Round trip \($0)" }
            item.image = NSImage(systemSymbolName: live.pathSymbol, accessibilityDescription: nil)
            return false
        case #selector(inputLeaseStatus(_:)):
            let session = settings.session
            item.isHidden = !session.inputLeasePaused
            item.title = session.inputLeasePauseReason ?? "Connection Paused"
            item.subtitle = "Input is held back until the Mac catches up"
            return false
        case #selector(autoUnlockStatus(_:)):
            let notice = autoUnlockNotice()
            item.isHidden = notice == nil
            item.title = "Auto-Unlock"
            item.subtitle = notice
            return false
        case #selector(toggleCurtain(_:)), #selector(curtainStatus(_:)):
            return validateCurtain(item)
        case #selector(showAllScreens(_:)):
            return screens.canPick
        case #selector(nextScreen(_:)):
            return screens.canPick && screens.neighbor(forward: true) != nil
        case #selector(previousScreen(_:)):
            return screens.canPick && screens.neighbor(forward: false) != nil
        default:
            return true
        }
    }
}
