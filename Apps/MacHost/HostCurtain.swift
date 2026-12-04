// Darko Host: the Privacy Curtain (M3 blueprint §4), the app's glue (MIT). SillDerived's `SillPrivacyCurtain`
// (Apache-2.0) has the rule (`CurtainPolicy.State`: events in, actions out), the black windows (`WindowCurtain`), the
// pointer (`PointerHider`) and the hang watchdog (`CurtainWatchdog`); DarkoEngine's `DarkoHostSession` carries
// `CURTAIN_SET` / `CURTAIN_STATE` and never links SillDerived. This file is the only place both sets of types meet.
//
// - The black shows only once the capture leaves the windows out: `requestExclusion` goes to Glass Act
//   (`HostControls.setCaptureExcludedWindows`), its answer back to the rule (`exclusionResult`), which only then shows
//   them and reports `active`. All Screens' snapshots leave them out too (`OverviewThumbnailer.excludedWindowIDs`).
// - The lock is Glass Act's (`HostControls.lockScreenNow`), answered with `lockCall`.
// - Someone at the Mac: a listen-only event tap (with Accessibility; else a global NSEvent monitor, clicks only),
//   never counting the Host's own posted input (`CurtainPolicy.ownEvent`), and the ⌃⌥⌘⎋ hotkey (Carbon
//   `RegisterEventHotKey`, which needs no permission) that lifts at once.
// - The screen is never left black: `liftNow` (synchronous) runs first in Quit's and the signals' restore
//   (`HostWindowAa`), and at `willTerminate`; a hung main thread ends the Host (`CurtainWatchdog`), and the window
//   server takes a dead process's windows with it. Gamma is never touched and `CGDisplayRestoreColorSyncSettings()` is
//   never called.
// - Settings (the status menu): "Allow Privacy Curtain" (on; never in a sandboxed build), "A Key or Click Here Locks
//   This Mac" (on), "Lock This Mac When the Curtain Lifts" (on), "Esc ×3 Lifts the Curtain" (off: a passer-by could
//   reveal the Viewer's work).

import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import DarkoCore
import DarkoHostEngine
import Darwin
import Foundation
import os
import SillPrivacyCurtain

@MainActor
final class HostCurtain {
    static let allowKey = "darko.host.curtain.allow"
    static let keysLockKey = "darko.host.curtain.keysLock"
    static let lockOnLiftKey = "darko.host.curtain.lockOnLift"
    static let escTripleKey = "darko.host.curtain.escTriple"

    /// A sandboxed build can't curtain (the private pointer calls, the window level): always `disabledOnHost`.
    nonisolated static let isSandboxed = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
    /// Inside the `.app`, not under XCTest, not `--synthetic`; otherwise a dry run that only logs (flags.dryRun).
    nonisolated static let actsForReal = CurtainPolicy.actsForReal(
        bundled: Bundle.main.bundleURL.pathExtension == "app",
        synthetic: ProcessInfo.processInfo.arguments.contains("--synthetic"),
        underXCTest: CurtainPolicy.underXCTest(environment: ProcessInfo.processInfo.environment))
    nonisolated static let logger = Logger(subsystem: "app.darko-display.host", category: "curtain")

