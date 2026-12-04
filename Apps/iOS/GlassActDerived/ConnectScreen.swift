// Adapted from Glass Act Apps/iPad/ConnectScreen.swift at v26.12.0 (379f50f). MIT, Copyright (c) 2026 Brian Lopez.
// darko-display changes (UI blueprint §10, §12, §13): "Darko" and "Macs" wording; the synced host directory ("My
// Hosts", `HostDirectorySection`) between Nearby and Recent, connecting with each entry's pinned key and confirming a
// changed key on this device ("Key Changed" alert); the settings sheet's Resolution and motion pickers became the
// Source × View, Fidelity and Sound defaults (`SourceMenu` / `FidelityMenu` choices), and it gained the app lock: Face
// ID / Touch ID / Optic ID / Passcode required (DuoDerived's `AppLock`, asking before it turns on or off) and how long
// away before it locks again (Immediately, 1, 5 or 15 minutes; 1 by default); one column on a compact width (iPhone,
// the Duo's cover); the download link points at darko-display; accessibility identifiers for the UI tests.
// M2: the settings sheet's Zero-VPN Relay section (this device's switch and its signaling server, `RelayDefaults`);
// turning the app lock off deletes every saved Mac password (Auto-Unlock reads them only through the lock).
import DarkoCore
import DarkoRelay
import DuoDerived
import GlassActCore
import GlassActSession
import GlassActTransport
import SwiftUI

/// Pick a Mac and connect. Nearby Macs (Bonjour) come first as large targets; saved hosts, recents and a typed
/// address follow. While a connection is on its way, a card over the screen says what's happening: connecting, the
/// code the Mac shows while its user decides, or a sign-in form.
struct ConnectScreen: View {
    @Bindable var model: SessionModel
    let lock: AppLock
    @State private var showingSettings = false
    @State private var showingAddress = false
    @FocusState private var addressFocused: Bool
    @Environment(\.horizontalSizeClass) private var sizeClass

