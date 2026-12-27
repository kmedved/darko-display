// Adapted from Glass Act Apps/iPad/SessionScreen.swift at v26.12.0 (379f50f). MIT, Copyright (c) 2026 Brian Lopez.
// darko-display changes: each posture's layout is `SessionContainer`'s, and this file keeps the glass controls capsule
// (a row, a column, or split in two for the book pose), the Connection popover and Paste to Mac.
import DarkoCore
import DarkoSync
import DuoDerived
import GlassActCore
import GlassActSession
import SwiftUI
import UIKit

struct SessionControls: View {
    enum Part { case all, picture, session }

    let model: SessionModel
    let presentation: SessionPresentationModel
    @Binding var dropPicker: FileDropPicker?
    var axis: Axis = .horizontal
    var part: Part = .all
    /// The capsule floats over the picture: Hide Controls (before Keyboard and Disconnect) puts it away.
    var onHide: (() -> Void)? = nil

    /// A row of 44 pt targets in the glass capsule.
    static let barHeight: CGFloat = 52

    @State private var aaOpen = false
    @Environment(\.appLocked) private var appLocked

    var body: some View {
        let ends = stack(spacing: 0)
        ends {
            ViewThatFits(in: axis == .horizontal ? .horizontal : .vertical) {
                bar
                // What doesn't fit scrolls, its indicator showing (and flashed as it appears): never cut off unseen.
                ScrollView(axis == .horizontal ? .horizontal : .vertical) { bar }
                    .scrollIndicators(.visible)
                    .scrollIndicatorsFlash(onAppear: true)
                    .scrollBounceBehavior(.basedOnSize)
                    // Aa's ruler open under the finger: its drag is the ruler's, not the bar's, and the ruler (wider
                    // than its button) shows whole across the bar; what has scrolled off stays hidden.
                    .scrollDisabled(aaOpen)
                    .scrollClipDisabled(aaOpen)
                    .clipShape(ScrollingBarClip(axis: axis, rulerOpen: aaOpen))
            }
            // Always in reach, whatever the width: the keyboard and the way out.
            if part != .picture { pinned }
        }
        // Not `.interactive()`: on iOS 27.2 the interactive glass's touch-down animation races the menus inside it
        // (Source, View, Fidelity, Sound) as they open; SwiftUI updates the menu mid-presentation and UIKit aborts the
        // app ("UICollectionView dataSource is not set"). Each control keeps its own highlight.
        .glassEffect(.regular, in: .capsule)
        // Never over the app lock (`RootRouter` clears it as the lock comes up).
        .popover(isPresented: Binding(get: { presentation.showingInfo && part != .picture && !appLocked },
                                      set: { if !appLocked { presentation.showingInfo = $0 } })) {
            ConnectionInfo(model: model)
                .presentationCompactAdaptation(.sheet)
        }
        // The Single Window picker is `RootRouter`'s: it must show before this screen exists.
    }

    /// A row or a column, along the capsule.
    private func stack(spacing: CGFloat) -> AnyLayout {
        axis == .horizontal ? AnyLayout(HStackLayout(spacing: spacing)) : AnyLayout(VStackLayout(spacing: spacing))
    }

    @ViewBuilder private var bar: some View {
        let controls = stack(spacing: 4)
        controls {
            if part != .session { pictureControls }
            if part == .all {
                Divider().frame(width: axis == .horizontal ? nil : 24, height: axis == .horizontal ? 24 : nil)
            }
            if part != .picture { sessionControls }
        }
        .controlBarStyle()
        .padding(axis == .horizontal ? .horizontal : .vertical, 10)
        .padding(axis == .horizontal ? .vertical : .horizontal, 4)
        .opacity(aaOpen ? 0.98 : 1)
    }

    /// Keyboard and Disconnect, outside the part that scrolls.
    @ViewBuilder private var pinned: some View {
        let controls = stack(spacing: 4)
        controls {
            if let onHide {
                Button("Hide Controls", systemImage: "chevron.up", action: onHide)
                    .target("hideControls")
                    .accessibilityIdentifier("darko.hideControls")
            }
            Button(presentation.typing ? "Hide Keyboard" : "Keyboard",
                   systemImage: presentation.typing ? "keyboard.chevron.compact.down" : "keyboard") {
                presentation.setTyping(!presentation.typing)
            }
            .target("keyboard")
            Button("Disconnect", systemImage: "xmark", role: .destructive) { model.disconnect() }
                .target("disconnect")
        }
        .controlBarStyle()
        .padding(axis == .horizontal ? .trailing : .bottom, 10)
        .padding(axis == .horizontal ? .vertical : .horizontal, 4)
    }