    let curtain = WindowCurtain(pointer: PointerHider(calls: .live))
    /// The rule's state (main actor; every change through `send`).
    private(set) var state: CurtainPolicy.State
    private let watchdog: CurtainWatchdog
    /// This launch follows the watchdog's end (flags.recoveredByWatchdog until the next curtain shows).
    private var recoveredByWatchdog: Bool
    private weak var controller: HostController?
    private weak var darko: DarkoHostSession?
    /// Per-window Aa's stage display, never covered (nobody at the Mac sees it).
    private var stageDisplayID: @MainActor () -> CGDirectDisplayID? = { nil }
    /// What capture shows, as `captureTargetChanged` last said.
    private var captureTarget: HostCaptureTarget?
    private var log: @MainActor (String) -> Void = { line in HostCurtain.logger.notice("\(line, privacy: .public)") }
    /// The last `CURTAIN_SET`'s seq this session: what `CURTAIN_STATE` echoes (0 unsolicited).
    private var lastSeq: UInt16 = 0
    /// Events waiting while one is being applied (an answer that comes back synchronously, say): applied in order,
    /// after the actions of the one before, so a state is never reported after a newer one.
    private var queued: [Event] = []
    private var applying = false
    /// While a `CURTAIN_SET` is answered: the state goes back as its answer instead of through `sendCurtainState`.
    private var answering = false
    private var answer: DarkoCurtainState?
    private var statesPublished = 0
    /// Glass Act was given curtain windows to leave out (cleared once the curtain is down).
    private var exclusionApplied = false
    private var tickTimer: Timer?
    private var beatTimer: Timer?
    private var observers: [any NSObjectProtocol] = []
    private var workspaceObservers: [any NSObjectProtocol] = []
    private let localInput = LocalInputObserver()
    private let hotKey = EscapeHatchHotKey()
    private var started = false
    private let ownPID = Int64(getpid())

    private typealias Event = (inout CurtainPolicy.State, Double) -> [CurtainPolicy.Action]

    init() {
        UserDefaults.standard.register(defaults: [Self.allowKey: true, Self.keysLockKey: true,
                                                  Self.lockOnLiftKey: true, Self.escTripleKey: false])
        let recovered = CurtainPolicy.followsWatchdog(record: CurtainWatchdog.lastReopen(),
                                                      now: Date().timeIntervalSince1970)
        recoveredByWatchdog = recovered
        let logger = Self.logger
        watchdog = CurtainWatchdog(mode: Self.actsForReal ? .real(bundlePath: Bundle.main.bundlePath) : .dry,
                                   hooks: CurtainWatchdog.Hooks(log: { line in
                                       logger.fault("\(line, privacy: .public)")
                                   }))
        state = CurtainPolicy.State(settings: Self.settings(), environment: Self.environment(recovered: recovered))
    }