    private let columns = [GridItem(.adaptive(minimum: 220, maximum: 320), spacing: 16)]
    /// The Mac side, for anyone who doesn't have it yet.
    private static let hostDownload = URL(string: "https://github.com/kmedved/darko-display/releases/latest")!

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 32) {
                    header
                    if let notice = model.notice { NoticeBanner(notice: notice, model: model) }
                    nearbySection
                    HostDirectorySection(model: model)
                    if !model.recents.isEmpty { recentSection }
                    addressSection
                }
                .frame(maxWidth: 880)
                .padding(.horizontal, sizeClass == .compact ? 16 : 32)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Backdrop())
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "gearshape") { showingSettings = true }
                        .keyboardShortcut(",", modifiers: .command)
                        .accessibilityIdentifier("darko.settingsButton")
                }
            }
            .sheet(isPresented: $showingSettings) { SettingsSheet(model: model, lock: lock) }
        }
        .accessibilityHidden(model.phase.isBusy) // the card is modal
        .overlay {
            if model.phase.isBusy {
                ProgressCard(model: model)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .keyChangedAlert(model: model)
        .animation(.smooth(duration: 0.3), value: model.phase)
        .animation(.smooth(duration: 0.3), value: model.notice)
        .accessibilityIdentifier("darko.connect")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Darko")
                .font(.system(.largeTitle, design: .rounded, weight: .bold))
            Text("Use a Mac from this \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone").")
                .font(.title3)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 8)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("darko.connectHeader")
    }

    // MARK: Nearby

    private var nearbySection: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionTitle("Nearby")
            if model.nearby.isBlocked {
                ContentUnavailableView {
                    Label("Local Network Is Off", systemImage: "wifi.exclamationmark")
                } description: {
                    Text("To find Macs nearby, allow Darko to use the local network in Settings.")
                } actions: {
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                    .buttonStyle(.glassProminent)
                }
                .frame(maxWidth: .infinity)
                .glassEffect(.regular, in: .rect(cornerRadius: 28))
            } else if model.nearby.hosts.isEmpty {
                HStack(spacing: 14) {
                    ProgressView()
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Looking for Macs…").font(.headline)
                        Text("Open Darko Host on a Mac on this network, or type its address below.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Link("Get Darko Host for Mac", destination: Self.hostDownload)
                            .font(.subheadline.weight(.medium))
                            .padding(.top, 4)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .glassEffect(.regular, in: .rect(cornerRadius: 24))
            } else {
                GlassEffectContainer(spacing: 16) {
                    LazyVGrid(columns: columns, spacing: 16) {
                        ForEach(model.nearby.hosts) { host in
                            MacCard(host: host) { model.choose(host) }
                        }
                    }
                }
            }
        }
    }

    // MARK: Recent

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionTitle("Recent")
            ScrollView(.horizontal, showsIndicators: false) {
                GlassEffectContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        ForEach(model.recents, id: \.self) { address in
                            Button { model.choose(recent: address) } label: {
                                Label(address, systemImage: "clock.arrow.circlepath")
                                    .lineLimit(1)
                                    .frame(minHeight: 44)
                            }
                            .buttonStyle(.glass)
                            .contextMenu {
                                Button("Remove from Recents", systemImage: "trash", role: .destructive) {
                                    withAnimation { model.forgetRecent(address) }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    // MARK: Address

    private var addressSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionTitle("Connect to an Address")
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Image(systemName: "network")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField("Mac name or address", text: $model.host)
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .focused($addressFocused)
                        .onSubmit { model.connect() }
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("darko.address")
                    Button("Connect") { model.connect() }
                        .buttonStyle(.glassProminent)
                        .disabled(model.trimmedHost.isEmpty)
                        // Return belongs to the card while one is up (Sign In).
                        .keyboardShortcut(model.phase.isBusy ? nil : .defaultAction)
                        .accessibilityIdentifier("darko.connectButton")
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                DisclosureGroup("Port and host key", isExpanded: $showingAddress) {
                    VStack(spacing: 12) {
                        LabeledContent("Port") {
                            TextField("4433", text: $model.port)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .frame(maxWidth: 120)
                        }
                        LabeledContent("Host key") {
                            TextField("Optional: ga1…", text: $model.hostKey)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .multilineTextAlignment(.trailing)
                                .font(.callout.monospaced())
                        }
                        Text("Leave the key empty to trust the Mac the first time you connect; Darko remembers it and warns you if it ever changes.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.top, 8)
                }
                .font(.subheadline)
                .padding(.horizontal, 18)
                .padding(.bottom, 14)
            }
            .glassEffect(.regular, in: .rect(cornerRadius: 24))
        }
    }
}

private struct SectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(.title3.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
    }
}

/// A nearby Mac: a large target with its kind of computer.
private struct MacCard: View {
    let host: NearbyHost
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 14) {
                Image(systemName: host.symbol)
                    .font(.system(size: 40, weight: .light))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.tint)
                    .frame(height: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(host.name)
                        .font(.headline)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(host.host)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
            .contentShape(.rect(cornerRadius: 28))
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 28))
        .hoverEffect(.lift)
        .accessibilityLabel("Connect to \(host.name)")
        .accessibilityHint(host.isLaptop ? "MacBook" : "Mac")
    }
}

/// A soft wash behind the glass, in the app's accent.
private struct Backdrop: View {
    var body: some View {
        ZStack {
            Color(uiColor: .systemGroupedBackground)
            LinearGradient(colors: [Color.accentColor.opacity(0.16), Color.teal.opacity(0.08), .clear],
                           startPoint: .topLeading, endPoint: .center)
        }
        .ignoresSafeArea()
    }
}

/// What went wrong last, with the way forward.
private struct NoticeBanner: View {
    let notice: SessionModel.Notice
    let model: SessionModel

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: notice.kind == .problem ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .font(.title2)
                .foregroundStyle(notice.kind == .problem ? .orange : .accentColor)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(notice.title).font(.headline)
                Text(notice.text).font(.subheadline).foregroundStyle(.secondary)
                if notice.offersForgetKey {
                    Button("Forget Saved Key", role: .destructive) { model.forgetSavedKey() }
                        .buttonStyle(.glass)
                        .padding(.top, 6)
                }
            }
            Spacer(minLength: 0)
            Button("Dismiss", systemImage: "xmark") { model.notice = nil }
                .labelStyle(.iconOnly)
                .buttonStyle(.glass)
                .frame(minWidth: 44, minHeight: 44)
        }
        .padding(18)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("darko.notice")
    }
}

