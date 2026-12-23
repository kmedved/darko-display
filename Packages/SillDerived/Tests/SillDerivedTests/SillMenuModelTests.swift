// Copyright 2026 darko-display contributors. Licensed under the Apache License 2.0.
// SPDX-License-Identifier: Apache-2.0
//
// MacMenuModel (the Viewer's side) against a fake MacMenuSource whose answers the test releases.
//
// Equal openings join one fetch; a top level of another version settles what waits with "changed"; a
// reset settles it with "Not connected."; a bar menu built from an older top level asks by its title;
// presses carry the row's version and app; a stale app refuses on the iPad, the Mac's refusal is told.

import DarkoCore
import SillMenuUI
import Testing

private func item(_ index: UInt16, _ title: String, _ flags: DarkoMenuItemFlags = [], key: String = "") -> DarkoMenuBarItem {
    DarkoMenuBarItem(index: index, flags: flags, title: title, key: key)
}

private func tree(_ version: UInt32, app: String = "Notes", stale: Bool = false, path: [UInt16] = [], _ items: [DarkoMenuBarItem] = []) -> DarkoMenuBarTree {
    DarkoMenuBarTree(token: 0, version: version, appPID: 42, flags: stale ? .stale : [], path: path, app: app, items: items)!
}

@MainActor
final class FakeMacMenuSource: MacMenuSource {
    var fetches: [(path: [UInt16], title: String, version: UInt32)] = []
    var presses: [(path: [UInt16], title: String, version: UInt32, appPID: Int32)] = []
    var pressAnswer: MacMenuPressOutcome = .pressed
    private var pending: [CheckedContinuation<Result<DarkoMenuBarTree, MacMenuNote>, Never>] = []

    var waiting: Int { pending.count }

    func fetch(path: [UInt16], shownTitle: String, version: UInt32) async -> Result<DarkoMenuBarTree, MacMenuNote> {
        fetches.append((path, shownTitle, version))
        return await withCheckedContinuation { pending.append($0) }
    }

    func answer(_ result: Result<DarkoMenuBarTree, MacMenuNote>) {
        pending.removeFirst().resume(returning: result)
    }

    func press(path: [UInt16], shownTitle: String, version: UInt32, appPID: Int32) async -> MacMenuPressOutcome {
        presses.append((path, shownTitle, version, appPID))
        return pressAnswer
    }
}

@MainActor
@Suite("Menus: MacMenuModel")
struct SillMenuModelTests {
    let top = tree(3, [item(2, "File", .submenu), item(3, "Edit", .submenu)])
    let file = tree(3, path: [2], [item(0, "New Note", key: "⌘N"), .separator(index: 1), item(2, "Open Recent", .submenu),
                                   item(3, "Print…", .disabled)])

    func rows(_ content: MacMenuState.Content) -> [MacMenuState.Row] {
        guard case .sections(let sections) = content else { return [] }
        return sections.flatMap { $0 }
    }

    /// Lets the openings started reach the model.
    func until(_ done: @MainActor () -> Bool) async {
        for _ in 0..<200 where !done() { await Task.yield() }
    }

    @Test("Equal openings join one fetch, and both get its rows")
    func joins() async {
        let source = FakeMacMenuSource()
        let model = MacMenuModel(source: source)
        model.receiveTop(top)
        let a = Task { await model.open(path: [2], title: "File", version: 3) }
        let b = Task { await model.open(path: [2], title: "File", version: 3) }
        await until { model.waitingCount == 2 && source.waiting == 1 }
        #expect(source.fetches.count == 1)
        #expect(source.fetches.first?.path == [2] && source.fetches.first?.version == 3)
        source.answer(.success(file))
        let first = await a.value, second = await b.value
        #expect(first == second)
        let got = rows(first)
        #expect(got.map(\.title) == ["New Note", "Open Recent", "Print…"])
        #expect(got.map(\.kind) == [.item, .submenu, .item])
        #expect(got[0].path == [2, 0] && got[0].key == "⌘N" && got[0].version == 3 && got[0].appPID == 42)
        #expect(!got[2].enabled)
        #expect(model.waitingCount == 0)
    }

    @Test("A top level of another version settles what waits with \"changed\"; the late answer is dropped")
    func newVersionSettles() async {
        let source = FakeMacMenuSource()
        let model = MacMenuModel(source: source)
        var changes = 0
        model.onTopChanged = { _ in changes += 1 }
        model.receiveTop(top)
        let a = Task { await model.open(path: [2], title: "File", version: 3) }
        await until { model.waitingCount == 1 && source.waiting == 1 }
        model.receiveTop(tree(4, top.items))
        #expect(await a.value == .message(MacMenuState.changedNote))
        #expect(changes == 2)
        source.answer(.success(file))                                    // nobody waits on it any more
        // Asked in the old version: settled here, no fetch.
        #expect(await model.open(path: [2], title: "File", version: 3) == .message(MacMenuState.changedNote))
        #expect(source.fetches.count == 1)
    }