    /// Wires the curtain to the session and the Host. Main, once (`DarkoHostExtension.hostDidLaunch`); nothing shows
    /// until a Viewer asks.
    func start(controller: HostController, darko: DarkoHostSession, locked: Bool,
               stageDisplayID: @escaping @MainActor () -> CGDirectDisplayID?,
               log: @escaping @MainActor (String) -> Void) {
        guard !started else { return }
        started = true
        self.controller = controller
        self.darko = darko
        self.stageDisplayID = stageDisplayID
        self.log = log
        curtain.pointer.log = log
        if recoveredByWatchdog { log(CurtainPolicy.Words.reopened) }
        if Self.isSandboxed { log("Curtain: not available in a sandboxed Darko Host") }
        if !Self.actsForReal { log("Curtain: dry run (not the .app, under XCTest or --synthetic): nothing goes black") }

        darko.onCurtainSet = { [weak self] set, peer in
            guard let self else { return DarkoCurtainState(seq: set.seq, active: false, status: .disabledOnHost) }
            return self.curtainSet(set, peer: peer)
        }
        localInput.onEvent = { [weak self] type, keyCode, sourcePID in
            self?.localEvent(type: type, keyCode: keyCode, sourcePID: sourcePID)
        }
        hotKey.onPress = { [weak self] in self?.escapeHatch() }

        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged(wake: false) }
        })
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            workspaceObservers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.screensChanged(wake: true) }
            })
        }

        // The first readings: the screens and the lock (which also reports `off`, so the session has the curtain's
        // flags for the first `EXT_HELLO`).
        let screens = currentScreens()
        let reading = Self.reading(locked: locked)
        send { $0.displaysChanged(screens, virtualDisplay: nil, at: $1) }
        send { $0.screenLock(reading, at: $1) }
    }

    // MARK: Events (DarkoHostBridge, DarkoHostExtension)

    func sessionBegan() {
        lastSeq = 0
        refreshEnvironment()
        send { $0.sessionBegan(at: $1) }
    }

    /// The session ended: up, the curtain waits out its grace (and the lock) before lifting.
    func sessionEnded() {
        lastSeq = 0
        send { $0.sessionEnded(at: $1) }
    }

    /// After `EXT_HELLO` with the curtain in force: the state goes now, before the session would send its copy.
    func featuresNegotiated(_ features: DarkoFeatures, peer: DarkoPeer) {
        guard features.contains(.privacyCurtain) else { return }
        let before = statesPublished
        refreshEnvironment()
        if statesPublished == before { darko?.sendCurtainState(Self.wire(state.report, seq: lastSeq)) }
    }

    /// What capture shows changed. Another display (or a capture that only now started) re-confirms the exclusion
    /// (Glass Act: "Re-check after `captureTargetChanged`"); Glass Act's virtual display coming or going changes the
    /// screens too.
    func captureTargetChanged(_ target: HostCaptureTarget) {
        let previous = captureTarget
        captureTarget = target
        let screens = currentScreens()
        let virtual = virtualScreen(in: screens)
        let captures = target.windowID != 0 || target.sharedDisplayID != nil || target.virtualDisplayID != nil
        let moved = previous?.windowID != target.windowID || previous?.sharedDisplayID != target.sharedDisplayID
            || previous?.virtualDisplayID != target.virtualDisplayID
        if state.phase != .off, captures, moved {
            // The rule's re-apply (`wake`: the screens again, the exclusion asked again with a new token, the
            // pointer's hide renewed); the black stays up meanwhile, and a refusal lifts it (`unsupported`).
            send { $0.wake(screens, virtualDisplay: virtual, at: $1) }
        } else {
            send { $0.displaysChanged(screens, virtualDisplay: virtual, at: $1) }
        }
    }

    /// `ScreenLockMonitor`: locked, off console, or unlocked.
    func screenLockChanged(_ locked: Bool) {
        let reading = Self.reading(locked: locked)
        send { $0.screenLock(reading, at: $1) }
    }

    /// The Host typed at the lock screen (Auto-Unlock): the unlock that follows is the Viewer's, not someone's here,
    /// so the curtain stays.
    func remoteInputAtLockScreen() {
        send { state, now in
            state.remoteInputAtLockScreen(at: now)
            return []
        }
    }

    /// ⌃⌥⌘⎋, or "Lift Privacy Curtain Now": down for the rest of the session.
    func escapeHatch() {
        send { $0.escapeHatch(at: $1) }
    }

    /// Quit, a signal, or `willTerminate`: down now, synchronously, before anything else (the windows out, the pointer
    /// shown), and never up again in this process. Safe to call any number of times.
    func liftNow() {
        curtain.liftNow()
        watchdog.disarm()
        hotKey.unregister()
        localInput.stop()
        tickTimer?.invalidate()
        tickTimer = nil
        beatTimer?.invalidate()
        beatTimer = nil
        queued.removeAll()
        // The rule's quit (its lift and pointer repeat what was just done); only its lines are kept: no state goes
        // to a session that is ending with the process.
        for action in state.quit(at: Self.now()) {
            if case .line(let line) = action { log(line) }
        }
    }

    /// The curtain's windows, for All Screens' snapshots (`OverviewThumbnailer.excludedWindowIDs`).
    var excludedWindowIDs: Set<CGWindowID> {
        Self.actsForReal ? Set(curtain.windowIDs) : []
    }

    /// Auto-Unlock's typer, telling the curtain first (`remoteInputAtLockScreen`).
    func notingRemoteInput(_ typer: any UnlockPasswordTyping) -> any UnlockPasswordTyping {
        CurtainNotingPasswordTyper(inner: typer) { [weak self] in self?.remoteInputAtLockScreen() }
    }

    // MARK: CURTAIN_SET

    /// The Viewer's switch: the state answers it at once (the session echoes its seq); `active` follows through
    /// `sendCurtainState` once the exclusion is confirmed.
    private func curtainSet(_ set: DarkoCurtainSet, peer: DarkoPeer) -> DarkoCurtainState? {
        lastSeq = set.seq
        let allowed = peerAllowed(peer)
        let environment = Self.environment(recovered: recoveredByWatchdog)
        guard !applying else {
            // Never in practice (the session calls from its own message, not from inside an action): the answer
            // then follows through `sendCurtainState`.
            send { $0.update(environment, at: $1) }
            send { $0.set(enabled: set.enabled, hideCursor: set.hideLocalCursor, peerAllowed: allowed, at: $1) }
            return nil
        }
        answering = true
        answer = nil
        send { $0.update(environment, at: $1) }
        send { $0.set(enabled: set.enabled, hideCursor: set.hideLocalCursor, peerAllowed: allowed, at: $1) }
        answering = false
        defer { answer = nil }
        return answer ?? Self.wire(state.report, seq: set.seq)
    }

    /// A view-only key or an agent may not curtain: the peer's own word and the Host's (as Auto-Unlock asks).
    private func peerAllowed(_ peer: DarkoPeer) -> Bool {
        guard !peer.isAgent, !peer.isViewOnly, let controller else { return false }
        return controller.agentAccess.admit(agentInput: false) == nil
    }

    // MARK: The rule

    /// Applies `event`, then whatever its actions bring back, in order; then the timers, the watchdog, the hotkey
    /// and the input observer follow the phase.
    private func send(_ event: @escaping Event) {
        queued.append(event)
        guard !applying else { return }
        applying = true
        while !queued.isEmpty {
            let next = queued.removeFirst()
            perform(next(&state, Self.now()))
        }
        applying = false
        followPhase()
    }

    private func perform(_ actions: [CurtainPolicy.Action]) {
        for action in actions {
            switch action {
            case .requestExclusion(let token):
                requestExclusion(token: token)
            case .lock:
                lock()
            case .state(let report):
                publish(report)
            case .line(let line):
                log(line)
            case .prepare, .show, .drop, .lift, .pointer, .renewPointer, .hint:
                if Self.actsForReal {
                    curtain.perform(action)
                } else {
                    dryRun(action)
                }
            }
        }
    }

    private func dryRun(_ action: CurtainPolicy.Action) {
        switch action {
        case .prepare(let screens): log("Curtain (dry run): would cover \(screens.count) display(s)")
        case .show: log("Curtain (dry run): would go black")
        case .lift: log("Curtain (dry run): would lift")
        default: break
        }
    }

    /// Glass Act leaves every curtain window out of the capture; the answer goes back with `token`. One main-queue
    /// turn later, so the windows `prepare` just ordered in are on the window server's list.
    private func requestExclusion(token: UInt32) {
        guard Self.actsForReal else {
            send { $0.exclusionResult(ok: true, token: token, at: $1) }
            return
        }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard let controller = self.controller else {
                    self.send { $0.exclusionResult(ok: false, token: token, at: $1) }
                    return
                }
                let ids = Set(self.curtain.windowIDs)
                self.exclusionApplied = self.exclusionApplied || !ids.isEmpty
                controller.setCaptureExcludedWindows(ids) { [weak self] ok in
                    self?.send { $0.exclusionResult(ok: ok, token: token, at: $1) }
                }
            }
        }
    }

    /// Glass Act's lock (login.framework's, ⌃⌘Q as the fallback); its answer goes back as `lockCall`.
    private func lock() {
        guard Self.actsForReal else {
            log("Curtain (dry run): would lock this Mac")
            send { $0.lockCall(ok: false, at: $1) }
            return
        }
        guard let controller else {
            send { $0.lockCall(ok: false, at: $1) }
            return
        }
        controller.lockScreenNow { [weak self] ok in
            self?.send { $0.lockCall(ok: ok, at: $1) }
        }
    }

    private func publish(_ report: CurtainPolicy.Report) {
        statesPublished += 1
        let state = Self.wire(report, seq: lastSeq)
        if answering {
            answer = state
        } else {
            darko?.sendCurtainState(state)
        }
    }

    private func refreshEnvironment() {
        let environment = Self.environment(recovered: recoveredByWatchdog)
        send { $0.update(environment, at: $1) }
    }

    /// The timers, the watchdog, the hotkey, the input observer and the exclusion follow the phase.
    private func followPhase() {
        let up = state.phase == .up
        if up, !watchdog.armed {
            watchdog.arm()
            beatTimer = Self.commonTimer(every: CurtainPolicy.beat) { [weak self] in self?.watchdog.beat() }
            // "Since the last curtain": the next state no longer says the Host was restarted.
            if recoveredByWatchdog {
                recoveredByWatchdog = false
                refreshEnvironment()
            }
        } else if !up, watchdog.armed {
            watchdog.disarm()
            beatTimer?.invalidate()
            beatTimer = nil
        }
        if state.phase != .off {
            hotKey.register()
        } else {
            hotKey.unregister()
        }
        if up {
            localInput.start(keys: state.environment.keysObservable)
        } else {
            localInput.stop()
        }
        if state.pending, tickTimer == nil {
            tickTimer = Self.commonTimer(every: CurtainPolicy.tick) { [weak self] in self?.tick() }
        } else if !state.pending, let timer = tickTimer {
            timer.invalidate()
            tickTimer = nil
        }
        if state.phase == .off, exclusionApplied, let controller {
            exclusionApplied = false
            controller.setCaptureExcludedWindows([]) { _ in }
        }
    }

    private func tick() {
        send { $0.tick(at: $1) }
    }

    /// A main-run-loop timer in the common modes: it keeps firing while a menu is open or an alert is up (the
    /// watchdog's beat must, or an open status menu would read as a hang).
    private static func commonTimer(every seconds: Double, _ fire: @escaping @MainActor () -> Void) -> Timer {
        let timer = Timer(timeInterval: seconds, repeats: true) { _ in
            MainActor.assumeIsolated { fire() }
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    // MARK: Someone at the Mac

    private func localEvent(type: Int, keyCode: Int?, sourcePID: Int64?) {
        guard let kind = CurtainPolicy.localKind(eventType: type, keyCode: keyCode) else { return }
        // No source (a monitor event without its CGEvent) counts as the Host's own: never a lock on a guess.
        let own = sourcePID.map { CurtainPolicy.ownEvent(sourcePID: $0, ownPID: ownPID) } ?? true
        if own {
            // The Viewer's own input at the lock screen (a click into the password field, keys if they show).
            if state.mac == .locked { remoteInputAtLockScreen() }
            return
        }
        send { $0.local(kind, own: false, at: $1) }
    }

    // MARK: Screens

    private func screensChanged(wake: Bool) {
        let screens = currentScreens()
        let virtual = virtualScreen(in: screens)
        if wake {
            refreshEnvironment()
            send { $0.wake(screens, virtualDisplay: virtual, at: $1) }
        } else {
            send { $0.displaysChanged(screens, virtualDisplay: virtual, at: $1) }
        }
    }

    /// Every online display that mirrors no other (Glass Act's virtual display included), but the Aa stage.
    private func currentScreens() -> [UInt32] {
        CurtainPolicy.screens(Self.onlineDisplays(), stage: stageDisplayID())
    }

    /// Glass Act's virtual display, when it is one of the screens (status `virtualDisplay`).
    private func virtualScreen(in screens: [UInt32]) -> UInt32? {
        guard let virtual = captureTarget?.virtualDisplayID, screens.contains(virtual) else { return nil }
        return virtual
    }

    static func onlineDisplays() -> [CurtainPolicy.Display] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { id in
            let master = CGDisplayMirrorsDisplay(id)
            let bounds = CGDisplayBounds(id)
            return CurtainPolicy.Display(id: id, mirrors: master == kCGNullDirectDisplay ? nil : master,
                                         width: Double(bounds.width), height: Double(bounds.height))
        }
    }

    /// The lock monitor's reading as the rule's: off console apart from locked (only a local unlock from the lock
    /// screen itself can be the Viewer's Auto-Unlock).
    static func reading(locked: Bool) -> CurtainPolicy.Reading {
        guard locked else { return .unlocked }
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return .locked }
        let onConsole = (session["kCGSSessionOnConsoleKey"] as? NSNumber)?.boolValue
        return onConsole == false ? .offConsole : .locked
    }

    // MARK: Settings

    static func settings() -> CurtainPolicy.Settings {
        let defaults = UserDefaults.standard
        return CurtainPolicy.Settings(allowed: !isSandboxed && defaults.bool(forKey: allowKey),
                                      keysLock: defaults.bool(forKey: keysLockKey),
                                      lockOnLift: defaults.bool(forKey: lockOnLiftKey),
                                      escTriple: defaults.bool(forKey: escTripleKey))
    }

    static func environment(recovered: Bool) -> CurtainPolicy.Environment {
        CurtainPolicy.Environment(actsForReal: actsForReal, screenRecording: CGPreflightScreenCaptureAccess(),
                                  keysObservable: AXIsProcessTrusted(),
                                  cursorHideAvailable: PointerCalls.live.setsCursorInBackground != nil,
                                  recoveredByWatchdog: recovered, refusedUnderDebugger: CurtainDebug.refusesCurtain)
    }

    private func toggle(_ key: String) {
        UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: key), forKey: key)
        let settings = Self.settings()
        send { $0.configure(settings, at: $1) }
    }

    /// Seconds on a clock that keeps counting while the Mac sleeps (a session that ended in the sleep is past its
    /// grace at the wake).
    nonisolated static func now() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
    }

    // MARK: Status menu

    /// The curtain's lines for the status menu: what it is doing, "Lift Privacy Curtain Now" while it is up, and its
    /// settings.
    func menuItems() -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        if let status = menuStatus {
            let line = NSMenuItem(title: status.title, action: nil, keyEquivalent: "")
            line.image = NSImage(systemSymbolName: status.symbol, accessibilityDescription: nil)
            line.subtitle = status.detail
            items.append(line)
        }
        if state.phase != .off {
            let lift = ActionMenuItem(title: "Lift Privacy Curtain Now") { [weak self] in self?.escapeHatch() }
            lift.toolTip = "Lights this Mac’s screen for the rest of the session (as Control-Option-Command-Escape)."
            items.append(lift)
        }

        let submenu = NSMenu(title: "Privacy Curtain")
        let settings = state.settings
        if Self.isSandboxed {
            submenu.addItem(NSMenuItem(title: "Not Available in This Build", action: nil, keyEquivalent: ""))
        } else {
            let allow = ActionMenuItem(title: "Allow Privacy Curtain", isOn: settings.allowed) { [weak self] in
                self?.toggle(HostCurtain.allowKey)
            }
            allow.toolTip = "Lets a viewer black out this Mac’s screens while it uses them. The viewer still sees them."
            submenu.addItem(allow)
        }
        submenu.addItem(.separator())
        let keysLock = ActionMenuItem(title: "A Key or Click Here Locks This Mac", isOn: settings.keysLock) {
            [weak self] in self?.toggle(HostCurtain.keysLockKey)
        }
        keysLock.toolTip = "While the curtain is up, someone using this Mac’s own keyboard or mouse locks it."
        submenu.addItem(keysLock)
        let lockOnLift = ActionMenuItem(title: "Lock This Mac When the Curtain Lifts", isOn: settings.lockOnLift) {
            [weak self] in self?.toggle(HostCurtain.lockOnLiftKey)
        }
        lockOnLift.toolTip = "When the viewer leaves, this Mac locks before its screen lights up again."
        submenu.addItem(lockOnLift)
        let escTriple = ActionMenuItem(title: "Esc ×3 Lifts the Curtain", isOn: settings.escTriple) { [weak self] in
            self?.toggle(HostCurtain.escTripleKey)
        }
        escTriple.toolTip = "Off by default: anyone here could reveal what the viewer is doing. Control-Option-"
            + "Command-Escape always lifts it."
        submenu.addItem(escTriple)

        let parent = NSMenuItem(title: "Privacy Curtain", action: nil, keyEquivalent: "")
        parent.image = NSImage(systemSymbolName: "eye.slash", accessibilityDescription: nil)
        parent.submenu = submenu
        items.append(parent)
        return items
    }

    /// One line while the curtain is doing something (nil: nothing to say).
    private var menuStatus: (title: String, detail: String, symbol: String)? {
        let screens = state.covered.count
        let displays = "\(screens) display\(screens == 1 ? "" : "s")"
        switch state.status {
        case .active, .virtualDisplay:
            return ("Privacy Curtain: On", "This Mac’s screen is black; the viewer sees it as usual (\(displays))",
                    "eye.slash")
        case .locked:
            return ("Privacy Curtain: On (Locked)", "The lock screen shows above the curtain", "lock")
        case .liftPending:
            return ("Privacy Curtain: Lifting Soon", state.settings.lockOnLift
                        ? "The viewer left: this Mac locks, then its screen lights up"
                        : "The viewer left: the screen lights up unless it comes back", "eye.slash")
        case .takenBack:
            return ("Privacy Curtain: Lifted Here", "Down for the rest of this session", "eye")
        case .unsupported:
            return ("Privacy Curtain: Not Available", "The capture couldn’t leave the curtain out", "exclamationmark.triangle")
        case .noPermission:
            return ("Privacy Curtain: Needs Screen Recording", "Allow Screen Recording for Darko Host",
                    "exclamationmark.triangle")
        case .notAllowed:
            return ("Privacy Curtain: Not for This Viewer", "View-only keys and agents can’t curtain this Mac", "eye")
        case .off, .disabledOnHost:
            return nil
        }
    }

    // MARK: SillPrivacyCurtain ⇄ DarkoCore

    static func wire(_ report: CurtainPolicy.Report, seq: UInt16) -> DarkoCurtainState {
        DarkoCurtainState(seq: seq, active: report.active, status: wireStatus(report.status),
                          flags: DarkoCurtainFlags(rawValue: report.flags.rawValue), epoch: report.epoch,
                          screens: report.screens)
    }

    static func wireStatus(_ status: CurtainPolicy.Status) -> DarkoCurtainStatus {
        switch status {
        case .off: .off
        case .active: .active
        case .noPermission: .noPermission
        case .locked: .locked
        case .unsupported: .unsupported
        case .virtualDisplay: .virtualDisplay
        case .takenBack: .takenBack
        case .disabledOnHost: .disabledOnHost
        case .notAllowed: .notAllowed
        case .liftPending: .liftPending
        }
    }
}