/// Over the connect screen while a connection is on its way.
private struct ProgressCard: View {
    @Bindable var model: SessionModel
    @FocusState private var focus: Field?
    @State private var shakes = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Field { case name, password }

    var body: some View {
        // Centered when it fits; scrolling when large text or the keyboard leaves too little room, so its buttons stay
        // reachable.
        ViewThatFits(in: .vertical) {
            card
            ScrollView { card }.scrollBounceBehavior(.basedOnSize)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { Rectangle().fill(.black.opacity(0.25)).ignoresSafeArea() }
        .accessibilityIdentifier("darko.progress")
    }

    private var card: some View {
        VStack(spacing: 22) {
            content
        }
        .padding(32)
        .frame(maxWidth: 440)
        .glassEffect(.regular, in: .rect(cornerRadius: 36))
        .padding(24)
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case let .awaitingApproval(code):
            Image(systemName: "person.badge.shield.checkmark")
                .font(.system(size: 44))
                .foregroundStyle(.tint)
                .symbolEffect(.pulse)
            Text("Waiting for “\(model.sessionName)”").font(.title2.bold()).multilineTextAlignment(.center)
            Text("On the Mac, click Allow. Check that it shows this code:")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            // One line when it fits, else two groups a line: never broken inside a group, so it reads like the Mac's.
            ViewThatFits(in: .horizontal) {
                Text(code)
                Text(Self.halves(of: code)).multilineTextAlignment(.center)
            }
            .font(.system(size: 44, weight: .semibold, design: .monospaced))
            .tracking(6)
            .minimumScaleFactor(0.5)
            .accessibilityLabel("Code \(code.map(String.init).joined(separator: " "))")
            cancelButton
        case .signingIn:
            Image(systemName: "lock.laptopcomputer")
                .font(.system(size: 44))
                .foregroundStyle(.tint)
            Text("Sign in to “\(model.sessionName)”").font(.title2.bold()).multilineTextAlignment(.center)
            Text("Use the name and password of the account on that Mac.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            VStack(spacing: 10) {
                TextField("Name", text: $model.signInUser)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.next)
                    .focused($focus, equals: .name)
                    .onSubmit { focus = .password }
                SecureField("Password", text: $model.signInPassword)
                    .textContentType(.password)
                    .submitLabel(.go)
                    .focused($focus, equals: .password)
                    .onSubmit { model.signIn() }
            }
            .textFieldStyle(.roundedBorder)
            // A wrong password shakes the fields, as the Mac's login window does, and puts the cursor back in the
            // password.
            .keyframeAnimator(initialValue: 0.0, trigger: shakes) { [still = reduceMotion] fields, x in
                fields.offset(x: still ? 0 : x)
            } keyframes: { _ in
                KeyframeTrack {
                    SpringKeyframe(-12.0, duration: 0.06)
                    SpringKeyframe(10.0, duration: 0.06)
                    SpringKeyframe(-7.0, duration: 0.06)
                    SpringKeyframe(4.0, duration: 0.06)
                    SpringKeyframe(0.0, duration: 0.08)
                }
            }
            .onAppear { focus = model.signInUser.isEmpty ? .name : .password }
            .onChange(of: model.signInError) { _, error in
                guard error != nil else { return }
                shakes += 1
                focus = .password
            }
            if let error = model.signInError {
                Label(error, systemImage: "exclamationmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .transition(.opacity)
            }
            HStack(spacing: 12) {
                cancelButton
                Button {
                    model.signIn()
                } label: {
                    if model.signInBusy { ProgressView() } else { Text("Sign In") }
                }
                .buttonStyle(.glassProminent)
                .disabled(!model.canSignIn)
                .keyboardShortcut(.defaultAction)
            }
        case let .reconnecting(attempt):
            ProgressView().controlSize(.large)
            Text("Reconnecting to “\(model.sessionName)”…").font(.title3.bold()).multilineTextAlignment(.center)
            Text("Attempt \(attempt)").foregroundStyle(.secondary).monospacedDigit()
            cancelButton
        case .loadingPicture, .choosingWindow:
            ProgressView().controlSize(.large)
            Text(model.phase == .choosingWindow ? "Loading “\(model.sessionName)”’s windows…"
                                                : "Loading “\(model.sessionName)”’s screen…")
                .font(.title3.bold()).multilineTextAlignment(.center)
            Text("Connected. The picture is on its way.").foregroundStyle(.secondary)
            cancelButton
        default:
            ProgressView().controlSize(.large)
            Text("Connecting to “\(model.sessionName)”…").font(.title3.bold()).multilineTextAlignment(.center)
            if let hint = model.connectHint {
                Text(hint).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            cancelButton
        }
    }

    /// "ABCD-EFGH-IJKL-MNOP" → "ABCD-EFGH\nIJKL-MNOP".
    static func halves(of code: String) -> String {
        let groups = code.split(separator: "-")
        guard groups.count > 1 else { return code }
        let mid = (groups.count + 1) / 2
        return groups[..<mid].joined(separator: "-") + "\n" + groups[mid...].joined(separator: "-")
    }

    private var cancelButton: some View {
        Button("Cancel", role: .cancel) { model.cancel() }
            .buttonStyle(.glass)
            .frame(minHeight: 44)
            .keyboardShortcut(.cancelAction)
    }
}

/// What applies to every connection, and the app lock.
struct SettingsSheet: View {
    @Bindable var model: SessionModel
    let lock: AppLock
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingTurnOff = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Source", selection: Binding(get: { SourceChoice(model.source) },
                                                        set: { model.chooseSource($0.selection(aa: model.aa)) })) {
                        ForEach(SourceChoice.allCases) { c in Text(c.title).tag(c) }
                    }
                    Picker("View", selection: Binding(get: { model.view }, set: { model.chooseView($0) })) {
                        Text("Fit").tag(ViewMode.fit)
                        Text("Follow Pointer").tag(ViewMode.followPointer)
                    }
                    Picker("Fidelity", selection: Binding(get: { model.fidelity }, set: { model.setFidelity($0) })) {
                        ForEach(FidelityMode.allCases, id: \.self) { m in Text(m.title).tag(m) }
                    }
                    Toggle("Sound from Mac", isOn: Binding(get: { model.darko.audioEnabled },
                                                           set: { model.setAudioEnabled($0) }))
                } header: {
                    Text("Picture and Sound")
                } footer: {
                    Text("Fit to Screen makes a display on the Mac sized to this screen; Aa sets how big its text is. Scale and Native show one of the Mac’s own displays. Strict Lossless shows every pixel exactly; Compressed suits slow networks.")
                }
                Section {
                    Toggle("Use AV1 Video", isOn: $model.av1)
                } footer: {
                    Text(VTRegionDecoder.canDecodeAV1
                         ? "AV1 keeps text sharper than HEVC and needs a Mac with Apple silicon."
                         : "AV1 keeps text sharper than HEVC on less bandwidth, and needs an up-to-date Mac with Apple silicon and macOS 27.")
                }
                lockSection
                RelaySettingsSection(defaults: model.settingsDefaults)
                Section {
                    LabeledContent("This device’s key") {
                        Text(QUICIdentity.abbreviatedKeyString(model.viewerFingerprint))
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                    }
                } footer: {
                    Text("Macs you allow remember this key. It stays on this device.")
                }
                Section {
                    LabeledContent("Version", value: Bundle.main.versionDescription)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .accessibilityIdentifier("darko.settings")
    }

    /// Require Face ID (or Touch ID / Optic ID / the passcode), and when to ask again.
    private var lockSection: some View {
        let method = UnlockMethod.current
        return Section {
            Toggle(method.settingName, isOn: Binding(get: { lock.required }, set: { on in
                if on { Task { await lock.setRequired(true) } } else { confirmingTurnOff = true }
            }))
            .disabled(lock.busy)
            .accessibilityIdentifier("darko.lockToggle")
            if lock.required {
                Picker("Require", selection: Binding(get: { lock.relockAfter }, set: { lock.setRelockAfter($0) })) {
                    ForEach(RelockInterval.allCases) { r in Text(r.title).tag(r) }
                }
                .accessibilityIdentifier("darko.relockPicker")
                Button("Lock Now", systemImage: "lock") { lock.lockNow() }
            }
            if let message = lock.message {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("Security")
        } footer: {
            Text(method.securityFooter(relockAfter: lock.relockAfter))
        }
        .alert(method.turnOffAlertTitle, isPresented: $confirmingTurnOff) {
            Button("Cancel", role: .cancel) {}
            Button("Turn Off", role: .destructive) {
                // Off: saved Mac passwords could no longer be read only after a fresh unlock, so they all go
                // (`AppLock.onDisabled`, wired by `WindowState`).
                Task { await lock.setRequired(false) }
            }
        } message: {
            Text("Anyone holding this device unlocked could then see and use your Macs. Passwords saved for Unlock Automatically are deleted.")
        }
    }
}

