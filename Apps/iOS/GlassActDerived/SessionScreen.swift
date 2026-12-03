// Adapted from Glass Act Apps/iPad/SessionScreen.swift at v26.12.0 (379f50f). MIT, Copyright (c) 2026 Brian Lopez.
// darko-display changes (UI blueprint §6–§11): the screen's layout moved to `SessionContainer` (one per posture), and
// this file keeps upstream's glass controls capsule, now Source (with the Mac's monitors and Single Window), View, Aa,
// Fidelity and Sound before upstream's Keyboard, Paste to Mac, Connection and Disconnect; the capsule can stand in a
// row (scrolling when it doesn't fit), in a column (the phone sideways) or split in two (the book pose's two pages);
// every target is at least 44 pt and carries a layout-test probe; it stays up (no auto-hide: on the Duo and the
// iPhone it is part of the layout, not over the picture); Actual Size became the canvas's own reset; the Connection
// sheet adds the Source, the fidelity state and the sound; the Single Window picker is a sheet here; the window title
// and the Session menu's actions are unchanged.
import DarkoCore
import DuoDerived
import GlassActCore
import GlassActSession
import SwiftUI
import UIKit

struct SessionControls: View {
    enum Part { case all, picture, session }

    let model: SessionModel
    let presentation: SessionPresentationModel
    var axis: Axis = .horizontal
    var part: Part = .all

    /// A row of 44 pt targets in the glass capsule.
    static let barHeight: CGFloat = 52

    @State private var aaOpen = false

    var body: some View {
        ViewThatFits(in: axis == .horizontal ? .horizontal : .vertical) {
            bar
            ScrollView(axis == .horizontal ? .horizontal : .vertical, showsIndicators: false) { bar }
                .scrollBounceBehavior(.basedOnSize)
                .clipShape(.capsule)
        }
        .glassEffect(.regular.interactive(), in: .capsule)
        .popover(isPresented: Binding(get: { presentation.showingInfo && part != .picture },
                                      set: { presentation.showingInfo = $0 })) {
            ConnectionInfo(model: model)
                .presentationCompactAdaptation(.sheet)
        }
        .sheet(isPresented: Binding(get: { model.windowChoices != nil && part != .picture },
                                    set: { if !$0 { model.cancelWindowPicker() } })) {
            WindowPickerSheet(model: model, windows: model.windowChoices ?? [])
        }
    }

