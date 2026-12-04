// Darko Host: the Mac's menu bar on the Viewer (M3 blueprint §3.2), the app's glue (MIT). SillDerived's
// `SillMenuMirror.MenuMirror` (Apache-2.0) reads and presses the streamed app's menus through Accessibility
// (`AXMenuReader`); DarkoEngine's `DarkoHostSession` carries `MENUBAR_REQUEST` / `MENUBAR_TREE` / `MENUBAR_INVOKE` /
// `MENUBAR_RESULT` and never links SillDerived. This file is the only place both sets of types meet.
//
// - Which app: in single-window capture the shared window's owner (`HostCaptureTarget.windowOwnerPID`); in display
//   capture the frontmost app, followed through `NSWorkspace.didActivateApplicationNotification`. Never Darko Host
//   itself, never loginwindow. A new app moves the mirror's version and pushes its top level (token 0).
// - Presses: the session refuses first (feature, peer, lock, lease stamp, the tree shown); the mirror refuses again
//   before any Accessibility call; and right before `AXPress` the reader's `commit` asks the mirror, which asks
//   `canCommit` here: `DarkoHostSession.canCommitMenuInvoke` for the exact invoke being pressed (the live connection,
//   the peer, the lock and lock epoch, the input lease's freshness, the version and app shown), and the mirror's own
//   recheck of the capture's app (`currentTarget`) and the lock.
// - Titles: the mirror's are at most 255 UTF-8 bytes (`MenuFormat.titleBytes`, cut on a character boundary), the
//   wire's cap (`DarkoMenuWire.maxTitleBytes`), so `DarkoMenuBarItem` never cuts one further: the title a Viewer
//   sends back with a fetch or a press is byte for byte the one the mirror compares it with.
// - View Only: the session refuses a view-only peer's requests and pushes (`DarkoHostSession.isPeerViewOnly`); a peer
//   demoted mid-session (`peerDemotedToViewOnly`) loses its subscription, what was read for it and its presses in
//   flight at once, and an answer that was being read when it was demoted unsubscribes instead of going out.

import AppKit
import ApplicationServices
import CoreGraphics
import DarkoAudioHost
import DarkoCore
import DarkoHostEngine
import Foundation
import SillMenuMirror

@MainActor
final class HostMenuBar {
    /// How often a subscribed mirror re-reads a top level it couldn't (an app not answering, no Accessibility yet).
    static let pollInterval: TimeInterval = 2
    /// How long `prepare` waits for a window's app to come forward.
    static let activationWait: Duration = .milliseconds(500)
    static let activationPoll: Duration = .milliseconds(50)

    let mirror = MenuMirror(reader: AXMenuReader())
    private weak var darko: DarkoHostSession?
    private weak var controls: (any HostControls)?
    /// What capture shows, as `captureTargetChanged` last said.
    private var target: HostCaptureTarget?
    /// The Mac locked or off console, as `ScreenLockMonitor` last said.
    private var locked = false
    /// Presses handed to the mirror and not yet answered, in arrival order. The mirror serves presses one at a time
    /// in that order, and a press's caller has its answer (and leaves this queue) before the mirror's chain starts
    /// the next one, so the head is the press `canCommit` is asked about.
    private var inFlight: [InFlightPress] = []
    private var pressSerial: UInt64 = 0
    private var pollTimer: Timer?
    private var observers: [any NSObjectProtocol] = []
    private var log: @MainActor (String) -> Void = { _ in }
    private let ownPID = ProcessInfo.processInfo.processIdentifier
    /// The connected peer may use the menus now (not View Only), as Glass Act's `agentAccess` says; fails closed.
    private var peerMayUseMenus: @MainActor () -> Bool = { false }

    private struct InFlightPress {
        var id: UInt64
        var invoke: DarkoMenuBarInvoke
        /// `MenuClock` seconds when the session handed it over.
        var arrived: Double
    }