/// The Zero-VPN relay on this device (transport blueprint §3.4): whether saved Macs may be reached through it, and the
/// signaling server to use when a Mac's entry names none (`RelayDefaults`). A Mac's own switch is in its settings.
struct RelaySettingsSection: View {
    let defaults: UserDefaults

    @State private var enabled = true
    @State private var url = ""
    @State private var problem: String?

    var body: some View {
        Section {
            Toggle("Enable Zero-VPN Relay", isOn: Binding(get: { enabled }, set: { on in
                enabled = on
                defaults.set(on, forKey: RelayDefaults.relayEnabledKey)
            }))
            .accessibilityIdentifier("darko.relayToggle")
            TextField("Signaling Server URL", text: $url, prompt: Text("wss://relay.example.com"))
                .textContentType(.URL)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .onSubmit(saveURL)
                .disabled(!enabled)
                .accessibilityIdentifier("darko.relayURL")
            if let problem {
                Text(problem).font(.footnote).foregroundStyle(.red)
            }
        } header: {
            Text("Zero-VPN Relay")
        } footer: {
            Text("When a saved Mac can’t be reached on this network or Tailscale, Darko connects through the relay. The picture stays end-to-end encrypted to the Mac’s key. Left empty, a Mac’s own server or this build’s default is used (with neither, the relay stays off).")
        }
        .onAppear(perform: load)
        .onDisappear(perform: saveURL)
    }