// MARK: - Auto-Unlock's typer

/// Auto-Unlock's password typer, telling the curtain first that the Host is typing at the lock screen.
final class CurtainNotingPasswordTyper: UnlockPasswordTyping {
    private let inner: any UnlockPasswordTyping
    private let noted: @MainActor () -> Void

    init(inner: any UnlockPasswordTyping, noted: @escaping @MainActor () -> Void) {
        self.inner = inner
        self.noted = noted
    }

    @MainActor
    func type(password: [UInt8]) {
        noted()
        inner.type(password: password)
    }
}

// MARK: - Local input

/// Someone at the Mac, while the curtain is up: a listen-only event tap at the session level when keys can be
/// observed (Accessibility), else a global NSEvent monitor (clicks and moves only). Each event goes out as its type
/// (`CGEventType`'s number), Escape's key code, and its source process (`kCGEventSourceUnixProcessID`), never a
/// character.
@MainActor
private final class LocalInputObserver {
    var onEvent: (@MainActor (_ type: Int, _ keyCode: Int?, _ sourcePID: Int64?) -> Void)?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var monitor: Any?
    private var observingKeys = false

    private var running: Bool { tap != nil || monitor != nil }

    func start(keys: Bool) {
        if running, keys == observingKeys { return }
        stop()
        observingKeys = keys
        if keys, startTap() { return }
        startMonitor()
    }

