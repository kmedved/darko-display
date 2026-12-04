// darko-display (MIT). One session's Mac menus (M3 blueprint §3.3): SillMenuUI's `MacMenuModel` over the darko
// session's `MENUBAR_REQUEST` / `MENUBAR_INVOKE`. The iPad's menu bar (`MacMenuBar`, through `MacMenuHub`) and the
// session's Menus button (`MacMenusButton`) both run through the model.
//
// - The top level is subscribed once `.menuBar` is in force; its answers and pushes (token 0) replace the model's.
// - Each menu's items are asked with a u16 token of their own and matched by it, inline or from the bulk stream;
//   after `DarkoMenuWire.answerTimeout` (4 s) the opening says the Mac didn't answer.
// - A press goes where the person chose it (`sendMenuBarInvoke` stamps it with the input lease); refused at once
//   when nothing could be sent (the lease gate closed: "Connection paused"), never left to time out. A press the
//   Mac doesn't answer within the timeout counts as made (a dialog may be up on the Mac).
// - The end of the connection settles everything waiting ("Not connected.") and empties the menus.
import DarkoCore
import DarkoViewerEngine
import Foundation
import Observation
import SillMenuUI
import UIKit

@MainActor @Observable
final class DarkoMenuSource: MacMenuSource {
    /// The session's menus. The source owns it (the model holds its source weakly).
    @ObservationIgnored let model: MacMenuModel
    /// Bumped whenever the top level changes (the Menus button's menu is rebuilt).
    private(set) var revision = 0
    /// The Mac's menus are there to show.
    private(set) var hasMenus = false
    /// The last press and how it went (the Menus button's accessibility value; the UI tests read it).
    private(set) var lastPress: String?

    /// The darko session's sends (nil: no session).
    struct Wire {
        var request: @MainActor (DarkoMenuBarRequest) -> Bool
        var invoke: @MainActor (DarkoMenuBarInvoke) -> Bool
        /// Why input is held back now ("Connection paused"), if it is.
        var pausedReason: @MainActor () -> String?
    }

    @ObservationIgnored var wire: Wire?
    @ObservationIgnored var timeout: TimeInterval = DarkoMenuWire.answerTimeout
    /// DEBUG launch fakes: menus answered here instead of by a Mac.
    @ObservationIgnored var stand: (any MacMenuSource)?

    private enum Wait {
        case fetch(CheckedContinuation<Result<MacMenuPage, MacMenuNote>, Never>)
        case press(CheckedContinuation<MacMenuPressOutcome, Never>, title: String)
    }

