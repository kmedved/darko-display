// Darko Host: per-window Aa (extras blueprint §4), the app's glue (MIT). SillDerived's orchestrator
// (`SillWindowResize.MacWindowAaResizer`, Apache-2.0) sizes the shared window; DarkoEngine's `DarkoHostSession` carries
// `WINDOW_AA_SET` / `WINDOW_AA_STATE` / `WINDOW_AA_CAPS` and never links SillDerived. This file is the only place
// both sets of types meet, so every name both modules define (`WindowAaStatus`, `WindowAaFlags`) is module-qualified.
//
// Crash safety: the ledger's stranded windows go back first thing at launch (`recoverAtLaunch`), the app's Quit puts
// every window back (`WindowAaShutdown.releaseForQuit`, from `NSApplication.willTerminateNotification`), and SIGINT,
// SIGTERM and SIGHUP do the same before exiting (`WindowAaShutdown.install`). Both lift the Privacy Curtain first
// (`recoverAndArmShutdown(beforeRestore:)`).
//
// View Only: a view-only key makes no window changes (Glass Act's `AgentAccess`), so its `WINDOW_AA_SET` is refused
// (`mayResize`), and a peer demoted mid-session has every window put back (`peerDemotedToViewOnly`).
//
// Full screen: a window full screen when sharing stops stays pending (and in the ledger) until it leaves full screen;
// leaving it is a Space change, after which every pending way back is tried again (`spaceChanged`).

import AppKit
import CoreGraphics
import DarkoCore
import DarkoHostEngine
import Foundation
import SillWindowResize

@MainActor
final class HostWindowAa {
    /// "Per-Window Aa on a Separate Display" (default on): the stage when it can be used, else in place.
    static let preferStageKey = "darko.host.windowAaStage"

    let stageBridge: StageDisplayBridge
    let resizer: MacWindowAaResizer
    /// What launch recovery did with the ledger's entries (the status menu says so once).
    private(set) var recovered: [WindowLedgerRecovery] = []
    private var shutdown: WindowAaShutdown?
    private weak var darko: DarkoHostSession?
    private weak var controls: (any HostControls)?
    private var observers: [any NSObjectProtocol] = []
    private var workspaceObservers: [any NSObjectProtocol] = []
    /// A retry after a Space change, waiting out the full-screen animation.
    private var spaceRetry: Task<Void, Never>?
    /// How long after a Space change the pending ways back are tried again (a window leaving full screen is off the
    /// window list while it animates).
    static let spaceRetryDelay: Duration = .milliseconds(1500)
    /// The resizer's async work, one after another (a request, a capture change), in arrival order.
    private var tail: Task<Void, Never>?
    /// `WINDOW_AA_SET`s handed to the resizer and not yet answered.
    private var applying = 0
    private let log: @MainActor (String) -> Void
    /// The connected peer may change windows now (not View Only), as Glass Act's `agentAccess` says
    /// (`DarkoHostExtension` sets it at launch). Fails closed until then.
    var mayResize: @MainActor () -> Bool = { false }

    init(log: @escaping @MainActor (String) -> Void) {
        self.log = log
        UserDefaults.standard.register(defaults: [Self.preferStageKey: true])
        stageBridge = StageDisplayBridge()
        resizer = MacWindowAaResizer(store: WindowLedgerStore(log: log), stageProvider: stageBridge,
                                     preferStage: UserDefaults.standard.bool(forKey: Self.preferStageKey), log: log)
    }

    // MARK: Launch and quit