    func stop() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil
        source = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    fileprivate func received(type: Int, keyCode: Int?, sourcePID: Int64?) {
        onEvent?(type, keyCode, sourcePID)
    }

    /// The tap stopped (it took too long, or user input switched it off): on again.
    fileprivate func reenable() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
    }

    private func startTap() -> Bool {
        let mask = CurtainPolicy.watchedEventTypes.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1)) }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let observer = Unmanaged<LocalInputObserver>.fromOpaque(refcon).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    MainActor.assumeIsolated { observer.reenable() }
                    return Unmanaged.passUnretained(event)
                }
                let kind = Int(type.rawValue)
                let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
                let sourcePID = event.getIntegerValueField(.eventSourceUnixProcessID)
                // The tap's source is on the main run loop: this runs on the main thread.
                MainActor.assumeIsolated { observer.received(type: kind, keyCode: keyCode, sourcePID: sourcePID) }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return false
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.source = source
        return true
    }

    private func startMonitor() {
        let mask: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .mouseMoved,
                                           .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel]
        monitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            let type = Int(event.type.rawValue)
            let keyCode = event.type == .keyDown ? Int(event.keyCode) : nil
            let sourcePID = event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID)
            MainActor.assumeIsolated { self?.received(type: type, keyCode: keyCode, sourcePID: sourcePID) }
        }
    }
}

