// Adapted from Glass Act Apps/iPad/GlassActApp.swift at v26.12.0 (379f50f). MIT, Copyright (c) 2026 Brian Lopez.
// darko-display changes (UI blueprint §3, §8, §12): Darko Display for iPhone, iPhone Duo and iPad; the window's root is
// `RootRouter` (posture → layout, the app lock, the privacy cover) in the DEBUG layout harness when one is asked for,
// under SillPosture's `readsDuoPosture()`; the app owns one host directory that every window shares (one sync engine
// over one store file), and each window owns its session, its presentation and the app lock (DuoDerived's `AppLock`,
// fed the scene phases first so a return locks before anything resumes, and the session's foreground redial is
// lock-gated); `-DarkoNoLock` (DEBUG) bypasses the lock for UI tests; an app-hosted unit test run gets an empty
// window (the tests build their own views); the Session menu adds nothing new but keeps upstream's ⌃⌘ shortcuts;
// under `DARKO_CLOUDKIT` the app registers for remote notifications at launch (CKSyncEngine's pushes).
// M2: a DEBUG launch fake (`LaunchFakes`: `--darko-fake-displays`, `--darko-fake-locked-stays`,
// `--darko-fake-window-min`) shows the session screen with no connection; the lock going off (turned off, or the
// passcode gone) deletes every saved Mac password (`AppLock.onDisabled`).
// M3 (menu bar blueprint §4.4): the app delegate is a `UIResponder` in every build, and its `buildMenu(with:)` puts the
// Mac's menus of the session in the app's one window into the iPad's menu bar (SillMenuUI's `MacMenuBar`, focus from
// `MacMenuHub.shared`, rebuilt through `UIMenuSystem.main.setNeedsRebuild()`); no key commands are added (plain ⌘
// shortcuts belong to the Mac); `-DarkoMenuDump` (DEBUG) prints each build and shows its line at the bottom of the
// window (`darko.menuDump`, for the UI tests).
import DuoDerived
import GlassActSession
import SillMenuUI
import SillPosture
import SwiftUI
import UIKit

@main
struct DarkoDisplayApp: App {
    /// The unit tests' host: no session, no lock prompt, no Bonjour, no push registration.
    static let hostingUnitTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    @UIApplicationDelegateAdaptor(PushRegistration.self) private var pushRegistration

    /// The one host directory, shared by every window: two iPad windows never run competing sync engines over the
    /// same store file. The unit tests' host gets an empty one (the tests make their own).
    @State private var directory = DarkoDisplayApp.hostingUnitTests ? HostDirectoryModel(backend: nil) : .makeDefault()

    var body: some Scene {
        WindowGroup {
            if Self.hostingUnitTests {
                Color.clear.accessibilityIdentifier("darko.testHost")
            } else {
                SessionWindow(directory: directory)
            }
        }
        .commands { SessionCommands() }
    }
}

/// The app delegate. Under `DARKO_CLOUDKIT`, CKSyncEngine's silent pushes (UIBackgroundModes remote-notification,
/// `aps-environment`): the app registers once at launch, as the Mac Viewer does, and the engine handles the pushes
/// itself. Nothing syncs before the app lock opens: the shared host directory starts at the first window's first
/// unlock. In every build, the iPad's menu bar (a responder, so `buildMenu(with:)` reaches it).
@MainActor
final class PushRegistration: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        #if DARKO_CLOUDKIT
        if !DarkoDisplayApp.hostingUnitTests { application.registerForRemoteNotifications() }
        #endif
        return true
    }

    /// The main menu: the Mac's menus of the session in the app's one window, after View (`MacMenuBar`). Only
    /// menus: no `UIKeyCommand` or `UICommand` (the Mac's own shortcuts reach it as keys).
    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == .main else { return }
        let line = MacMenuBar.build(builder)
        #if DEBUG
        if MenuBarDump.enabled {
            print("menubar: \(line)")
            MenuBarDump.shared.line = line
        }
        #else
        _ = line
        #endif
    }
}

#if DEBUG
/// `-DarkoMenuDump 1`: the main menu's last build, as `MacMenuBar.build` described it.
@MainActor @Observable
final class MenuBarDump {
    static let shared = MenuBarDump()
    static var enabled: Bool { UserDefaults.standard.bool(forKey: "DarkoMenuDump") }
    var line = ""
}
#endif

/// DEBUG `-DarkoMenuDump 1`: the menu bar's last build in a line at the bottom of the window (`darko.menuDump`).
/// Nothing in a release build.
struct MenuBarDumpOverlay: ViewModifier {
    func body(content: Content) -> some View {
        #if DEBUG
        content.overlay(alignment: .bottom) {
            if MenuBarDump.enabled, !MenuBarDump.shared.line.isEmpty {
                Text("menubar: \(MenuBarDump.shared.line)")
                    .font(.caption2.monospaced())
                    .padding(4)
                    .background(.thinMaterial, in: .rect(cornerRadius: 6))
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("darko.menuDump")
            }
        }
        #else
        content
        #endif
    }
}