    @ViewBuilder private var bar: some View {
        let layout = axis == .horizontal
            ? AnyLayout(HStackLayout(spacing: 4)) : AnyLayout(VStackLayout(spacing: 4))
        layout {
            if part != .session { pictureControls }
            if part == .all {
                Divider().frame(width: axis == .horizontal ? nil : 24, height: axis == .horizontal ? 24 : nil)
            }
            if part != .picture { sessionControls }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .font(.title3)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityShowsLargeContentViewer()
        .padding(axis == .horizontal ? .horizontal : .vertical, 10)
        .padding(axis == .horizontal ? .vertical : .horizontal, 4)
        .opacity(aaOpen ? 0.98 : 1)
    }

    /// What the Mac shares and how it is shown.
    @ViewBuilder private var pictureControls: some View {
        SourceMenu(model: model).target("source")
        ViewMenu(model: model).target("view")
        AaStepper(model: model, open: $aaOpen).target("aa")
        FidelityMenu(model: model).target("fidelity")
    }

    /// The session's own: sound, typing, the clipboard, the connection.
    @ViewBuilder private var sessionControls: some View {
        AudioControls(model: model).target("audio")
        if presentation.layout == .phonePortrait || presentation.layout == .duoFlatPortrait {
            Button(presentation.deckWanted ? "Hide Trackpad" : "Show Trackpad",
                   systemImage: presentation.deckWanted ? "rectangle.bottomhalf.filled" : "rectangle.bottomhalf.inset.filled") {
                presentation.deckWanted.toggle()
            }
            .target("deck")
        }
        Button(presentation.typing ? "Hide Keyboard" : "Keyboard",
               systemImage: presentation.typing ? "keyboard.chevron.compact.down" : "keyboard") {
            presentation.setTyping(!presentation.typing)
        }
        .target("keyboard")
        PasteToMac { text in model.sendClipboard(text) }
            .frame(width: 44, height: 44)
            .accessibilityLabel("Paste to Mac")
            .accessibilityHint("Copies this device’s clipboard to the Mac, ready for ⌘V.")
            .darkoProbe("darko.control.paste")
        Button("Connection", systemImage: "antenna.radiowaves.left.and.right") {
            presentation.showingInfo.toggle()
        }
        .target("info")
        Button("Disconnect", systemImage: "xmark", role: .destructive) { model.disconnect() }
            .target("disconnect")
    }
}

private extension View {
    /// A 44 pt target with its probe.
    func target(_ name: String) -> some View {
        frame(minWidth: KeyLook.minTouch, minHeight: KeyLook.minTouch)
            .contentShape(.rect)
            .darkoProbe("darko.control.\(name)")
    }
}

/// What the connection is doing.
struct ConnectionInfo: View {
    let model: SessionModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(model.sessionName, systemImage: "desktopcomputer").font(.headline)
            if let line = model.throughput {
                Text(line).monospacedDigit()
            } else {
                Text("Measuring…").foregroundStyle(.secondary)
            }
            if let grid = model.grid {
                Text("\(grid.width) × \(grid.height) pixels · \(SourceMenu.title(model.source))")
                    .foregroundStyle(.secondary)
            }
            if model.source.isWindow, let app = model.sharedWindowApp {
                Text([app, model.sharedWindowTitle ?? ""].filter { !$0.isEmpty }.joined(separator: " — "))
                    .foregroundStyle(.secondary)
            }
            Text("Fidelity: \(model.darko.isBestEffortStrictLossless ? FidelityMenu.bestEffortTitle : model.fidelity.title)"
                 + (model.darko.fidelityState.map { $0.exact ? " · exact" : " · not exact" } ?? ""))
                .foregroundStyle(.secondary)
            Text(AudioControls.statusLine(state: model.darko.audioState, enabled: model.darko.audioEnabled,
                                          connected: model.controller != nil, darkoHost: model.darko.hostSupportsDarko))
                .foregroundStyle(.secondary)
            if let code = model.verificationCode {
                Text("Code \(code)").font(.callout.monospaced()).foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .padding(18)
        .frame(minWidth: 260, alignment: .leading)
        .accessibilityIdentifier("darko.connectionInfo")
    }
}

/// A host notice over the picture (another user's session, a locked Mac).
struct HostNoticeCard: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "person.2.slash")
            .font(.headline)
            .multilineTextAlignment(.center)
            .padding(24)
            .frame(maxWidth: 420)
            .glassEffect(.regular, in: .rect(cornerRadius: 28))
            .allowsHitTesting(false)
    }
}

/// What the Session menu does in the window in front. Its shortcuts work whether or not the controls are showing.
struct SessionActions {
    let showKeyboard: () -> Void
    let actualSize: () -> Void
    let showInfo: () -> Void
}

extension FocusedValues {
    @Entry var sessionActions: SessionActions?
}

/// Paste to Mac: this device's clipboard text, sent to the Mac's clipboard for ⌘V there. A system paste control, so
/// reading the clipboard needs no permission prompt (the person's tap is the permission), drawn to match the glass
/// bar around it.
struct PasteToMac: UIViewRepresentable {
    let send: (String) -> Void

    final class Target: UIView {
        var send: (String) -> Void = { _ in }

        override init(frame: CGRect) {
            super.init(frame: frame)
            pasteConfiguration = UIPasteConfiguration(forAccepting: NSString.self)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not used") }

        override func paste(itemProviders: [NSItemProvider]) {
            guard let provider = itemProviders.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return }
            _ = provider.loadObject(ofClass: NSString.self) { [weak self] object, _ in
                guard let text = object as? String else { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.send(text)
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                    }
                }
            }
        }
    }

    func makeUIView(context: Context) -> Target {
        let target = Target()
        let config = UIPasteControl.Configuration()
        config.displayMode = .iconOnly
        config.cornerStyle = .capsule
        config.baseBackgroundColor = .tintColor
        config.baseForegroundColor = .white
        let control = UIPasteControl(configuration: config)
        control.target = target
        control.translatesAutoresizingMaskIntoConstraints = false
        target.addSubview(control)
        NSLayoutConstraint.activate([
            control.centerXAnchor.constraint(equalTo: target.centerXAnchor),
            control.centerYAnchor.constraint(equalTo: target.centerYAnchor),
            control.widthAnchor.constraint(equalTo: target.widthAnchor),
            control.heightAnchor.constraint(equalTo: target.heightAnchor),
        ])
        target.send = send
        return target
    }

    func updateUIView(_ target: Target, context: Context) { target.send = send }
}