// MARK: - The ⌃⌥⌘⎋ hotkey

/// 'DKCT': this hotkey's signature among the app's.
private let escapeHatchSignature: OSType = 0x444B_4354

/// ⌃⌥⌘⎋ through Carbon's `RegisterEventHotKey`: delivered to the Host in the background, with no permission (no
/// Accessibility, no Input Monitoring). Registered only while the curtain is up or on its way, so the combination is
/// left to other apps otherwise.
@MainActor
private final class EscapeHatchHotKey {
    var onPress: (@MainActor () -> Void)?
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?

    func register() {
        guard hotKey == nil else { return }
        if handler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            var installed: EventHandlerRef?
            let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                var id = EventHotKeyID()
                let read = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                             EventParamType(typeEventHotKeyID), nil,
                                             MemoryLayout<EventHotKeyID>.size, nil, &id)
                guard read == OSStatus(noErr), id.signature == escapeHatchSignature else {
                    return OSStatus(eventNotHandledErr)
                }
                let owner = Unmanaged<EscapeHatchHotKey>.fromOpaque(userData).takeUnretainedValue()
                // Carbon delivers application-target events on the main thread.
                MainActor.assumeIsolated { owner.onPress?() }
                return OSStatus(noErr)
            }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &installed)
            guard status == OSStatus(noErr) else { return }
            handler = installed
        }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(kVK_Escape), UInt32(cmdKey | optionKey | controlKey),
                                         EventHotKeyID(signature: escapeHatchSignature, id: 1),
                                         GetApplicationEventTarget(), 0, &ref)
        if status == OSStatus(noErr) { hotKey = ref }
    }

    func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
    }
}
