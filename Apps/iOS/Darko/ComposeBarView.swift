// darko-display (MIT). Compose & Send: a line of this device's own text, typed on the Mac when it is sent. An ordinary
// text field, so any keyboard's dictation works in it (Afterword's, iOS's), beside Apple's on-device one behind the
// mic button (`OnDeviceDictationEngine`). An empty Send presses Return. The draft and its history are
// `ComposeTextState`'s: in memory only.
import DarkoCore
import DuoDerived
import SwiftUI

struct ComposeBar: View {
    let presentation: SessionPresentationModel
    @FocusState private var focused: Bool

    private var model: SessionModel { presentation.model }

    var body: some View {
        @Bindable var model = presentation.model
        let blocked = model.composeDisabled
        VStack(spacing: 6) {
            if let notice = Self.notice(blocked: blocked, failure: model.compose.failure,
                                        dictation: model.dictation.problem) {
                Label(notice, systemImage: "exclamationmark.bubble")
                    .font(.footnote.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .glassEffect(.regular, in: .capsule)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("darko.compose.notice")
            }
            HStack(spacing: 2) {
                mic(blocked: blocked)
                TextField("Type on the Mac", text: $model.compose.draft)
                    .focused($focused)
                    .submitLabel(.send)
                    .onSubmit(send)
                    .frame(minHeight: KeyLook.minTouch)
                    .accessibilityIdentifier("darko.compose.field")
                    // The field's own height is its text's: the rest of the 44 pt is its target too.
                    .background { Color.clear.contentShape(.rect).onTapGesture { focused = true } }
                    .darkoProbe("darko.compose.field")
                if !model.compose.history.isEmpty { history(blocked: blocked) }
                Button(model.compose.draft.isEmpty ? "Press Return" : "Send",
                       systemImage: model.compose.draft.isEmpty ? "return" : "arrow.up.circle.fill", action: send)
                    .disabled(blocked != nil)
                    .composeTarget("send")
                Button("Close", systemImage: "xmark") { presentation.setComposing(false) }
                    .composeTarget("close")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.plain)
            .font(.title3)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .glassEffect(.regular, in: .capsule)
        }
        .frame(maxWidth: 640)
        .onAppear { focused = true }
        .onDisappear { model.dictation.cancel() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("darko.compose")
    }

    private func send() {
        model.sendComposed()
        // The keyboard stays up for the next one (Return puts it away by itself).
        focused = true
    }

    private func mic(blocked: ComposeTextState.DisabledReason?) -> some View {
        let state = model.dictation.state
        return Button { model.dictation.toggle() } label: {
            if state == .preparing {
                ProgressView()
            } else {
                Label(state == .listening ? "Stop Dictating" : "Dictate on This Device",
                      systemImage: state == .listening ? "stop.circle.fill" : "mic")
                    .foregroundStyle(state == .listening ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
            }
        }
        .disabled(blocked != nil && state == .idle)
        .composeTarget("mic")
    }

    /// "Type last dictation again": the last few texts, each typed on the Mac again as it is chosen.
    private func history(blocked: ComposeTextState.DisabledReason?) -> some View {
        Menu {
            Section("Type Last Dictation Again") {
                ForEach(model.compose.history, id: \.self) { text in
                    Button(text.count > 60 ? text.prefix(60) + "…" : text) { model.sendComposed(text) }
                }
            }
        } label: {
            Label("Type Last Dictation Again", systemImage: "clock.arrow.circlepath")
        }
        .disabled(blocked != nil)
        .composeTarget("history")
    }

    /// Why nothing goes now, else why the last text (or dictation) didn't work.
    static func notice(blocked: ComposeTextState.DisabledReason?, failure: DarkoHumanTextStatus?,
                       dictation: String?) -> String? {
        switch blocked {
        case .unsupported?: return "This Mac doesn’t take composed text. Update Darko Host on it."
        case .locked?: return "The Mac is locked."
        case .secureField?: return "A password field is active on the Mac. Type into it with the keyboard instead."
        case .leasePaused?: return "Waiting for the Mac…"
        case .tooLong?: return "Too long to send at once: shorten it a little."
        case nil: break
        }
        switch failure {
        case .locked?: return "Not typed: the Mac locked."
        case .secureField?: return "Not typed: a password field was active on the Mac."
        case .notAllowed?: return "This device may only watch this Mac."
        case .noAccessibility?: return "Not typed: allow Darko Host to control the Mac in System Settings there."
        case .late?: return "Not typed: the connection paused. Send it again."
        case .notOffered?, .invalidText?, .failed?: return "The Mac couldn’t type that."
        case .ok?, nil: return dictation
        }
    }
}

private extension View {
    /// A 44 pt target with its probe.
    func composeTarget(_ name: String) -> some View {
        frame(minWidth: KeyLook.minTouch, minHeight: KeyLook.minTouch)
            .contentShape(.rect)
            .accessibilityIdentifier("darko.compose.\(name)")
            .darkoProbe("darko.compose.\(name)")
    }
}