    /// What the Mac shares and how it is shown.
    @ViewBuilder private var pictureControls: some View {
        SourceMenu(model: model).target("source")
        ViewMenu(model: model).target("view")
        zoom
        AaStepper(model: model, open: $aaOpen).target("aa")
        FidelityMenu(model: model).target("fidelity")
        if model.darko.activeFeatures.contains(.menuBar) || model.menus.hasMenus {
            MacMenusControl(source: model.menus).target("menus")
        }
    }

    /// The fitted picture at 2×, or whole again: beside the picture's pinch, for a hand that can't.
    private var zoom: some View {
        Button { presentation.toggleZoom() } label: {
            Text(presentation.zoomed ? "Fit" : "2×").font(.callout.weight(.semibold))
        }
        .disabled(!presentation.canZoom)
        .accessibilityLabel(presentation.zoomed ? "Fit the Picture" : "Zoom to 2×")
        .accessibilityIdentifier("darko.zoomToggle")
        .target("zoom")
    }

    /// The session's own: sound, typing, the clipboard, the connection.
    @ViewBuilder private var sessionControls: some View {
        AudioControls(model: model).target("audio")
        if model.curtainAvailable || model.curtainState != nil {
            CurtainControl(model: model).target("curtain")
        }
        if presentation.layout == .phonePortrait || presentation.layout == .duoFlatPortrait {
            Button(presentation.deckWanted ? "Hide Trackpad" : "Show Trackpad",
                   systemImage: presentation.deckWanted ? "rectangle.bottomhalf.filled" : "rectangle.bottomhalf.inset.filled") {
                presentation.deckWanted.toggle()
            }
            .target("deck")
        }
        if presentation.offersCompose {
            Button("Compose", systemImage: presentation.composing ? "text.bubble.fill" : "text.bubble") {
                presentation.setComposing(!presentation.composing)
            }
            .accessibilityIdentifier("darko.composeButton")
            .target("compose")
        }
        // (With the deck out, its own mic is held for this.)
        if model.offers(.remoteMic), !presentation.showsDeck {
            RemoteMicButton(model: model).target("macMic")
        }
        PasteToMac { text in model.sendClipboard(text) }
            .frame(width: 44, height: 44)
            .accessibilityLabel("Paste to Mac")
            .accessibilityHint("Copies this device’s clipboard to the Mac, ready for ⌘V.")
            .darkoProbe("darko.control.paste")
        if model.offersFileDrop {
            FileDropMenu { dropPicker = $0 }
                .disabled(model.fileDrop.progress != nil)
                .target("sendToMac")
        }
        Button("Connection", systemImage: "antenna.radiowaves.left.and.right") {
            presentation.showingInfo.toggle()
        }
        .target("info")
        // Keyboard and Disconnect are `pinned`, outside the part that scrolls.
    }
}

/// The scrolling controls' clip: the capsule, or, while Aa's ruler is open, the bar's own edges along the scroll alone,
/// so the ruler reaches across the bar (out of a column's sides) while the controls scrolled off stay hidden. A shape,
/// not a modifier added and removed, so the scroll view and Aa's drag in it stay the same views.
private struct ScrollingBarClip: Shape {
    var axis: Axis
    var rulerOpen: Bool

    func path(in rect: CGRect) -> Path {
        guard rulerOpen else { return Capsule().path(in: rect) }
        let reach: CGFloat = 400
        return Path(axis == .horizontal ? rect.insetBy(dx: 0, dy: -reach) : rect.insetBy(dx: -reach, dy: 0))
    }
}

private extension View {
    /// The capsule's controls: icons only, plain buttons, the bar's type size.
    func controlBarStyle() -> some View {
        labelStyle(.iconOnly)
            .buttonStyle(.plain)
            .font(.title3)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .accessibilityShowsLargeContentViewer()
    }

    /// A 44 pt target with its probe.
    func target(_ name: String) -> some View {
        frame(minWidth: KeyLook.minTouch, minHeight: KeyLook.minTouch)
            .contentShape(.rect)
            .darkoProbe("darko.control.\(name)")
    }
}