    /// First thing at launch, before anything can move a window: what a crash left moved goes back
    /// (`WindowLedgerStore.recoverAtLaunch`). Then the Quit and signal paths are armed. `beforeRestore` runs first in
    /// both, synchronously, before the windows go back (which can take up to the shutdown's 3 s watchdog): the Privacy
    /// Curtain's `HostCurtain.liftNow`, so the screen is lit whatever the restore does.
    func recoverAndArmShutdown(beforeRestore: @escaping @MainActor () -> Void = {}) {
        recovered = resizer.recoverAtLaunch()
        if !recovered.isEmpty { log("Per-window Aa: \(recovered.count) window(s) from the last run looked at") }
        let resizer = resizer
        let shutdown = WindowAaShutdown(log: log) {
            beforeRestore()
            _ = resizer.restoreAll()
        }
        shutdown.install()
        self.shutdown = shutdown
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.shutdown?.releaseForQuit() }
        })
        // A stage display the window server tore down (sleep, display arbitration).
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.screenParametersChanged() }
        })
        // A window leaving full screen changes Space: a way back held for it (or for anything else) is tried again.
        workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.spaceChanged() }
        })
    }

    /// The session to report to and the Host to ask (`sharedWindowGeometryChanged`). Installs the session's
    /// `onWindowAaSet`. Main, once (`DarkoHostBridge.launch`).
    func attach(darko: DarkoHostSession, controls: any HostControls) {
        self.darko = darko
        self.controls = controls
        darko.onWindowAaSet = { [weak self] set in
            await self?.apply(set) ?? HostWindowAa.answer(set, status: .refused)
        }
        refreshCaps()
    }

    // MARK: Requests

    /// One `WINDOW_AA_SET` (the session already checked it is for the shared window): sized by the resizer, then the
    /// Host re-reads the window's frame so capture and input follow it.
    func apply(_ set: DarkoWindowAaSet) async -> DarkoWindowAaState {
        // A View Only key changes no window (one demoted meanwhile is put back by `peerDemotedToViewOnly`).
        guard mayResize() else { return Self.answer(set, status: .refused) }
        let request = Self.request(set)
        applying += 1
        let result = await serially { [resizer] in await resizer.apply(request) }
        applying -= 1
        controls?.sharedWindowGeometryChanged()
        refreshCaps()
        // Demoted while it was sized: `peerDemotedToViewOnly` puts it back behind this; never reported applied.
        guard mayResize() else { return Self.answer(set, status: .refused) }
        return Self.state(result)
    }

    // MARK: Events

    /// What capture shows changed (`DarkoHostBridge.captureTargetChanged`): Glass Act's own virtual display first
    /// (the stage goes at once when it arrives), then every window but the shared one goes back.
    func captureTargetChanged(_ target: HostCaptureTarget) {
        let virtualActive = target.virtualDisplayID != nil
        stageBridge.hostVirtualDisplayActive = virtualActive
        report(resizer.hostVirtualDisplayChanged(active: virtualActive))
        let windowID = CGWindowID(target.windowID)
        Task { [weak self] in
            guard let self else { return }
            let results = await self.serially { [resizer = self.resizer] in
                await resizer.captureTargetChanged(windowID: windowID)
            }
            self.report(results)
            self.refreshCaps()
        }
        refreshCaps()
    }

    /// The screen locked or unlocked (`ScreenLockMonitor`): an unlock retries every pending way back.
    func screenLockChanged(_ locked: Bool) {
        report(resizer.screenLockChanged(locked: locked))
        refreshCaps()
    }

    /// The connected peer was demoted to View Only mid-session: every window it had sized goes back now (the stage
    /// display with it), each reported to the Viewer, and again once any resize already under way has finished, so
    /// none is left sized for a peer that may no longer change windows. Nothing sized: nothing done.
    func peerDemotedToViewOnly() {
        let sized = resizer.stage?.stagedWindowID != nil || !resizer.fittedInPlace.isEmpty
            || !resizer.restorePending.isEmpty
        guard sized || applying > 0 else { return }
        log("Per-window Aa: the viewer is now view only; the windows it sized go back")
        report(resizer.restoreAll())
        refreshCaps()
        // A resize under way finishes after this: put back behind it as well.
        guard applying > 0 else { return }
        Task { [weak self] in
            guard let self else { return }
            let results = await self.serially { [resizer = self.resizer] in resizer.restoreAll() }
            self.report(results)
            self.refreshCaps()
        }
    }

    /// The Host's setting changed.
    var prefersStage: Bool {
        get { resizer.preferStage }
        set {
            resizer.preferStage = newValue
            UserDefaults.standard.set(newValue, forKey: Self.preferStageKey)
            refreshCaps()
        }
    }

    /// `WINDOW_AA_CAPS` now; the session sends it only when it changed (and after each `EXT_HELLO`).
    func refreshCaps() {
        darko?.sendWindowAaCaps(Self.caps(resizer.caps))
    }

    /// A Space change (a window leaving full screen, say): once the animation is over, every pending way back is tried
    /// again, behind any resize under way.
    private func spaceChanged() {
        guard !resizer.restorePending.isEmpty else { return }
        spaceRetry?.cancel()
        spaceRetry = Task { [weak self] in
            try? await Task.sleep(for: Self.spaceRetryDelay)
            guard let self, !Task.isCancelled, !self.resizer.restorePending.isEmpty else { return }
            let results = await self.serially { [resizer = self.resizer] in resizer.retryPendingRestores() }
            self.report(results)
            self.refreshCaps()
        }
    }

    private func screenParametersChanged() {
        guard stageBridge.stageWasLost else { return }
        log("Per-window Aa: the stage display went away")
        report(resizer.stageDisplayLost())
        refreshCaps()
    }

    /// States the device did not ask for (a window going back): each to the Viewer, and the Host re-reads the shared
    /// window if it was one of them.
    private func report(_ results: [WindowAaResult]) {
        guard !results.isEmpty else { return }
        for result in results { darko?.sendWindowAaState(Self.state(result)) }
        if let shared = resizer.sharedWindowID, results.contains(where: { $0.windowID == shared }) {
            controls?.sharedWindowGeometryChanged()
        }
    }

    /// Runs `work` after every earlier piece of the resizer's async work has finished.
    private func serially<T: Sendable>(_ work: @escaping @MainActor @Sendable () async -> T) async -> T {
        let previous = tail
        let task = Task { @MainActor () async -> T in
            if let previous { await previous.value }
            return await work()
        }
        tail = Task { _ = await task.value }
        return await task.value
    }

    // MARK: Status (the status menu)

    /// One line for the status menu while Aa is doing something (nil: nothing to say).
    var menuStatus: (title: String, detail: String)? {
        let pending = resizer.restorePending.count
        if let staged = resizer.stage?.stagedWindowID {
            return ("Per-Window Aa: On (Separate Display)", Self.detail(resizer.state(of: staged), pending: pending))
        }
        if let shared = resizer.sharedWindowID, resizer.fittedInPlace.contains(shared) {
            return ("Per-Window Aa: On (Resized in Place)", Self.detail(resizer.state(of: shared), pending: pending))
        }
        if pending > 0 {
            return ("Per-Window Aa: Restoring", "\(pending) window\(pending == 1 ? "" : "s") still to put back")
        }
        let restored = recovered.filter(\.wasPutBack).count
        if restored > 0 {
            return ("Per-Window Aa: Restored", "\(restored) window\(restored == 1 ? "" : "s") put back after the last run")
        }
        return nil
    }

    private static func detail(_ state: WindowAaResult?, pending: Int) -> String {
        var parts: [String] = []
        if let state, state.appliedAaX100 > 0 {
            parts.append("Aa \(state.appliedAaX100)% · \(state.actualWidth)×\(state.actualHeight) pt")
            if state.minClamped { parts.append("at the app’s minimum size") }
            if state.maxClamped { parts.append("at the largest size that fits") }
        }
        if pending > 0 { parts.append("\(pending) to put back") }
        return parts.isEmpty ? "The shared window is sized for the viewer" : parts.joined(separator: " · ")
    }

    // MARK: DarkoCore ⇄ SillWindowResize

    static func request(_ set: DarkoWindowAaSet) -> WindowAaRequest {
        WindowAaRequest(seq: set.seq, windowID: CGWindowID(set.windowID), enabled: set.enabled, aaX100: set.aaX100,
                        paneWidth: set.paneWidth, paneHeight: set.paneHeight)
    }

    static func state(_ result: WindowAaResult) -> DarkoWindowAaState {
        DarkoWindowAaState(seq: result.seq, windowID: UInt32(result.windowID), status: wireStatus(result.status),
                           flags: DarkoCore.WindowAaFlags(rawValue: result.flags.rawValue),
                           appliedAaX100: result.appliedAaX100, actualWidth: result.actualWidth,
                           actualHeight: result.actualHeight)
    }

    static func wireStatus(_ status: SillWindowResize.WindowAaStatus) -> DarkoCore.WindowAaStatus {
        switch status {
        case .off: .off
        case .applied: .applied
        case .refused: .refused
        case .fullScreen: .fullScreen
        case .noAccessibility: .noAccessibility
        case .notShared: .notShared
        case .locked: .locked
        case .timedOut: .timedOut
        case .pending: .pending
        }
    }

    static func caps(_ caps: WindowAaCaps) -> DarkoWindowAaCaps {
        DarkoWindowAaCaps(flags: WindowAaCapsFlags(rawValue: caps.flags), stageDisplayID: UInt32(caps.stageDisplayID))
    }

    /// An answer without asking the resizer.
    static func answer(_ set: DarkoWindowAaSet, status: DarkoCore.WindowAaStatus) -> DarkoWindowAaState {
        DarkoWindowAaState(seq: set.seq, windowID: set.windowID, status: status, appliedAaX100: 0, actualWidth: 0,
                           actualHeight: 0)
    }
}

extension WindowLedgerRecovery {
    /// Launch recovery moved the window back (whole, or to its own size where it was moved).
    var wasPutBack: Bool {
        switch outcome {
        case .restored, .settled: true
        default: false
        }
    }
}
