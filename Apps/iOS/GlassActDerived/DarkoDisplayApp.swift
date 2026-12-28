// Adapted from Glass Act Apps/iPad/GlassActApp.swift at v26.12.0 (379f50f). MIT, Copyright (c) 2026 Brian Lopez.
// darko-display changes: every window shares one host directory and one app lock and owns its session (`WindowState`);
// the iPad's menu bar carries the Mac's menus; the app's data moved to a folder of its own.
import AppIntents
import DuoDerived
import GlassActSession
import GlassActTransport
import LocalAuthentication
import Observation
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
    /// The one app lock, shared by every window (`SharedAppLock`).
    @State private var appLock = SharedAppLock.shared

    init() {
        guard !Self.hostingUnitTests else { return }
        // Before anything opens the folders (`AppPaths`, the session log, this device's identity, the pinned keys).
        AppFolderMigration.run()
        SessionLogFiles.prune(in: SessionLog.directory, except: SessionLog.shared.url)
        MacPowerShortcuts.updateAppShortcutParameters()
    }

    /// Reads nothing per window (no session, no nearby links): only the app's directory and lock, so the scene's
    /// content is never rebuilt for a window's state.
    var body: some Scene {
        WindowGroup {
            if Self.hostingUnitTests {
                Color.clear.accessibilityIdentifier("darko.testHost")
            } else {
                SessionWindow(directory: directory, appLock: appLock)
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
    /// menus: no `UIKeyCommand` or `UICommand` (the Mac's own shortcuts reach it as keys). None while the app lock is
    /// up: neither the bar nor a hardware keyboard's menu browsing shows (or presses) a Mac's menus behind it
    /// (`SharedAppLock` asks for this rebuild as it locks and opens).
    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == .main else { return }
        let line = SharedAppLock.shared.lock.locked ? "nothing inserted (the app lock is up)" : MacMenuBar.build(builder)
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

/// The app's one App Lock, shared by every window. Lock Now, Require Face ID (or Touch ID / Optic ID /
/// the passcode) and its relock time apply to every scene at once; two locked windows coming forward share the lock's
/// one automatic request (`AppLock.takeAutoAsk` spends it, `busy` refuses a second), so LocalAuthentication is never
/// asked twice at the same time. The lock hears the app's phase, not one window's: the most active of the windows'
/// phases (`appPhase`), so an iPad window going to the background while another stays in use is no return and no
/// relock, and the lock's away time starts only once every window has left. Each window feeds its phase here before
/// its own session hears it, so a return locks before anything resumes. While it is locked the iPad's menu bar shows
/// none of the Mac's menus (`PushRegistration.buildMenu`, rebuilt here as it locks and opens).
@MainActor
final class SharedAppLock {
    /// The app's one (the unit tests' host gets one that is off and never asks).
    static let shared = SharedAppLock.makeDefault()

    let lock: AppLock
    /// Each open window's scene phase.
    private(set) var phases: [UUID: AppLock.ScenePhase] = [:]
    /// The phase the lock last heard.
    private(set) var heard: AppLock.ScenePhase = .active
    /// The windows' sessions, for `AppLock.onDisabled` (their saved Mac passwords go with the lock).
    private var models: [WeakModel] = []
    /// The sessions registered and still alive (tests: one per window, however often SwiftUI builds its view).
    var registeredModels: Int { models.compactMap(\.model).count }
    /// Asks for the main menu's rebuild (the lock locked or opened); tests count it.
    var requestMenuRebuild: @MainActor () -> Void = { MacMenuHub.shared.scenesChanged() }

    private struct WeakModel {
        weak var model: SessionModel?
    }

    init(lock: AppLock) {
        self.lock = lock
        // Saved Mac passwords are only ever read with the lock's context: when the lock goes off, however it goes
        // (the Security switch, or the device's passcode removed), they all go with it, in every window.
        lock.onDisabled = { [weak self] in self?.lockTurnedOff() }
        watchLocked()
    }

    /// This build's lock: `-DarkoNoLock` (DEBUG) bypasses it for UI tests; the unit tests' host has one that is off
    /// and never touches LocalAuthentication.
    static func makeDefault() -> SharedAppLock {
        if DarkoDisplayApp.hostingUnitTests {
            return SharedAppLock(lock: AppLock(defaults: .standard, authenticator: InertAuthenticator(), bypass: true))
        }
        #if DEBUG
        let bypass = ProcessInfo.processInfo.arguments.contains("-DarkoNoLock")
        #else
        let bypass = false
        #endif
        return SharedAppLock(lock: AppLock(defaults: .standard, authenticator: LocalDeviceAuthenticator(),
                                           bypass: bypass))
    }

    /// The app's phase from its windows': active if any is active, else inactive if any is, else the background.
    /// Nil with no window open (nothing to tell the lock).
    nonisolated static func appPhase(_ phases: some Sequence<AppLock.ScenePhase>) -> AppLock.ScenePhase? {
        var any = false, inactive = false
        for phase in phases {
            any = true
            switch phase {
            case .active: return .active
            case .inactive: inactive = true
            case .background: break
            }
        }
        guard any else { return nil }
        return inactive ? .inactive : .background
    }

    /// A window opened (its session is kept for `onDisabled`), at `phase`.
    func windowOpened(_ id: UUID, phase: AppLock.ScenePhase, model: SessionModel) {
        models.removeAll { $0.model == nil || $0.model === model }
        models.append(WeakModel(model: model))
        scenePhaseChanged(window: id, to: phase)
    }

    /// A window's scene phase, before its session hears it: the lock hears the app's phase when it changes.
    func scenePhaseChanged(window id: UUID, to phase: AppLock.ScenePhase) {
        phases[id] = phase
        tellLock()
    }

    /// A window closed: its phase no longer counts.
    func windowClosed(_ id: UUID) {
        phases[id] = nil
        models.removeAll { $0.model == nil }
        tellLock()
    }

    private func tellLock() {
        guard let phase = Self.appPhase(phases.values), phase != heard else { return }
        heard = phase
        lock.scenePhaseChanged(to: phase)
    }

    private func lockTurnedOff() {
        let live = models.compactMap(\.model)
        if live.isEmpty {
            AutoUnlockSetting.appLockTurnedOff(vault: MacPasswordVault.shared, defaults: .standard)
        }
        for model in live {
            AutoUnlockSetting.appLockTurnedOff(vault: model.vault, defaults: model.settingsDefaults)
        }
    }

    /// The menu bar is rebuilt each time the lock locks or opens (no Mac menus behind it).
    private func watchLocked() {
        onNextChange(of: { _ = lock.locked }) { [weak self] in
            self?.requestMenuRebuild()
            self?.watchLocked()
        }
    }
}

/// The unit tests' host: no device to ask (its lock is bypassed, so nothing ever asks).
@MainActor
private final class InertAuthenticator: DeviceAuthenticator {
    func authenticate(reason: String) async -> Result<any AuthenticationContext, any Error> {
        .failure(LAError(.appCancel))
    }

    func refreshDevice() {}
    func canAuthenticate() -> Bool { false }
}

/// What one window owns (the host directory and the app lock are the app's, shared). Built once per window, by its
/// `@StateObject` (never in `SessionWindow.init`): building one has no effect outside it (the session starts and
/// registers with the lock only in `opened`).
@MainActor
final class WindowState: ObservableObject {
    /// This window, for the shared lock's phases.
    let id = UUID()
    let model: SessionModel
    let presentation: SessionPresentationModel
    /// The app's one lock (`SharedAppLock`), which every window's `RootRouter` feeds to its own session.
    let appLock: SharedAppLock
    var lock: AppLock { appLock.lock }
    @Published var switchTarget: MacEntity?

    /// Include a dial in progress, but never a previous dial's pin after disconnection.
    var preferredMac: Set<String> {
        guard model.phase != .idle else { return [] }
        let key = model.connectedHostFingerprint ?? model.dialPin
        return key.isEmpty ? [] : [OpenMacIntent.identifier(key)]
    }

    func openMac(_ target: MacEntity, switchConfirmed: Bool = false) {
        guard !lock.locked, !model.locked, model.sceneActive else { return }
        switchTarget = nil
        guard !preferredMac.contains(OpenMacIntent.identifier(target.id)) else { return }
        // Re-read the saved record after unlock or a switch confirmation. A name alone can't identify a Mac.
        guard let record = model.directory.hosts.first(where: { $0.fp == target.id }) else {
            model.notice = .init(kind: .problem, title: "Mac no longer saved",
                                 text: "Choose another Mac in Shortcuts.")
            return
        }
        if model.phase != .idle {
            guard switchConfirmed else { switchTarget = MacEntity(record); return }
            model.endForSwitch()
        }
        model.connect(to: record)
    }

    /// `makeModel`: the window's session (tests count them).
    init(directory: HostDirectoryModel, appLock: SharedAppLock,
         makeModel: @MainActor (HostDirectoryModel) -> SessionModel = { SessionModel(directory: $0) }) {
        model = makeModel(directory)
        presentation = SessionPresentationModel(model: model)
        self.appLock = appLock
    }

    /// The window appeared: the lock hears its phase first, then its session starts (once; again only its nearby
    /// links after a close).
    func opened(phase: ScenePhase) {
        appLock.windowOpened(id, phase: SessionWindow.lockPhase(phase), model: model)
        model.windowOpened()
    }

    /// The window went away: its phase no longer counts, and its session ends.
    func closed() {
        appLock.windowClosed(id)
        model.windowClosed()
    }

    /// The lock hears every phase first (it may lock on a return), then the session (which never redials behind it).
    /// Leaving the front, even only to `.inactive` (Control Center, a system alert, an incoming call cancelling the
    /// touches), lets go of every held key and button: a cancelled touch never leaves one down on the Mac.
    func scenePhaseChanged(from old: ScenePhase, to new: ScenePhase) {
        appLock.scenePhaseChanged(window: id, to: SessionWindow.lockPhase(new))
        switch new {
        case .background:
            presentation.releaseHeldInput()
            model.didEnterBackground()
        case .inactive:
            presentation.releaseHeldInput()
            model.sceneCovered()
        case .active:
            if old == .background || old == .inactive { model.willEnterForeground(locked: lock.locked) }
        @unknown default:
            break
        }
    }
}

/// One window, one session: each window connects on its own, so two Macs can sit side by side in Split View or Stage
/// Manager on an iPad.
struct SessionWindow: View {
    /// Built the first time this window's view is installed, then kept for its life (the autoclosure isn't run for
    /// the throwaway copies SwiftUI makes of this view).
    @StateObject private var state: WindowState
    @Environment(\.scenePhase) private var scenePhase
    @State private var requestedMac: MacEntity?

    init(directory: HostDirectoryModel, appLock: SharedAppLock,
         makeModel: @escaping @MainActor (HostDirectoryModel) -> SessionModel = { SessionModel(directory: $0) }) {
        _state = StateObject(wrappedValue: WindowState(directory: directory, appLock: appLock, makeModel: makeModel))
    }

    var body: some View {
        let model = state.model
        let locked = state.lock.locked
        let ready = scenePhase == .active && !locked && !model.locked && model.sceneActive
        RootRouter(model: model, presentation: state.presentation, lock: state.lock,
                   canvasOverride: Self.canvasOverride)
            .layoutHarness()
            .readsDuoPosture()
            .modifier(MenuBarDumpOverlay())
            // Behind the lock the Session menu's ⌃⌘ commands have no session to act on.
            .focusedSceneValue(\.sessionModel, locked ? nil : model)
            // The app switcher names no Mac while the lock is up.
            .background(SceneTitle(title: model.phase == .inSession && !locked ? model.sessionName : nil))
            .onAppear { state.opened(phase: scenePhase) }
            .onChange(of: scenePhase) { old, new in state.scenePhaseChanged(from: old, to: new) }
            .onDisappear { state.closed() }
            .handlesExternalEvents(preferring: state.preferredMac, allowing: ["*"])
            .onAppIntentExecution(OpenMacIntent.self) { requestedMac = $0.target }
            .onChange(of: ready ? requestedMac : nil) { _, target in
                guard let target else { return }
                requestedMac = nil
                state.openMac(target)
            }
            .alert("Open \(state.switchTarget?.name ?? "Mac")?",
                   isPresented: Binding(get: { !locked && state.switchTarget != nil },
                                        set: { if !$0 { state.switchTarget = nil } }),
                   presenting: state.switchTarget) { target in
                Button("Disconnect and Open") { state.openMac(target, switchConfirmed: true) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("This will disconnect from \(model.sessionName).")
            }
    }

    /// A DEBUG launch fake's session screen, with no connection (nil otherwise).
    private static var canvasOverride: CGSize? {
        #if DEBUG
        LaunchFakes.canvasOverride
        #else
        nil
        #endif
    }

    static func lockPhase(_ phase: ScenePhase) -> AppLock.ScenePhase {
        switch phase {
        case .active: .active
        case .inactive: .inactive
        case .background: .background
        @unknown default: .inactive
        }
    }
}

/// The app's data and logs moved from upstream's "Glass Act" folders to "Darko Display" (`AppPaths.folderName`, the
/// Info.plist's `GlassActAppFolder`): each item is moved once, never over one already there, and the old folder goes
/// once it is empty. This device's file identity and pinned Mac keys move with it, so no Mac sees a new viewer.
enum AppFolderMigration {
    static let oldFolderName = "Glass Act"

    static func run(fileManager: FileManager = .default) {
        let name = AppPaths.folderName
        guard name != oldFolderName else { return }
        let support = URL.applicationSupportDirectory
        let logs = URL.libraryDirectory.appendingPathComponent("Logs", isDirectory: true)
        move(from: support.appendingPathComponent(oldFolderName, isDirectory: true),
             to: support.appendingPathComponent(name, isDirectory: true), fileManager: fileManager)
        move(from: logs.appendingPathComponent(oldFolderName, isDirectory: true),
             to: logs.appendingPathComponent(name, isDirectory: true), fileManager: fileManager)
    }

    /// Moves every item in `old` into `new` (created 0700 if needed) that `new` doesn't already have; removes `old`
    /// if nothing is left in it. Returns how many moved.
    @discardableResult
    static func move(from old: URL, to new: URL, fileManager: FileManager = .default) -> Int {
        guard let items = try? fileManager.contentsOfDirectory(at: old, includingPropertiesForKeys: nil) else {
            return 0
        }
        try? fileManager.createDirectory(at: new, withIntermediateDirectories: true,
                                         attributes: [.posixPermissions: 0o700])
        var moved = 0
        for item in items {
            let target = new.appendingPathComponent(item.lastPathComponent)
            guard !fileManager.fileExists(atPath: target.path) else { continue }
            if (try? fileManager.moveItem(at: item, to: target)) != nil { moved += 1 }
        }
        if (try? fileManager.contentsOfDirectory(atPath: old.path))?.isEmpty == true {
            try? fileManager.removeItem(at: old)
        }
        return moved
    }
}

/// The session logs (`viewer-<yyyyMMdd-HHmmss>.log`, one per launch): only the newest few are kept.
enum SessionLogFiles {
    static let kept = 10

    /// Deletes all but the `keep` newest session logs in `directory` (by the timestamp in their names), never
    /// `except` (this launch's). Returns the names deleted.
    @discardableResult
    static func prune(in directory: URL, keep: Int = kept, except current: URL? = nil,
                      fileManager: FileManager = .default) -> [String] {
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return [] }
        let logs = names.filter { $0.hasPrefix("viewer-") && $0.hasSuffix(".log") }.sorted(by: >)
        var deleted: [String] = []
        for name in logs.dropFirst(max(0, keep)) where name != current?.lastPathComponent {
            if (try? fileManager.removeItem(at: directory.appendingPathComponent(name))) != nil {
                deleted.append(name)
            }
        }
        return deleted
    }
}

/// The menu bar's Session menu acts on the window in front. Its shortcuts are ⌃⌘ ones: plain ⌘ shortcuts belong to
/// the Mac. Behind the app lock the window offers no session and no actions, so every command is off.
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