    @ObservationIgnored private var waits: [UInt16: Wait] = [:]
    @ObservationIgnored private var timers: [UInt16: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastToken: UInt16 = 0
    @ObservationIgnored private var topToken: UInt16?

    init() {
        model = MacMenuModel()
        model.source = self
        model.onTopChanged = { [weak self] model in
            guard let self else { return }
            self.revision &+= 1
            self.hasMenus = model.state.hasMenus
            MacMenuHub.shared.menusChanged(model)
        }
        model.onRefusal = { refusal in
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            UIAccessibility.post(notification: .announcement, argument: refusal.announcement)
        }
    }

    /// Requests waiting for their answers (tests).
    var waitingCount: Int { waits.count }

    // MARK: The session

    /// `.menuBar` came into force (or went): subscribe to the top level once.
    func featuresChanged(menuBar: Bool) {
        guard menuBar else {
            if topToken != nil { disconnected() }
            return
        }
        guard topToken == nil, let wire else { return }
        let token = nextToken()
        topToken = token
        if !wire.request(.topLevel(token: token)) { topToken = nil }
    }

    /// The connection ended: everything waiting settles ("Not connected."), and the menus empty.
    func disconnected() {
        topToken = nil
        for timer in timers.values { timer.cancel() }
        timers.removeAll()
        let pending = waits
        waits.removeAll()
        for (_, wait) in pending {
            switch wait {
            case .fetch(let c): c.resume(returning: .failure(MacMenuNote(MacMenuState.notConnected)))
            case .press(let c, _): c.resume(returning: .refused(MacMenuNote(MacMenuState.notConnected)))
            }
        }
        model.reset()
        hasMenus = model.state.hasMenus
    }

    /// `MENUBAR_TREE` (inline or from the bulk stream): the top level (asked, or pushed with token 0), or the
    /// answer to a menu's request.
    func treeArrived(_ tree: DarkoMenuBarTree) {
        if tree.path.isEmpty {
            guard tree.token == 0 || tree.token == topToken else { return }
            model.receiveTop(Self.top(tree))
            hasMenus = model.state.hasMenus
            return
        }
        guard case .fetch(let c)? = waits[tree.token] else { return }
        finish(tree.token)
        c.resume(returning: Self.page(tree))
    }

    /// `MENUBAR_RESULT`: the answer to a press.
    func resultArrived(_ result: DarkoMenuBarResult) {
        guard case .press(let c, let title)? = waits[result.token] else { return }
        finish(result.token)
        let outcome = Self.outcome(result)
        record(title: title, version: result.version, outcome: outcome)
        c.resume(returning: outcome)
    }

    // MARK: MacMenuSource

    func fetch(path: [Int], shownTitle: String, version: UInt32) async -> Result<MacMenuPage, MacMenuNote> {
        if let stand { return await stand.fetch(path: path, shownTitle: shownTitle, version: version) }
        guard let wire, let wirePath = Self.wirePath(path) else {
            return .failure(MacMenuNote(wire == nil ? MacMenuState.notConnected : MacMenuState.changedNote))
        }
        let token = nextToken()
        guard let request = DarkoMenuBarRequest(token: token, version: version, path: wirePath, title: shownTitle) else {
            return .failure(MacMenuNote(MacMenuState.changedNote))
        }
        return await withCheckedContinuation { (c: CheckedContinuation<Result<MacMenuPage, MacMenuNote>, Never>) in
            waits[token] = .fetch(c)
            guard wire.request(request) else {
                finish(token)
                c.resume(returning: .failure(MacMenuNote(MacMenuState.notConnected)))
                return
            }
            startTimer(token)
        }
    }

    func press(path: [Int], shownTitle: String, version: UInt32, appPID: Int32) async -> MacMenuPressOutcome {
        if let stand {
            let outcome = await stand.press(path: path, shownTitle: shownTitle, version: version, appPID: appPID)
            record(title: shownTitle, version: version, appPID: appPID, outcome: outcome)
            return outcome
        }
        guard let wire, let wirePath = Self.wirePath(path) else {
            return .refused(MacMenuNote(MacMenuState.notConnected))
        }
        let token = nextToken()
        guard let invoke = DarkoMenuBarInvoke(token: token, version: version, appPID: appPID, path: wirePath,
                                              title: shownTitle) else {
            return .refused(MacMenuNote(MacMenuState.changedNote))
        }
        // Sent here and now, where the person chose it (the input lease's stamp); nothing sent is said at once.
        guard wire.invoke(invoke) else {
            let outcome = MacMenuPressOutcome.refused(MacMenuNote(wire.pausedReason() ?? MacMenuState.notConnected))
            record(title: shownTitle, version: version, appPID: appPID, outcome: outcome)
            return outcome
        }
        return await withCheckedContinuation { (c: CheckedContinuation<MacMenuPressOutcome, Never>) in
            waits[token] = .press(c, title: shownTitle)
            startTimer(token)
        }
    }

    #if DEBUG
    /// `--darko-fake-menus`: the fake's menus, answered here.
    func applyFake(_ fake: FakeMacMenus) {
        stand = fake
        model.receiveTop(FakeMacMenus.top)
        hasMenus = model.state.hasMenus
    }
    #endif

    // MARK: Private

    private func nextToken() -> UInt16 {
        repeat { lastToken &+= 1 } while lastToken == 0 || waits[lastToken] != nil || lastToken == topToken
        return lastToken
    }

    private func finish(_ token: UInt16) {
        waits[token] = nil
        timers.removeValue(forKey: token)?.cancel()
    }

    private func startTimer(_ token: UInt16) {
        let wait = timeout
        timers[token] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.timedOut(token)
        }
    }

    private func timedOut(_ token: UInt16) {
        guard let wait = waits[token] else { return }
        finish(token)
        switch wait {
        case .fetch(let c):
            c.resume(returning: .failure(MacMenuNote(MacMenuState.noAnswer(mac: model.state.top.app ?? ""))))
        case .press(let c, let title):
            // No answer in time: the Mac may have a dialog up for it. The picture says what happened.
            record(title: title, version: nil, outcome: .pressed)
            c.resume(returning: .pressed)
        }
    }

    private func record(title: String, version: UInt32?, appPID: Int32? = nil, outcome: MacMenuPressOutcome) {
        var line = "“\(title)”"
        if let version { line += " v\(version)" }
        if let appPID { line += " pid \(appPID)" }
        switch outcome {
        case .pressed: lastPress = "Pressed \(line)"
        case .refused(let note): lastPress = "Not pressed \(line): \(note.text)"
        }
    }

    /// The model's path as the wire's (u16 indices, at most 8 deep).
    static func wirePath(_ path: [Int]) -> [UInt16]? {
        guard path.count <= DarkoMenuWire.maxPathLength else { return nil }
        var out: [UInt16] = []
        out.reserveCapacity(path.count)
        for i in path {
            guard let u = UInt16(exactly: i) else { return nil }
            out.append(u)
        }
        return out
    }

    static func item(_ i: DarkoMenuBarItem) -> MacMenuItem {
        MacMenuItem(index: Int(i.index), title: i.title, separator: i.isSeparator, enabled: i.isEnabled,
                    mark: i.mark.isEmpty ? nil : i.mark, key: i.key.isEmpty ? nil : i.key, submenu: i.hasSubmenu)
    }