/// What one window owns (the host directory is the app's, shared).
@MainActor
final class WindowState {
    let model: SessionModel
    let presentation: SessionPresentationModel
    let lock: AppLock

    init(directory: HostDirectoryModel) {
        model = SessionModel(directory: directory)
        presentation = SessionPresentationModel(model: model)
        #if DEBUG
        let bypass = ProcessInfo.processInfo.arguments.contains("-DarkoNoLock")
        #else
        let bypass = false
        #endif
        // Per window: each window's `RootRouter` feeds this lock to its own session (no process-wide AppAccess, which
        // the iOS app never reads and two iPad windows would overwrite).
        lock = AppLock(defaults: .standard, authenticator: LocalDeviceAuthenticator(), bypass: bypass)
        // Saved Mac passwords are only ever read with the lock's context: when the lock goes off, however it goes
        // (the Security switch, or the device's passcode removed), they all go with it.
        lock.onDisabled = { [model] in
            AutoUnlockSetting.appLockTurnedOff(vault: model.vault, defaults: model.settingsDefaults)
        }
    }
}

/// One window, one session: each window connects on its own, so two Macs can sit side by side in Split View or Stage
/// Manager on an iPad.
struct SessionWindow: View {
    @State private var state: WindowState
    @Environment(\.scenePhase) private var scenePhase

    init(directory: HostDirectoryModel) {
        _state = State(initialValue: WindowState(directory: directory))
    }

    var body: some View {
        let model = state.model
        RootRouter(model: model, presentation: state.presentation, lock: state.lock,
                   canvasOverride: Self.canvasOverride)
            .layoutHarness()
            .readsDuoPosture()
            .modifier(MenuBarDumpOverlay())
            .focusedSceneValue(\.sessionModel, model)
            .background(SceneTitle(title: model.phase == .inSession ? model.sessionName : nil))
            .onChange(of: scenePhase) { old, new in scenePhaseChanged(from: old, to: new) }
            .onDisappear { model.windowClosed() }
    }

    /// A DEBUG launch fake's session screen, with no connection (nil otherwise).
    private static var canvasOverride: CGSize? {
        #if DEBUG
        LaunchFakes.canvasOverride
        #else
        nil
        #endif
    }

    /// The lock hears every phase first (it may lock on a return), then the session (which never redials behind it).
    private func scenePhaseChanged(from old: ScenePhase, to new: ScenePhase) {
        let lock = state.lock, model = state.model
        switch new {
        case .background:
            lock.scenePhaseChanged(to: .background)
            state.presentation.releaseHeldInput()
            model.didEnterBackground()
        case .inactive:
            lock.scenePhaseChanged(to: .inactive)
        case .active:
            lock.scenePhaseChanged(to: .active)
            if old == .background || old == .inactive { model.willEnterForeground(locked: lock.locked) }
        @unknown default:
            break
        }
    }
}

/// The menu bar's Session menu acts on the window in front. Its shortcuts are ⌃⌘ ones: plain ⌘ shortcuts belong to
/// the Mac.
struct SessionCommands: Commands {
    @FocusedValue(\.sessionModel) private var model
    @FocusedValue(\.sessionActions) private var actions

    var body: some Commands {
        CommandMenu("Session") {
            Button("Show Keyboard", systemImage: "keyboard") { actions?.showKeyboard() }
                .keyboardShortcut("k", modifiers: [.command, .control])
                .disabled(actions == nil)
            Button("Actual Size", systemImage: "arrow.down.right.and.arrow.up.left") { actions?.actualSize() }
                .keyboardShortcut("0", modifiers: [.command, .control])
                .disabled(actions == nil)
            Button("Connection", systemImage: "antenna.radiowaves.left.and.right") { actions?.showInfo() }
                .keyboardShortcut("i", modifiers: [.command, .control])
                .disabled(actions == nil)
            Divider()
            Button("Disconnect", systemImage: "xmark") { model?.disconnect() }
                .keyboardShortcut("w", modifiers: [.command, .control])
                .disabled(model?.controller == nil)
        }
    }
}

extension FocusedValues {
    @Entry var sessionModel: SessionModel?
}

/// Names the window after its Mac, in the app switcher and Stage Manager.
private struct SceneTitle: UIViewRepresentable {
    let title: String?

    final class Probe: UIView {
        var title: String? { didSet { apply() } }
        override func didMoveToWindow() { apply() }
        private func apply() { window?.windowScene?.title = title }
    }

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.isUserInteractionEnabled = false
        probe.isAccessibilityElement = false
        return probe
    }

    func updateUIView(_ probe: Probe, context: Context) { probe.title = title }
}