    @Test("An older top level after a newer one (the bulk stream overtaken by the control stream) is dropped")
    func olderTopIgnored() async {
        let source = FakeMacMenuSource()
        let model = MacMenuModel(source: source)
        var changes = 0
        model.onTopChanged = { _ in changes += 1 }
        let newer = tree(5, [item(4, "View", .submenu)])
        model.receiveTop(newer)
        let a = Task { await model.open(path: [4], title: "View", version: 5) }
        await until { model.waitingCount == 1 && source.waiting == 1 }
        model.receiveTop(top)                                            // version 3, late
        #expect(model.state.version == 5 && model.state.menus.map(\.title) == ["View"])
        #expect(changes == 1 && model.waitingCount == 1, "nothing redrawn, nothing waiting settled")
        source.answer(.success(tree(5, path: [4], [item(0, "Zoom")])))
        #expect(rows(await a.value).map(\.title) == ["Zoom"])
        // The same version refreshes it (the app stopped answering); a newer one replaces it.
        model.receiveTop(tree(5, stale: true, newer.items))
        #expect(model.state.stale && changes == 2)
        model.receiveTop(tree(6, top.items))
        #expect(model.state.version == 6 && changes == 3)
    }

    @Test("Versions in serial-number arithmetic (RFC 1982): forward across the wrap, never back")
    func serialVersions() {
        #expect(MacMenuState.isCurrentOrNewer(4, than: 3) && MacMenuState.isCurrentOrNewer(3, than: 3))
        #expect(!MacMenuState.isCurrentOrNewer(2, than: 3))
        #expect(MacMenuState.isCurrentOrNewer(0, than: .max) && MacMenuState.isCurrentOrNewer(5, than: .max - 5))
        #expect(!MacMenuState.isCurrentOrNewer(.max, than: 0))
        #expect(!MacMenuState.isCurrentOrNewer(1 << 31, than: 0), "exactly 2³¹ apart: behind")
        var state = MacMenuState()
        let first = state.receive(tree(.max, app: "A"), note: nil)
        let wrapped = state.receive(tree(1, app: "B"), note: nil)
        #expect(first && wrapped && state.version == 1, "past the wrap: newer")
        let back = state.receive(tree(.max, app: "A"), note: nil)
        #expect(!back && state.app == "B" && state.version == 1, "back before the wrap: dropped")
        #expect(MacMenuState().accepts(tree(0)), "after a reset any version is the first")
    }

    @Test("A reset settles what waits with \"Not connected.\"")
    func resetSettles() async {
        let source = FakeMacMenuSource()
        let model = MacMenuModel(source: source)
        model.receiveTop(top)
        let a = Task { await model.open(path: [3], title: "Edit", version: 3) }
        await until { model.waitingCount == 1 && source.waiting == 1 }
        model.reset()
        #expect(await a.value == .message(MacMenuState.notConnected))
        #expect(!model.state.hasMenus)
        #expect(await model.open(path: [3], title: "Edit", version: 3) == .message(MacMenuState.notConnected))
        source.answer(.failure(MacMenuNote("late")))                     // dropped: nobody waits on it
    }

    @Test("A bar menu built from an older top level asks by its title, or the bar is rebuilt")
    func barByTitle() async {
        let source = FakeMacMenuSource()
        let model = MacMenuModel(source: source)
        var rebuilds = 0
        model.receiveTop(top)
        model.onTopChanged = { _ in rebuilds += 1 }
        model.receiveTop(tree(5, [item(2, "Notes", .submenu), item(3, "File", .submenu)]))
        let a = Task { await model.openTopMenu(builtPath: [2], title: "File") }
        await until { source.waiting == 1 }
        #expect(source.fetches.last?.path == [3] && source.fetches.last?.version == 5)
        source.answer(.success(tree(5, path: [3], [item(0, "Close")])))
        #expect(rows(await a.value).map(\.path) == [[3, 0]])
        #expect(await model.openTopMenu(builtPath: [3], title: "Edit") == .message(MacMenuState.changedNote))
        #expect(rebuilds == 2)                                           // the new top level, then no "Edit" now
    }

    @Test("Choosing: the row's version and app go to the Mac; its refusal and a stale app are told")
    func choose() async {
        let source = FakeMacMenuSource()
        let model = MacMenuModel(source: source)
        var refusals: [String] = []
        model.onRefusal = { refusals.append($0) }
        model.receiveTop(top)
        let a = Task { await model.open(path: [2], title: "File", version: 3) }
        await until { source.waiting == 1 }
        source.answer(.success(file))
        let got = rows(await a.value)
        await model.choose(got[0])
        #expect(source.presses.count == 1)
        #expect(source.presses[0].path == [2, 0] && source.presses[0].title == "New Note")
        #expect(source.presses[0].version == 3 && source.presses[0].appPID == 42)
        await model.choose(got[2])                                       // disabled: nothing
        await model.choose(got[1])                                       // a submenu: nothing
        #expect(source.presses.count == 1)

        source.pressAnswer = .refused(MacMenuNote("The Mac is locked."))
        await model.choose(got[0])
        #expect(refusals == ["Couldn’t choose New Note. The Mac is locked."])

        model.receiveTop(tree(3, stale: true, top.items))
        await model.choose(got[0])
        #expect(source.presses.count == 2)                               // refused here, not sent
        #expect(refusals.last == "Couldn’t choose New Note. Notes isn’t responding.")
    }
}