    /// Wires the mirror to the session and the Host. Main, once (`DarkoHostExtension.hostDidLaunch`).
    /// `peerMayUseMenus`: the connected peer isn't View Only now (Glass Act's live verdict).
    func start(controls: any HostControls, darko: DarkoHostSession, locked: Bool,
               peerMayUseMenus: @escaping @MainActor () -> Bool,
               log: @escaping @MainActor (String) -> Void) {
        self.controls = controls
        self.darko = darko
        self.locked = locked
        self.peerMayUseMenus = peerMayUseMenus
        self.log = log

        mirror.log = { [weak self] line in self?.log(line) }
        mirror.currentTarget = { [weak self] in self?.liveTarget() }
        mirror.isLocked = { [weak self] in self?.isLockedNow() ?? true }
        mirror.prepare = { [weak self] in await self?.focusForMenus() ?? false }
        mirror.canCommit = { [weak self] in
            // Not `self?.commitRefusal() ?? .changed`: that would read the session's nil (press it) as a refusal.
            guard let self else { return .changed }
            return self.commitRefusal()
        }
        mirror.onTopLevel = { [weak self] top in self?.push(top) }
        mirror.onSubscribedChanged = { [weak self] subscribed in self?.subscriptionChanged(subscribed) }

        darko.onMenuBarRequest = { [weak self] request in
            guard let self else { return .answer(to: request, status: .notOffered) }
            return await self.answer(request)
        }
        darko.onMenuBarInvoke = { [weak self] invoke in
            guard let self else { return DarkoMenuBarResult(answering: invoke, outcome: .notOffered) }
            return await self.press(invoke)
        }

        // Display capture follows the frontmost app; a quit app is no target.
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshTarget() }
            })
        }
    }

    // MARK: Events (DarkoHostBridge, DarkoHostExtension)

    /// What capture shows changed: the mirror follows the app behind it.
    func captureTargetChanged(_ target: HostCaptureTarget) {
        self.target = target
        refreshTarget()
    }

    func sessionBegan() {
        refreshTarget()
    }

    /// The session ended: the subscription goes (the next one reads afresh, in a new version), and no press of it is
    /// made after it.
    func sessionEnded() {
        inFlight.removeAll()
        mirror.unsubscribe()
    }

    /// A new connection said `EXT_HELLO`: it subscribes afresh, so what an earlier one subscribed to goes.
    func featuresNegotiated(_ features: DarkoFeatures) {
        inFlight.removeAll()
        mirror.unsubscribe()
    }

    /// `ScreenLockMonitor`: every kept read goes at a lock change.
    func screenLockChanged(_ locked: Bool) {
        self.locked = locked
        mirror.screenLockChanged(locked)
    }

    /// The connected peer was demoted to View Only mid-session: no press of it is made from now on (the one being
    /// served is refused at its commit), the subscription goes (no more reads, polls or pushes; the next one, if
    /// it is ever allowed one again, reads afresh in a new version), and every kept read with it. Idempotent.
    func peerDemotedToViewOnly() {
        if mirror.subscribed || !inFlight.isEmpty {
            log("Menu bar: the viewer is now view only; this Mac’s menus are no longer mirrored to it")
        }
        stopServing()
    }

    /// No press made from now on, the subscription gone, every kept read dropped.
    private func stopServing() {
        inFlight.removeAll()
        mirror.unsubscribe()
        mirror.invalidateCache()
    }

    // MARK: Requests (DarkoHostSession)

    /// One `MENUBAR_REQUEST`: the top level (subscribing, or unsubscribing) or one menu's items.
    func answer(_ request: DarkoMenuBarRequest) async -> DarkoMenuBarTree {
        let menu: MirroredMenu
        if request.isTopLevel {
            if request.flags.contains(.unsubscribe) {
                mirror.unsubscribe()
                // An empty `ok` top level: the session then holds every press to version 0, app 0 (never served).
                return .answer(to: request, status: .ok)
            }
            // The mirror reads nothing without a subscriber, so a top-level request always subscribes.
            menu = await mirror.subscribe()
        } else {
            menu = await mirror.fetch(path: request.path.map(Int.init), shownTitle: request.title,
                                      version: request.version)
        }
        // Demoted to View Only while it was read: a subscription it made goes again, and nothing read goes out.
        guard peerMayUseMenus() else {
            stopServing()
            return .answer(to: request, status: .notAllowed)
        }
        return Self.tree(menu, token: request.token)
            ?? .answer(to: request, status: Self.wireStatus(menu.status), appPID: menu.appPID, note: menu.note)
    }

    /// One `MENUBAR_INVOKE`: pressed by the mirror only if, right before `AXPress`, `canCommitMenuInvoke` still passes
    /// this very invoke.
    func press(_ invoke: DarkoMenuBarInvoke) async -> DarkoMenuBarResult {
        pressSerial &+= 1
        let id = pressSerial
        inFlight.append(InFlightPress(id: id, invoke: invoke, arrived: MenuClock.now()))
        defer { inFlight.removeAll { $0.id == id } }
        let answer = await mirror.press(path: invoke.path.map(Int.init), shownTitle: invoke.title,
                                        version: invoke.version, appPID: invoke.appPID)
        return DarkoMenuBarResult(answering: invoke, outcome: Self.wireOutcome(answer.outcome), note: answer.note)
    }

    /// The mirror's last word before `AXPress` (`MenuMirror.canCommit`): the session's verdict on the press being
    /// served now. No press in flight (the session ended meanwhile): refused.
    private func commitRefusal() -> MenuRefusal? {
        guard let darko, let press = inFlight.first else { return .changed }
        guard let outcome = darko.canCommitMenuInvoke(press.invoke) else { return nil }
        return Self.refusal(outcome, waited: MenuClock.now() - press.arrived)
    }

    /// A changed top level, unasked (token 0). Never to a View Only peer (the session refuses it too).
    private func push(_ top: MirroredMenu) {
        guard peerMayUseMenus() else {
            stopServing()
            return
        }
        guard let darko, let tree = Self.tree(top, token: 0) else { return }
        darko.pushMenuBarTop(tree)
    }

    private func subscriptionChanged(_ subscribed: Bool) {
        pollTimer?.invalidate()
        pollTimer = nil
        guard subscribed else { return }
        pollTimer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.mirror.polled() }
        }
    }

    // MARK: The target

    private func refreshTarget() {
        mirror.setTarget(liveTarget())
    }

    /// The app behind the capture now (asked again by the mirror right before every press).
    private func liveTarget() -> MenuMirror.Target? {
        guard let target else { return nil }
        if target.windowID != 0 {
            guard let owner = Self.owner(of: target), mayMirror(pid: owner.pid) else { return nil }
            let app = NSRunningApplication(processIdentifier: owner.pid)
            guard app?.isTerminated != true, app?.bundleIdentifier != Self.loginWindowBundleID else { return nil }
            let name = owner.name.isEmpty ? (app?.localizedName ?? "") : owner.name
            return MenuMirror.Target(pid: owner.pid, app: name, bundleID: app?.bundleIdentifier,
                                     window: target.windowID)
        }
        // Display capture (a physical display, or Glass Act's virtual display the panels mirror): the app in front.
        guard target.sharedDisplayID != nil || target.virtualDisplayID != nil,
              let app = NSWorkspace.shared.frontmostApplication, !app.isTerminated,
              mayMirror(pid: app.processIdentifier), app.bundleIdentifier != Self.loginWindowBundleID else { return nil }
        return MenuMirror.Target(pid: app.processIdentifier, app: app.localizedName ?? "", bundleID: app.bundleIdentifier)
    }

    static let loginWindowBundleID = "com.apple.loginwindow"

    private func mayMirror(pid: pid_t) -> Bool {
        pid > 0 && pid != ownPID
    }

    /// The shared window's app: the Host's record of the window the Viewer picked, else the window server's.
    private static func owner(of target: HostCaptureTarget) -> (pid: pid_t, name: String)? {
        if let pid = target.windowOwnerPID { return (pid, target.windowOwnerName ?? "") }
        guard let list = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(target.windowID))
                as? [[String: Any]],
              let info = list.first,
              let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value else { return nil }
        return (pid, info[kCGWindowOwnerName as String] as? String ?? "")
    }

    private func isLockedNow() -> Bool {
        // The monitor's reading, and the session dictionary's now: presses reach apps behind the lock screen.
        locked || ScreenLockMonitor.currentlyLocked()
    }

    /// Before a read or a press of a window source (Sill's `focusForMenus`): its app frontmost and the shared window
    /// raised (`HostControls.sharedWindowElement`). True when the app is frontmost as it returns; true at once for a
    /// display (the frontmost app is the target).
    private func focusForMenus() async -> Bool {
        guard let t = mirror.target else { return false }
        guard t.window != nil else { return true }
        let pid = pid_t(t.pid)
        if let element = controls?.sharedWindowElement {
            // Off the main thread: an app that doesn't answer Accessibility holds the call for its timeout.
            let box = AXElementBox(element: element)
            DispatchQueue.global(qos: .userInitiated).async {
                _ = AXUIElementPerformAction(box.element, kAXRaiseAction as CFString)
                _ = AXUIElementSetAttributeValue(box.element, kAXMainAttribute as CFString, kCFBooleanTrue)
            }
        }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { return true }
        _ = NSRunningApplication(processIdentifier: pid)?.activate(options: [])
        let deadline = ContinuousClock.now + Self.activationWait
        while ContinuousClock.now < deadline {
            try? await Task.sleep(for: Self.activationPoll)
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { return true }
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    // MARK: SillMenuMirror ⇄ DarkoCore

    /// The mirror's menu as `MENUBAR_TREE`, within `DarkoMenuWire.maxTreePayloadBytes` (60 KiB: the rest counted in
    /// `more`, `truncatedByBytes` set); the session sends it inline up to 8 KiB, else on bulk TLV `0x20`. Nil for a
    /// path the wire can't carry (the caller answers with the request's own path).
    static func tree(_ menu: MirroredMenu, token: UInt16) -> DarkoMenuBarTree? {
        let top = menu.kind == .top
        let path: [UInt16]
        if top {
            path = []
        } else {
            let converted = menu.path.compactMap { UInt16(exactly: $0) }
            guard converted.count == menu.path.count, !converted.isEmpty else { return nil }
            path = converted
        }
        let items = menu.items.compactMap { item -> DarkoMenuBarItem? in
            // The Apple menu (bar index 0) is never mirrored; the wire refuses a top level with it.
            guard let index = UInt16(exactly: item.index), !(top && index == 0) else { return nil }
            if item.separator { return .separator(index: index) }
            var flags: DarkoMenuItemFlags = []
            if !item.enabled { flags.insert(.disabled) }
            if item.submenu { flags.insert(.submenu) }
            return DarkoMenuBarItem(index: index, flags: flags, mark: item.mark ?? "", title: item.title,
                                    key: item.key ?? "")
        }
        var flags: DarkoMenuTreeFlags = []
        if menu.stale { flags.insert(.stale) }
        return DarkoMenuBarTree.fitting(token: token, version: menu.version, appPID: menu.appPID,
                                        status: wireStatus(menu.status), flags: flags, path: path,
                                        more: UInt16(clamping: menu.more), app: menu.app, bundleID: menu.bundleID,
                                        note: menu.note, items: items, budget: DarkoMenuWire.maxTreePayloadBytes)
    }

    static func wireStatus(_ status: MenuStatus) -> DarkoMenuStatus {
        switch status {
        case .ok: .ok
        case .noMenus: .noMenus
        case .notTrusted: .notTrusted
        case .changed: .changed
        case .gone: .gone
        case .notAnswering: .notAnswering
        case .tooMany: .tooMany
        case .late: .late
        case .locked: .locked
        case .notAllowed: .notAllowed
        case .failed: .failed
        case .notOffered: .notOffered
        }
    }

    static func wireOutcome(_ outcome: MenuOutcome) -> DarkoMenuOutcome {
        switch outcome {
        case .pressed: .pressed
        case .pressedNoAnswer: .pressedNoAnswer
        case .disabled: .disabled
        case .changed: .changed
        case .gone: .gone
        case .notAnswering: .notAnswering
        case .notTrusted: .notTrusted
        case .tooMany: .tooMany
        case .late: .late
        case .locked: .locked
        case .notAllowed: .notAllowed
        case .failed: .failed
        case .notOffered: .notOffered
        }
    }

    /// `canCommitMenuInvoke`'s refusal as the mirror's (`notOffered` has no refusal of its own: `changed`, as an
    /// invoke the session no longer offers is one whose tree changed under it).
    static func refusal(_ outcome: DarkoMenuOutcome, waited: Double) -> MenuRefusal {
        switch outcome {
        case .notAllowed: .notAllowed
        case .locked: .locked
        case .late: .late(max(0, waited))
        case .notOffered, .changed: .changed
        case .pressed, .pressedNoAnswer, .disabled, .gone, .notAnswering, .notTrusted, .tooMany, .failed: .changed
        }
    }
}

/// An Accessibility element for one hop off the main thread (AXUIElement is a thread-safe CFType).
private struct AXElementBox: @unchecked Sendable {
    let element: AXUIElement
}