/// What the connection is doing.
struct ConnectionInfo: View {
    @Bindable var model: SessionModel
    @State private var settingsFor: HostRecordV1?
    @State private var showingDiagnostics = false
    @Environment(\.appLocked) private var appLocked
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(model.sessionName, systemImage: "desktopcomputer").font(.headline)
            if let route = model.pathLabel {
                Label(route, systemImage: Self.routeSymbol(model.route))
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(.tint.opacity(0.15), in: .capsule)
                    .accessibilityIdentifier("darko.routeBadge")
            }
            if let line = model.throughput {
                Text(line).monospacedDigit()
            } else {
                Text("Measuring…").foregroundStyle(.secondary)
            }
            if let grid = model.grid {
                Text("\(grid.width) × \(grid.height) pixels · \(sourceTitle)")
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
            if let rtt = model.rttText {
                Text("Round trip: \(rtt)").monospacedDigit().foregroundStyle(.secondary)
                    .accessibilityIdentifier("darko.rtt")
            }
            if let delay = model.processingDelayText {
                Text("Capture to screen: \(delay)").monospacedDigit().foregroundStyle(.secondary)
                    .accessibilityIdentifier("darko.processingDelay")
            }
            if let code = model.verificationCode {
                Text("Code \(code)").font(.callout.monospaced()).foregroundStyle(.secondary)
            }
            if model.offers(.remoteMic) {
                RemoteMicButton(model: model)
                    .frame(minHeight: KeyLook.minTouch)
                    .darkoProbe("darko.macMic")
            }
            if !model.layout.isCover {
                Toggle("Whole-Screen Touchpad", isOn: $model.wholeScreenTouchpad)
                    .frame(minHeight: KeyLook.minTouch)
                    .accessibilityIdentifier("darko.touchpadModeToggle")
                    .darkoProbe("darko.touchpadModeToggle")
            }
            if model.layout != .pad {
                Toggle("Left-Handed Trackpad", isOn: $model.leftHandedDeck)
                    .frame(minHeight: KeyLook.minTouch)
                    .accessibilityIdentifier("darko.leftHanded")
                    .darkoProbe("darko.leftHanded")
            }
            if let record = model.savedRecord {
                Button("Mac Settings…", systemImage: "gearshape") { settingsFor = record }
                    .disabled(appLocked)
                    .darkoProbe("darko.macSettings")
                    .accessibilityIdentifier("darko.macSettings")
            }
            Button("Copy Diagnostics (for AI)…", systemImage: "stethoscope") { showingDiagnostics = true }
                .disabled(appLocked)
                .accessibilityIdentifier("darko.diagnostics")
        }
        .font(.callout)
        .padding(18)
        .frame(minWidth: 260, alignment: .leading)
        // One container with its lines inside (an identifier alone would merge them into one element).
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("darko.connectionInfo")
        .onChange(of: scenePhase, initial: true) { _, phase in
            model.connectionInfoVisibilityChanged(phase == .active)
        }
        .onDisappear { model.connectionInfoVisibilityChanged(false) }
        // Never over the app lock: refused while locked, and dismissed as it comes up.
        .sheet(isPresented: Binding(get: { settingsFor != nil && !appLocked && !model.locked },
                                    set: { if !$0 { settingsFor = nil } })) {
            if let record = settingsFor { MacSettingsSheet(model: model, record: record) }
        }
        .sheet(isPresented: Binding(get: { showingDiagnostics && !appLocked && !model.locked },
                                    set: { if !$0 { showingDiagnostics = false } })) {
            DiagnosticsSheet(model: model)
        }
        .onChange(of: appLocked) { _, locked in
            if locked {
                settingsFor = nil
                showingDiagnostics = false
            }
        }
    }

    /// The Source the Mac shows: under Strict Lossless a Scale Source is Native (`SourceMenu.effective`).
    private var sourceTitle: String {
        SourceMenu.title(SourceMenu.effective(model.source, strictLossless: model.strictLossless))
    }

    /// The route badge's symbol: the relay's cloud, a USB cable, Direct Wireless, or the network.
    static func routeSymbol(_ route: SessionModel.Route?) -> String {
        switch route {
        case .relay?: "cloud"
        case .link(.usb)?: "cable.connector"
        case .link?: "wifi"
        case .direct?, nil: "network"
        }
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
