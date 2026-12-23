// Darko Host: the Privacy Curtain, the app's glue (MIT). SillDerived's `SillPrivacyCurtain` (Apache-2.0) has the rule
// (`CurtainPolicy.State`: events in, actions out), the black windows, the pointer and the hang watchdog; DarkoEngine's
// `DarkoHostSession` carries `CURTAIN_SET` / `CURTAIN_STATE` and never links SillDerived.
//
// The screen is never left black: `liftNow` runs first at Quit and on the signals, a hung main thread ends the Host
// (`CurtainWatchdog`), and the window server takes a dead process's windows with it. Nor, with "Lock This Mac When the
// Curtain Lifts", is an unlocked Mac left behind it: each of those locks first. Gamma and ColorSync are never touched.

import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import DarkoAudioHost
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
    /// How long the local moves after the stage's own cursor warp are the Host's (`hostWarpedCursor`), seconds.
    static let ownWarpWindow: Double = 0.25

    /// Inside the `.app`, not under XCTest, not `--synthetic`; otherwise a dry run that only logs (flags.dryRun).
    nonisolated static let actsForReal = CurtainPolicy.actsForReal(
        bundled: Bundle.main.bundleURL.pathExtension == "app",
        synthetic: ProcessInfo.processInfo.arguments.contains("--synthetic"),
        underXCTest: CurtainPolicy.underXCTest(environment: ProcessInfo.processInfo.environment))
    nonisolated static let logger = Logger(subsystem: "app.darko-display.host", category: "curtain")
    /// How long Quit and the signals wait for the lock they ask to show before the curtain lifts (the per-window Aa
    /// restore's 3 s watchdog runs meanwhile).
    static let quitLockWait: Double = 1.5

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
    /// Until then (`now()` seconds), a local move is the stage's own cursor warp, not someone at the Mac.
    private var ownWarpUntil: Double = -.infinity

    private typealias Event = (inout CurtainPolicy.State, Double) -> [CurtainPolicy.Action]

    init() {
        UserDefaults.standard.register(defaults: [Self.allowKey: true, Self.keysLockKey: true,
                                                  Self.lockOnLiftKey: true, Self.escTripleKey: false])
        let recovered = CurtainPolicy.followsWatchdog(record: CurtainWatchdog.lastReopen(),
                                                      now: Date().timeIntervalSince1970)
        recoveredByWatchdog = recovered
        let logger = Self.logger
        // The watchdog locks this Mac before its `_exit` with "Lock This Mac When the Curtain Lifts" (`locksOnEnd`,
        // kept current by `followPhase`): the black goes with the process, an unlocked Mac must not be what's left.
        watchdog = CurtainWatchdog(mode: Self.actsForReal ? .real(bundlePath: Bundle.main.bundlePath) : .dry,
                                   hooks: CurtainWatchdog.Hooks(log: { line in
                                       logger.fault("\(line, privacy: .public)")
                                   }, lock: { wait in CurtainScreenLock.lockNow(waitingUpTo: wait) }))
        state = CurtainPolicy.State(settings: Self.settings(), environment: Self.environment(recovered: recovered))
    }

    /// Wires the curtain to the session and the Host. Main, once (`DarkoHostExtension.hostDidLaunch`); nothing shows
    /// until a Viewer asks. `lockState`: `ScreenLockMonitor.state` as it started (its `onStateChange` follows).
    func start(controller: HostController, darko: DarkoHostSession, lockState: DarkoAudioHost.ScreenLockState,
               stageDisplayID: @escaping @MainActor () -> CGDirectDisplayID?,
               log: @escaping @MainActor (String) -> Void) {
        guard !started else { return }
        started = true
        self.controller = controller
        self.darko = darko
        self.stageDisplayID = stageDisplayID
        self.log = log
        curtain.pointer.log = log
        hotKey.log = log
        if recoveredByWatchdog { log(CurtainPolicy.Words.reopened) }
        if !Self.actsForReal { log("Curtain: dry run (not the .app, under XCTest or --synthetic): nothing goes black") }
        if Self.actsForReal, CurtainDebug.isDebugBuild { log(Self.debugAlphaLine) }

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
        let (screens, bounds, virtual) = currentScreens()
        let reading = Self.reading(lockState)
        send { $0.displaysChanged(screens, bounds: bounds, virtualDisplay: virtual, at: $1) }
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
        if statesPublished == before { darko?.sendCurtainState(stamped(state.report)) }
    }

    /// What capture shows changed (Glass Act: "Re-check after `captureTargetChanged`"). A capture that runs now raises a
    /// curtain that waited for one (asked while nothing was captured yet: the Viewer's window still to be picked, a
    /// display still being listed); another target (or a capture that only now started) re-confirms the exclusion of
    /// one up or on its way, the black staying up meanwhile and a refusal lifting it; Glass Act's virtual display
    /// coming or going changes the screens too.
    func captureTargetChanged(_ target: HostCaptureTarget) {
        let previous = captureTarget
        captureTarget = target
        let (screens, bounds, virtual) = currentScreens()
        // `sharedDisplayID` is nil while nothing is captured (Glass Act's `lastFilter`), so a start or a stop is a move.
        let captures = target.windowID != 0 || target.sharedDisplayID != nil || target.virtualDisplayID != nil
        let moved = previous?.windowID != target.windowID || previous?.sharedDisplayID != target.sharedDisplayID
            || previous?.virtualDisplayID != target.virtualDisplayID
        send { $0.captureChanged(screens, bounds: bounds, virtualDisplay: virtual, capturing: captures, moved: moved,
                                 at: $1) }
    }

    /// `ScreenLockMonitor.onStateChange`: locked, off console, or unlocked.
    func screenLockChanged(_ lockState: DarkoAudioHost.ScreenLockState) {
        let reading = Self.reading(lockState)
        send { $0.screenLock(reading, at: $1) }
    }

    /// The Viewer's input reached the lock screen (Glass Act's `onRemoteInputWhileLocked`: a key, typed text, the
    /// password typed by hand included, which Secure Event Input hides from the tap; never a move), or Auto-Unlock
    /// typed there: the unlock that follows is the Viewer's, not someone's here, so the curtain stays. `kind`: what the
    /// tap saw of the Host's own posted input; the rule counts only keys (a pointer move or a click over the lock
    /// screen never makes the owner's Touch ID unlock the Viewer's).
    func remoteInputAtLockScreen(_ kind: CurtainPolicy.Local = .key) {
        send { state, now in
            state.remoteInputAtLockScreen(kind, at: now)
            return []
        }
    }

    /// Glass Act's `onCaptureExclusionLost`: a reconcile of its own (a recovered stream, a filter rebuilt) found the
    /// running capture can't leave the curtain's windows out, so the Viewer would see them (black). The rule hears it
    /// as a refusal of a re-applied exclusion, answered at once (Glass Act just gave its word on this capture): in
    /// session down, `unsupported` (the Viewer may ask again); while the session's end is pending, held up (no Viewer
    /// to see black) to lift by its rule. A request of the curtain's own in flight decides instead.
    func captureExclusionLost() {
        // Held already (refused, the session's end pending): nothing new to say.
        guard state.phase != .off, !state.awaitingExclusion, !(state.sessionEnding && state.unsupported) else { return }
        log("Curtain: the capture stopped leaving the curtain out")
        let (screens, bounds, virtual) = currentScreens()
        send { state, now in
            // The re-apply (a new token, as for a capture that moved), its request answered here, not asked of
            // Glass Act.
            var out = state.captureChanged(screens, bounds: bounds, virtualDisplay: virtual, capturing: true, moved: true,
                                           at: now)
            out.removeAll { action in
                if case .requestExclusion = action { return true }
                return false
            }
            guard state.awaitingExclusion else { return out }
            let token = state.exclusionToken
            return out + state.exclusionResult(ok: false, token: token, captureRunning: true, at: now)
        }
    }

    /// Per-window Aa's stage is about to warp the cursor home (`MacWindowAaResizer.onWarp`): the moves that follow
    /// for `ownWarpWindow` are the Host's own, never someone at the Mac.
    func hostWarpedCursor() {
        ownWarpUntil = Self.now() + Self.ownWarpWindow
    }

    /// The connected peer was demoted to View Only (Glass Act's approvals changed: `agentAccess` denies its plain
    /// input): it may curtain no longer. Connected, the curtain goes down and says `notAllowed`, as a `CURTAIN_SET`
    /// from a view-only key would; with the session's end pending, only the peer's word changes and the curtain lifts
    /// by its rule (the grace, then "Lock This Mac When the Curtain Lifts"). Nothing to do for a peer that never had
    /// one (no state goes out unasked).
    func peerDemotedToViewOnly() {
        guard state.peerAllowed, state.phase != .off || state.wanted || state.awaitingCapture else { return }
        log("Curtain: the viewer is now view only; it can’t keep this Mac curtained")
        send { state, now in
            let (wanted, hideCursor) = (state.wanted, state.hideCursor)
            return state.set(enabled: wanted, hideCursor: hideCursor, peerAllowed: false, at: now)
        }
    }

    /// ⌃⌥⌘⎋, or "Lift Privacy Curtain Now": down for the rest of the session.
    func escapeHatch() {
        send { $0.escapeHatch(at: $1) }
    }

    /// Quit, a signal, or `willTerminate`: down now, synchronously, before anything else (the windows out, the pointer
    /// shown), and never up again in this process. Dark on a Mac not locked, with "Lock This Mac When the Curtain
    /// Lifts": this Mac is locked first, synchronously (`CurtainScreenLock`, its showing awaited `quitLockWait` at
    /// most), so the lift never bares an unlocked Mac. Safe to call any number of times (only the first locks).
    func liftNow() {
        // The rule's quit first: whether a lock comes before the lift. Its lift and pointer are done here, after the
        // lock; only its lines are kept besides: no state goes to a session that is ending with the process.
        let actions = state.quit(at: Self.now())
        for action in actions {
            switch action {
            case .line(let line): log(line)
            case .lock: lockBeforeQuit()
            default: break
            }
        }
        curtain.liftNow()
        watchdog.disarm()
        hotKey.unregister()
        localInput.stop()
        tickTimer?.invalidate()
        tickTimer = nil
        beatTimer?.invalidate()
        beatTimer = nil
        queued.removeAll()
    }

    /// Quit's and the signals' lock, synchronously on the main thread: no answer could come back through the run loop
    /// before the process ends.
    private func lockBeforeQuit() {
        guard Self.actsForReal else {
            log("Curtain (dry run): would lock this Mac before the curtain lifts")
            return
        }
        let locked = CurtainScreenLock.lockNow(waitingUpTo: Self.quitLockWait)
        log(locked ? "Curtain: this Mac is locked; the curtain lifts under the lock screen."
                   : "Curtain: this Mac didn’t show its lock within \(Self.quitLockWait) s; the curtain lifts as Darko Host quits.")
    }

    /// The curtain's windows, for All Screens' snapshots (`OverviewThumbnailer.excludedWindowIDs`).
    var excludedWindowIDs: Set<CGWindowID> {
        Self.actsForReal ? Set(curtain.windowIDs) : []
    }

    /// Auto-Unlock's typer, telling the curtain first (`remoteInputAtLockScreen`).
    func notingRemoteInput(_ typer: @escaping @MainActor ([UInt8]) -> Void) -> @MainActor ([UInt8]) -> Void {
        { [weak self] password in
            self?.remoteInputAtLockScreen()
            typer(password)
        }
    }

    // MARK: CURTAIN_SET

    /// The Viewer's switch: the state answers it at once (the session echoes its seq); `active` follows through
    /// `sendCurtainState` once the exclusion is confirmed.
    private func curtainSet(_ set: DarkoCurtainSet, peer: DarkoPeer) -> DarkoCurtainState {
        lastSeq = set.seq
        let allowed = peerAllowed(peer)
        let environment = Self.environment(recovered: recoveredByWatchdog)
        answering = true
        answer = nil
        send { $0.update(environment, at: $1) }
        send { $0.set(enabled: set.enabled, hideCursor: set.hideLocalCursor, peerAllowed: allowed, at: $1) }
        answering = false
        defer { answer = nil }
        return answer ?? stamped(state.report)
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
    ///
    /// Glass Act refuses a set while no capture runs (there is no filter to confirm it in yet), which is only "not
    /// yet": the answer says whether one ran as it came (`captureRunning`, read then: Glass Act answers that at once),
    /// so the rule waits for capture to start (`captureTargetChanged`) instead of reporting `unsupported` for the
    /// session. A refusal with capture running (the system picker's filter, say) is the real one.
    private func requestExclusion(token: UInt32) {
        guard Self.actsForReal else {
            send { $0.exclusionResult(ok: true, token: token, at: $1) }
            return
        }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard let controller = self.controller else {
                    self.send { $0.exclusionResult(ok: false, token: token, captureRunning: true, at: $1) }
                    return
                }
                let ids = Set(self.curtain.windowIDs)
                self.exclusionApplied = self.exclusionApplied || !ids.isEmpty
                controller.setCaptureExcludedWindows(ids) { [weak self, weak controller] ok in
                    let captureRunning = controller?.isRunning ?? true
                    self?.send { $0.exclusionResult(ok: ok, token: token, captureRunning: captureRunning, at: $1) }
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

    private func publish(_ report: DarkoCurtainState) {
        statesPublished += 1
        if answering {
            answer = stamped(report)
        } else {
            darko?.sendCurtainState(stamped(report))
        }
    }

    /// The rule's report as the answer to the last `CURTAIN_SET`.
    private func stamped(_ report: DarkoCurtainState) -> DarkoCurtainState {
        var state = report
        state.seq = lastSeq
        return state
    }

    private func refreshEnvironment() {
        let environment = Self.environment(recovered: recoveredByWatchdog)
        send { $0.update(environment, at: $1) }
    }

    /// The timers, the watchdog, the hotkey, the input observer and the exclusion follow the phase.
    private func followPhase() {
        let up = state.phase == .up
        if up, !watchdog.armed {
            watchdog.arm(locksOnEnd: state.settings.lockOnLift)
            if Self.actsForReal, CurtainDebug.isDebugBuild { log(Self.debugAlphaLine) }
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
        if watchdog.armed, watchdog.locksOnEnd != state.settings.lockOnLift {
            watchdog.setLocksOnEnd(state.settings.lockOnLift)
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
            // The Viewer's own input at the lock screen: its keys if they show (the rule ignores its pointer's moves
            // and clicks, which never unlock: Glass Act's `onRemoteInputWhileLocked` tells its typing).
            if state.mac == .locked { remoteInputAtLockScreen(kind) }
            return
        }
        // The stage's own cursor warp (and what the window server makes of it): no one here moved the mouse.
        if kind == .move, Self.now() < ownWarpUntil { return }
        send { $0.local(kind, own: false, at: $1) }
    }

    // MARK: Screens

    private func screensChanged(wake: Bool) {
        let (screens, bounds, virtual) = currentScreens()
        if wake {
            refreshEnvironment()
            send { $0.wake(screens, bounds: bounds, virtualDisplay: virtual, at: $1) }
        } else {
            send { $0.displaysChanged(screens, bounds: bounds, virtualDisplay: virtual, at: $1) }
        }
    }

    /// Every online display that mirrors no other, except the Aa stage; each one's bounds now (current as soon as the
    /// reconfiguration callback runs: a display resized under the same ID has its window re-framed); and Glass Act's
    /// virtual display when it is one of them (status `virtualDisplay`).
    private func currentScreens() -> (screens: [UInt32], bounds: [UInt32: CGRect], virtual: UInt32?) {
        let displays = onlineDisplayIDs().map { id in
            let master = CGDisplayMirrorsDisplay(id)
            return CurtainPolicy.Display(id: id, mirrors: master == kCGNullDirectDisplay ? nil : master,
                                         bounds: CGDisplayBounds(id))
        }
        let screens = CurtainPolicy.screens(displays, stage: stageDisplayID())
        let virtual = captureTarget?.virtualDisplayID.flatMap { screens.contains($0) ? $0 : nil }
        return (screens, CurtainPolicy.bounds(displays, of: screens), virtual)
    }

    /// The lock monitor's reading (`ScreenLockMonitor.state`, the session dictionary's) as the rule's: off console
    /// apart from locked (only an unlock from the lock screen itself can be the Viewer's).
    static func reading(_ lockState: DarkoAudioHost.ScreenLockState) -> CurtainPolicy.Reading {
        switch lockState {
        case .unlocked: .unlocked
        case .locked: .locked
        case .offConsole: .offConsole
        }
    }

    // MARK: Settings

    static func settings() -> CurtainPolicy.Settings {
        let defaults = UserDefaults.standard
        return CurtainPolicy.Settings(allowed: defaults.bool(forKey: allowKey),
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

    /// A DEBUG build's curtain lets this Mac's screen show through: never mistaken for a private one.
    static var debugAlphaLine: String {
        "Curtain (DEBUG build): the curtain is see-through (alpha \(CurtainPolicy.debugAlpha)) so a developer is never "
            + "locked out; this Mac’s screen stays readable. Use a Release build for a private curtain."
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
            items.append(ActionMenuItem(status.title, symbol: status.symbol, subtitle: status.detail))
        }
        if state.phase != .off {
            items.append(ActionMenuItem(
                "Lift Privacy Curtain Now",
                toolTip: "Lights this Mac’s screen for the rest of the session (as Control-Option-Command-Escape).") {
                    [weak self] in self?.escapeHatch()
                })
        }

        func setting(_ title: String, _ key: String, isOn: Bool, _ toolTip: String) -> NSMenuItem {
            ActionMenuItem(title, toolTip: toolTip, isOn: isOn) { [weak self] in self?.toggle(key) }
        }
        let settings = state.settings
        let submenu = NSMenu(title: "Privacy Curtain")
        submenu.items = [
            setting("Allow Privacy Curtain", Self.allowKey, isOn: settings.allowed,
                    "Lets a viewer black out this Mac’s screens while it uses them. The viewer still sees them."),
            .separator(),
            setting("A Key or Click Here Locks This Mac", Self.keysLockKey, isOn: settings.keysLock,
                    "While the curtain is up, someone using this Mac’s own keyboard or mouse locks it."),
            setting("Lock This Mac When the Curtain Lifts", Self.lockOnLiftKey, isOn: settings.lockOnLift,
                    "When the viewer leaves, this Mac locks before its screen lights up again."),
            setting("Esc ×3 Lifts the Curtain", Self.escTripleKey, isOn: settings.escTriple,
                    "Off by default: anyone here could reveal what the viewer is doing. Control-Option-Command-Escape "
                        + "always lifts it."),
        ]
        let parent = ActionMenuItem("Privacy Curtain", symbol: "eye.slash")
        parent.submenu = submenu
        items.append(parent)
        return items
    }

    /// One line while the curtain is doing something (nil: nothing to say).
    private var menuStatus: (title: String, detail: String, symbol: String)? {
        // The screens that show black (one just added waits for its exclusion first).
        let screens = Int(state.report.screens)
        let displays = "\(screens) display\(screens == 1 ? "" : "s")"
        if state.awaitingCapture {
            return ("Privacy Curtain: Waiting", "Goes up once Darko Host is sharing (a window still to be picked, say)",
                    "hourglass")
        }
        switch state.status {
        case .active, .virtualDisplay:
            if Self.actsForReal, CurtainDebug.isDebugBuild {
                return ("Privacy Curtain: On (DEBUG, See-Through)",
                        "Dimmed to \(Int(CurtainPolicy.debugAlpha * 100)) %, not private (\(displays))", "eye.slash")
            }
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
    /// Where a registration that fails is said (once per failure, not at every try).
    var log: (@MainActor (String) -> Void)?
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    /// The last failure said, so a retry that fails the same way says nothing new.
    private var lastFailure: String?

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
            guard status == OSStatus(noErr) else {
                failed("its event handler couldn’t be installed (OSStatus \(status))")
                return
            }
            handler = installed
        }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(kVK_Escape), UInt32(cmdKey | optionKey | controlKey),
                                         EventHotKeyID(signature: escapeHatchSignature, id: 1),
                                         GetApplicationEventTarget(), 0, &ref)
        guard status == OSStatus(noErr), let ref else {
            // eventHotKeyExistsErr (-9878): another app holds the combination.
            failed("RegisterEventHotKey answered OSStatus \(status)"
                   + (status == OSStatus(eventHotKeyExistsErr) ? " (another app holds this shortcut)" : ""))
            return
        }
        hotKey = ref
        if lastFailure != nil {
            lastFailure = nil
            log?("Curtain: Control-Option-Command-Escape is registered again.")
        }
    }

    private func failed(_ why: String) {
        guard why != lastFailure else { return }
        lastFailure = why
        log?("Curtain: couldn’t register Control-Option-Command-Escape (\(why)); someone at this Mac can still lift the "
             + "curtain with Control-Command-Q (lock) or the status menu’s Lift Privacy Curtain Now.")
    }

    func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
    }
}
