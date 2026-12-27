// darko-display (MIT). The Mac's sound: Audio On/Off is negotiated (AUDIO_SET: the Mac starts or stops capturing), Mute
// is this device's own and instant (the stream keeps coming), and AUDIO_STATE says what the Mac is doing.
import DarkoCore
import DarkoViewerEngine
import SwiftUI

struct AudioControls: View {
    let model: SessionModel

    private var darko: DarkoViewerSession { model.darko }

    var body: some View {
        Menu {
            Toggle(isOn: Binding(get: { darko.audioEnabled }, set: { model.setAudioEnabled($0) })) {
                Label("Sound from Mac", systemImage: "speaker.wave.2")
            }
            Toggle(isOn: Binding(get: { darko.keepMacQuiet }, set: { model.setKeepMacQuiet($0) })) {
                Label("Keep This Mac Quiet", systemImage: "speaker.slash")
            }
            .disabled(!darko.canKeepMacQuiet)
            Toggle(isOn: Binding(get: { darko.audioMuted }, set: { model.setAudioMuted($0) })) {
                Label("Mute on This Device", systemImage: "speaker.slash")
            }
            // (muted by itself while this device's microphone is open)
            .disabled(!darko.audioEnabled || !model.microphoneUsers.isEmpty)
            Picker("Sound Source", selection: Binding(get: { darko.audioSource }, set: { model.setAudioSource($0) })) {
                Text("Follow Shared Content").tag(AudioRequestSource.followSharedContent)
                Text("Whole Mac").tag(AudioRequestSource.wholeMac)
            }
            .pickerStyle(.inline)
            .disabled(!darko.audioEnabled)
            Section {
                Text(Self.statusLine(state: darko.audioState, enabled: darko.audioEnabled,
                                     connected: model.controller != nil, darkoHost: darko.hostSupportsDarko))
                if let line = darko.quietStatusText { Text(line) }
                if let line = Self.appLine(model: model) { Text(line) }
            }
        } label: {
            Label("Sound", systemImage: symbol)
                .overlay(alignment: .topTrailing) { badge }
        }
        .accessibilityIdentifier("darko.audioMenu")
    }

    private var symbol: String {
        guard darko.audioEnabled else { return "speaker.slash.circle" }
        if darko.audioMuted { return "speaker.slash" }
        return "speaker.wave.2"
    }

    @ViewBuilder private var badge: some View {
        if let state = darko.audioState, darko.audioEnabled, model.controller != nil {
            Circle()
                .fill(Self.color(state.status))
                .frame(width: 8, height: 8)
                .offset(x: 4, y: -4)
                .accessibilityHidden(true)
        }
    }

    static func color(_ status: AudioCaptureStatus) -> Color {
        switch status {
        case .capturing: .green
        case .starting: .yellow
        case .off: .gray
        case .failed, .locked: .orange
        }
    }

    /// What the Mac says it is doing with the sound.
    static func statusLine(state: DarkoAudioState?, enabled: Bool, connected: Bool, darkoHost: Bool) -> String {
        guard enabled else { return "Sound is off" }
        guard connected else { return "Sound plays when connected" }
        guard darkoHost else { return "This Mac’s host doesn’t send sound" }
        guard let state else { return "Waiting for the Mac…" }
        switch state.status {
        case .off: return "The Mac isn’t sending sound"
        case .starting: return "Starting…"
        case .capturing: return state.label.isEmpty ? "Playing the Mac’s sound" : "Playing: \(state.label)"
        case .locked: return "The Mac is locked"
        case .failed: return state.problem.isEmpty ? "The Mac couldn’t capture sound" : state.problem
        }
    }

    /// Single Window: an app's sound is all of its windows' (ScreenCaptureKit captures per app).
    static func appLine(model: SessionModel) -> String? {
        guard model.source.isWindow, model.darko.audioSource == .followSharedContent else { return nil }
        let app = model.darko.audioState.flatMap { $0.source == .app && !$0.label.isEmpty ? $0.label : nil }
            ?? model.sharedWindowApp
        return app.map { "App audio: \($0) (all windows)" }
    }
}