    static func top(_ tree: DarkoMenuBarTree) -> MacMenuTop {
        let note = tree.note.isEmpty ? statusText(tree.status, app: tree.app) : tree.note
        return MacMenuTop(version: tree.version, appPID: tree.appPID, app: tree.app,
                          menus: tree.status == .ok ? tree.items.map(item) : [],
                          stale: tree.flags.contains(.stale), note: note)
    }

    static func page(_ tree: DarkoMenuBarTree) -> Result<MacMenuPage, MacMenuNote> {
        guard tree.status == .ok else {
            return .failure(MacMenuNote(tree.note.isEmpty
                                            ? statusText(tree.status, app: tree.app) ?? MacMenuState.changedNote
                                            : tree.note))
        }
        return .success(MacMenuPage(version: tree.version, appPID: tree.appPID, path: tree.path.map(Int.init),
                                    items: tree.items.map(item), more: Int(tree.more),
                                    stale: tree.flags.contains(.stale), note: tree.note.isEmpty ? nil : tree.note))
    }

    static func outcome(_ result: DarkoMenuBarResult) -> MacMenuPressOutcome {
        if result.outcome.pressedItem { return .pressed }
        let text: String = switch result.outcome {
        case .pressed, .pressedNoAnswer: ""
        case .disabled: "It’s turned off on the Mac."
        case .changed: MacMenuState.changedNote
        case .gone: "The app or the menu is gone."
        case .notAnswering: MacMenuState.noAnswer(mac: "")
        case .notTrusted: "Darko Host needs Accessibility on the Mac to use its menus."
        case .tooMany: "The Mac is busy. Try again."
        case .late: "It came too late to be pressed. Try again."
        case .locked: "The Mac is locked."
        case .notAllowed: "This connection can’t use the Mac’s menus."
        case .failed: "The Mac couldn’t press it."
        case .notOffered: "This Mac doesn’t offer its menus."
        }
        return .refused(MacMenuNote(result.note.isEmpty ? text : result.note))
    }

    /// What a top level or a menu that didn't come says instead; nil for `.ok`.
    static func statusText(_ status: DarkoMenuStatus, app: String) -> String? {
        switch status {
        case .ok: nil
        case .noMenus: "\(app.isEmpty ? "The app" : app) has no menus."
        case .notTrusted: "Darko Host needs Accessibility on the Mac to show its menus."
        case .changed: MacMenuState.changedNote
        case .gone: "The app or the menu is gone."
        case .notAnswering: MacMenuState.noAnswer(mac: app)
        case .tooMany: "The Mac is busy. Open the menu again."
        case .late: "The answer came too late. Open the menu again."
        case .locked: "The Mac is locked."
        case .notAllowed: "This connection can’t use the Mac’s menus."
        case .failed: "The Mac couldn’t read its menus."
        case .notOffered: "This Mac doesn’t offer its menus."
        }
    }
}

#if DEBUG
/// `--darko-fake-menus`: three menus — File (a nested Open Recent, a disabled Close), Edit, and a 500-item menu with
/// more on the Mac — answered at once; each press is recorded with the version, app and title it carried.
@MainActor
final class FakeMacMenus: MacMenuSource {
    static let version: UInt32 = 7
    static let appPID: Int32 = 4242

    static var top: MacMenuTop {
        MacMenuTop(version: version, appPID: appPID, app: "Fake App",
                   menus: [MacMenuItem(index: 1, title: "File", submenu: true),
                           MacMenuItem(index: 2, title: "Edit", submenu: true),
                           MacMenuItem(index: 3, title: "Long", submenu: true)])
    }

    func fetch(path: [Int], shownTitle: String, version: UInt32) async -> Result<MacMenuPage, MacMenuNote> {
        let items: [MacMenuItem]
        var more = 0
        switch path {
        case [1]:
            items = [MacMenuItem(index: 1, title: "New Window", key: "⌘N"),
                     MacMenuItem(index: 2, title: "Open Recent", submenu: true),
                     MacMenuItem(index: 3, title: "", separator: true),
                     MacMenuItem(index: 4, title: "Close", enabled: false, key: "⌘W")]
        case [1, 2]:
            items = [MacMenuItem(index: 1, title: "Report.pages"), MacMenuItem(index: 2, title: "Budget.numbers")]
        case [2]:
            items = [MacMenuItem(index: 1, title: "Undo", key: "⌘Z"),
                     MacMenuItem(index: 2, title: "Show Ruler", mark: "✓")]
        case [3]:
            items = (1...500).map { MacMenuItem(index: $0, title: "Item \($0)") }
            more = 25
        default:
            return .failure(MacMenuNote(MacMenuState.changedNote))
        }
        return .success(MacMenuPage(version: Self.version, appPID: Self.appPID, path: path, items: items, more: more))
    }

    func press(path: [Int], shownTitle: String, version: UInt32, appPID: Int32) async -> MacMenuPressOutcome {
        .pressed
    }
}
#endif