    private func load() {
        enabled = defaults.object(forKey: RelayDefaults.relayEnabledKey) == nil
            || defaults.bool(forKey: RelayDefaults.relayEnabledKey)
        url = defaults.string(forKey: RelayDefaults.signalingURLOverrideKey) ?? ""
    }

    private func saveURL() {
        if RelayDefaults.setSignalingURLOverride(url, defaults: defaults) {
            problem = nil
            url = defaults.string(forKey: RelayDefaults.signalingURLOverrideKey) ?? ""
        } else {
            problem = "Use a wss:// or https:// address."
        }
    }
}

/// The Source as one choice (the settings' picker; the session's menu has the monitors and windows too).
enum SourceChoice: String, CaseIterable, Identifiable {
    case fitToScreen, scale, native, window

    init(_ source: SourceSelection) {
        switch source {
        case .display(.fitted): self = .fitToScreen
        case .display(.physical(_, .scaleToFit)): self = .scale
        case .display(.physical(_, .native)): self = .native
        case .window: self = .window
        }
    }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fitToScreen: "Fit to Screen"
        case .scale: "Scale"
        case .native: "Native"
        case .window: "Single Window"
        }
    }

    func selection(aa: Double) -> SourceSelection {
        switch self {
        case .fitToScreen: .display(.fitted(aa: aa))
        case .scale: .display(.physical(displayID: nil, sizing: .scaleToFit))
        case .native: .display(.physical(displayID: nil, sizing: .native))
        case .window: .window(id: nil)
        }
    }
}

extension Bundle {
    /// "26.10.6 (202610300638, 1516547)", as the Mac apps' About panel.
    var versionDescription: String {
        let version = infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let commit = (infoDictionary?["GlassActCommit"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return "\(version) (\(build)\(commit.map { ", \($0)" } ?? ""))"
    }
}
