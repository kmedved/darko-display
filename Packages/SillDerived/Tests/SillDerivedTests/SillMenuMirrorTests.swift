// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 darko-display contributors. Written for darko-display (not derived from Sill's sources):
// MenuMirror against a fake MenuReading that counts every Accessibility call it would have made.
//
// The version moves (target, top level, tree, unsubscribe); nothing is read without a subscriber; the
// locked Mac, the Apple menu, a bar menu, a path deeper than 8, another version or app, an empty title,
// a stale app and the rate are refused with zero reads or presses; a lock or a target change drops every
// kept read, and a read under way across one is not kept; a lock, a target change, the capture's app, a
// late turn or the session's word found right before AXPress refuses the press unpressed.

import Foundation
import SillMenuMirror
import Testing

/// Answers as told, and counts. A press finds its item (`duringLookup` runs then: the live reader's walk
/// can take seconds), then asks the mirror's `commit`, and only then counts an AXPress (`axPresses`).
final class FakeMenuReader: MenuReading, @unchecked Sendable {
    final class Token: Sendable {}
    typealias Hook = @MainActor @Sendable () -> Void
    private let lock = NSLock()
    private var _top: Result<MenuTopRead, MenuReadFailure>
    private var _items: [String: Result<MenuItemsRead, MenuReadFailure>] = [:]
    private var _press = MenuPressRead(outcome: .pressed)
    private var _topCalls = 0, _itemsCalls = 0, _pressCalls = 0, _axPresses = 0
    private var _duringItems: Hook?
    private var _duringLookup: Hook?
    private var _lastPress: (path: MenuPath, title: String, ancestors: [String]?)?

    init(top: [String]) {
        _top = .success(Self.topRead(top))
    }

    static func topRead(_ titles: [String]) -> MenuTopRead {
        // The bar's child 0 (the Apple menu) is never read: the menus start at 1.
        MenuTopRead(reads: titles.enumerated().map { i, t in
            MenuRead(item: RawMenuItem(title: t), index: i + 1, element: MenuElement(Token()))
        })
    }

    static func items(_ titles: [(String, submenu: Bool)]) -> MenuItemsRead {
        MenuItemsRead(reads: titles.enumerated().map { i, t in
            MenuRead(item: RawMenuItem(title: t.0, enabled: true, childCount: t.submenu ? 1 : 0,
                                       firstChildRole: t.submenu ? "AXMenu" : nil),
                     index: i, element: MenuElement(Token()))
        }, total: titles.count)
    }

    var topCalls: Int { lock.withLock { _topCalls } }
    var itemsCalls: Int { lock.withLock { _itemsCalls } }
    var pressCalls: Int { lock.withLock { _pressCalls } }
    var axPresses: Int { lock.withLock { _axPresses } }
    var calls: Int { topCalls + itemsCalls + pressCalls }
    var lastPress: (path: MenuPath, title: String, ancestors: [String]?)? { lock.withLock { _lastPress } }

    func setTop(_ result: Result<MenuTopRead, MenuReadFailure>) { lock.withLock { _top = result } }
    func setItems(_ id: String, _ result: Result<MenuItemsRead, MenuReadFailure>) { lock.withLock { _items[id] = result } }
    func setPress(_ result: MenuPressRead) { lock.withLock { _press = result } }
    func setDuringItems(_ hook: Hook?) { lock.withLock { _duringItems = hook } }
    func setDuringLookup(_ hook: Hook?) { lock.withLock { _duringLookup = hook } }

    func topLevel(pid: Int32) async -> Result<MenuTopRead, MenuReadFailure> {
        lock.withLock { _topCalls += 1; return _top }
    }

    func items(pid: Int32, opener: MenuElement?, path: MenuPath, shown: String, ancestors: [String]?,
               until: Double) async -> Result<MenuItemsRead, MenuReadFailure> {
        let (result, hook) = lock.withLock { () -> (Result<MenuItemsRead, MenuReadFailure>, Hook?) in
            _itemsCalls += 1
            return (_items[path.id] ?? .failure(.failed("no fixture")), _duringItems)
        }
        if let hook { await hook() }
        return result
    }

    func press(pid: Int32, element: MenuElement?, path: MenuPath, shownTitle: String, ancestors: [String]?,
               commit: @escaping @MainActor @Sendable () -> MenuRefusal?) async -> MenuPressRead {
        let (fixture, hook) = lock.withLock { () -> (MenuPressRead, Hook?) in
            _pressCalls += 1
            _lastPress = (path, shownTitle, ancestors)
            return (_press, _duringLookup)
        }
        // PressDecision's refusals come before the last word, as the live reader's do.
        switch fixture.outcome {
        case .pressed, .pressedNoAnswer: break
        case .refused, .moved, .withheld: return fixture
        }
        if let hook { await hook() }
        if let why = await commit() { return MenuPressRead(outcome: .withheld(why)) }
        lock.withLock { _axPresses += 1 }
        return fixture
    }
}

@MainActor
final class MirrorClock {
    var now = 100.0
}

@MainActor
final class MirrorRig {
    let clock = MirrorClock()
    var now: Double {
        get { clock.now }
        set { clock.now = newValue }
    }
    var locked = false
    var sessionSays: MenuRefusal?
    var capture: MenuMirror.Target?
    var prepared = 0
    var pushed: [MirroredMenu] = []
    var subscribedChanges: [Bool] = []
    let reader = FakeMenuReader(top: ["Notes", "File", "Edit"])
    let mirror: MenuMirror
    let notes = MenuMirror.Target(pid: 42, app: "Notes", bundleID: "com.apple.Notes")
    let mail = MenuMirror.Target(pid: 77, app: "Mail", bundleID: "com.apple.mail")

    init() {
        let clock = clock
        mirror = MenuMirror(reader: reader, clock: { clock.now }, sleep: { _ in })
        reader.setItems("2", .success(FakeMenuReader.items([("New Note", false), ("Open Recent", true), ("Save", false)])))
        reader.setItems("2.1", .success(FakeMenuReader.items([("Shopping", false)])))
        mirror.isLocked = { [unowned self] in self.locked }
        mirror.prepare = { [unowned self] in self.prepared += 1; return true }
        capture = notes
        mirror.currentTarget = { [unowned self] in self.capture }
        mirror.canCommit = { [unowned self] in self.sessionSays }
        mirror.onTopLevel = { [unowned self] in self.pushed.append($0) }
        mirror.onSubscribedChanged = { [unowned self] in self.subscribedChanges.append($0) }
    }

    /// Lets a request the mirror queued itself (a target change's read, a poll's) take its turn, then
    /// waits for it behind a subscription's own read.
    func settle() async {
        for _ in 0..<10 { await Task.yield() }
        _ = await mirror.subscribe()
    }

    /// Subscribed, the top level read, File (path [2]) read.
    func ready() async -> UInt32 {
        _ = await mirror.subscribe()
        let file = await mirror.fetch(path: [2], shownTitle: "File", version: mirror.version)
        #expect(file.status == .ok)
        return mirror.version
    }
}

@MainActor
@Suite("Menus: MenuMirror with a fake reader")
struct SillMenuMirrorTests {
    @Test("Nothing is read without a subscriber; a target change only moves the version")
    func noSubscriber() async {
        let rig = MirrorRig()
        #expect(rig.mirror.version == 1)
        rig.mirror.setTarget(rig.notes)
        #expect(rig.mirror.version == 2)
        rig.mirror.setTarget(rig.notes)                               // equal: nothing
        #expect(rig.mirror.version == 2)
        let fetched = await rig.mirror.fetch(path: [2], shownTitle: "File", version: 2)
        #expect(fetched.status == .changed)
        let pressed = await rig.mirror.press(path: [2, 2], shownTitle: "Save", version: 2, appPID: 42)
        #expect(pressed.outcome == .changed)
        rig.mirror.polled()
        await Task.yield()
        #expect(rig.reader.calls == 0)
        #expect(rig.prepared == 0)
        #expect(rig.pushed.isEmpty)
    }

    @Test("Subscribing reads the top level now: the bar's menus from 1, never the Apple menu")
    func subscribe() async {
        let rig = MirrorRig()
        let top = await rig.mirror.subscribe()
        #expect(top.kind == .top)
        #expect(top.status == .ok)
        #expect(top.appPID == 42 && top.app == "Notes" && top.bundleID == "com.apple.Notes")
        #expect(top.items.map(\.title) == ["Notes", "File", "Edit"])
        #expect(top.items.map(\.index) == [1, 2, 3])
        #expect(top.items.allSatisfy { $0.submenu })
        #expect(top.version == rig.mirror.version)
        #expect(rig.reader.topCalls == 1)
        #expect(rig.mirror.subscribed)
        #expect(rig.subscribedChanges == [true])
        #expect(rig.pushed.isEmpty)                                    // the answer is not a push
    }

    @Test("A fetch reads its menu; one within a second is answered from the cache")
    func fetchAndCache() async {
        let rig = MirrorRig()
        let v = await rig.ready()
        #expect(rig.reader.itemsCalls == 1)
        #expect(rig.prepared == 1)
        rig.now += 0.5
        let again = await rig.mirror.fetch(path: [2], shownTitle: "File", version: v)
        #expect(again.kind == .menu && again.path == [2] && again.status == .ok)
        #expect(again.items.map(\.title) == ["New Note", "Open Recent", "Save"])
        #expect(again.items[1].submenu)
        #expect(rig.reader.itemsCalls == 1)
        #expect(rig.mirror.counters.cached == 1)
        rig.now += 1
        _ = await rig.mirror.fetch(path: [2], shownTitle: "File", version: v)
        #expect(rig.reader.itemsCalls == 2)
        // A submenu below: read under the titles shown on the way.
        let recent = await rig.mirror.fetch(path: [2, 1], shownTitle: "Open Recent", version: v)
        #expect(recent.items.map(\.title) == ["Shopping"])
    }

    @Test("Refused with zero reads: locked, the Apple menu, deeper than 8, another version, an empty title")
    func fetchRefusals() async {
        let rig = MirrorRig()
        let v = await rig.ready()
        let before = rig.reader.calls
        let prepared = rig.prepared
        rig.now += 5                                                    // nothing fresh in the cache
        #expect(await rig.mirror.fetch(path: [0], shownTitle: "Apple", version: v).status == .changed)
        #expect(await rig.mirror.fetch(path: [0, 1], shownTitle: "About This Mac", version: v).status == .changed)
        #expect(await rig.mirror.fetch(path: [2, 1, 1, 1, 1, 1, 1, 1, 1], shownTitle: "Deep", version: v).status == .changed)
        #expect(await rig.mirror.fetch(path: [], shownTitle: "File", version: v).status == .changed)
        #expect(await rig.mirror.fetch(path: [2], shownTitle: "File", version: v &+ 1).status == .changed)
        #expect(await rig.mirror.fetch(path: [2], shownTitle: "", version: v).status == .changed)
        rig.locked = true
        let locked = await rig.mirror.fetch(path: [2], shownTitle: "File", version: v)
        #expect(locked.status == .locked)
        #expect(locked.note == "The Mac is locked.")
        #expect(rig.reader.calls == before)
        #expect(rig.prepared == prepared)
        #expect(rig.mirror.version == v)
    }

    @Test("Press: a leaf in this version, under the titles shown; refusals make no Accessibility call")
    func press() async {
        let rig = MirrorRig()
        let v = await rig.ready()
        let pressed = await rig.mirror.press(path: [2, 2], shownTitle: "Save", version: v, appPID: 42)
        #expect(pressed == MenuMirror.PressAnswer(version: v, outcome: .pressed))
        #expect(rig.reader.pressCalls == 1)
        #expect(rig.reader.lastPress?.path.id == "2.2")
        #expect(rig.reader.lastPress?.ancestors == ["File"])
        #expect(rig.mirror.counters.presses == 1)

        let refusals: [([Int], String, UInt32, Int32, MenuOutcome)] = [
            ([2], "File", v, 42, .changed),                              // one of the bar's menus
            ([0, 1], "About This Mac", v, 42, .changed),                 // the Apple menu
            ([2, 1, 1, 1, 1, 1, 1, 1, 1], "Deep", v, 42, .changed),      // deeper than 8
            ([2, 2], "", v, 42, .changed),                               // an empty title
            ([2, 2], "Save", v &+ 1, 42, .changed),                      // another version
            ([2, 2], "Save", v, 77, .changed),                           // another app
        ]
        for (path, title, version, pid, outcome) in refusals {
            let answer = await rig.mirror.press(path: path, shownTitle: title, version: version, appPID: pid)
            #expect(answer.outcome == outcome, "\(path) \(title)")
        }
        rig.locked = true
        let locked = await rig.mirror.press(path: [2, 2], shownTitle: "Save", version: v, appPID: 42)
        #expect(locked.outcome == .locked)
        #expect(locked.note == "The Mac is locked.")
        #expect(rig.reader.pressCalls == 1)
    }

    @Test("A lock drops every kept read: locked answers with no call; after the unlock nothing from before it")
    func lockDropsCache() async {
        let rig = MirrorRig()
        let v = await rig.ready()                                       // File read and kept
        let calls = rig.reader.calls
        let prepared = rig.prepared
        rig.locked = true
        let locked = await rig.mirror.fetch(path: [2], shownTitle: "File", version: v)   // within the kept read's second
        #expect(locked.status == .locked && locked.items.isEmpty && locked.note == "The Mac is locked.")
        #expect(rig.reader.calls == calls && rig.prepared == prepared)
        rig.locked = false
        let after = await rig.mirror.fetch(path: [2], shownTitle: "File", version: v)
        #expect(after.status == .ok)
        #expect(rig.reader.itemsCalls == 2)                             // read afresh
        #expect(rig.mirror.counters.cached == 0)

        // The glue's lock monitor alone (no fetch while locked): the kept read goes all the same.
        rig.mirror.screenLockChanged(true)
        rig.mirror.screenLockChanged(false)
        _ = await rig.mirror.fetch(path: [2], shownTitle: "File", version: v)
        #expect(rig.reader.itemsCalls == 3 && rig.mirror.counters.cached == 0)
        rig.mirror.invalidateCache()
        _ = await rig.mirror.fetch(path: [2], shownTitle: "File", version: v)
        #expect(rig.reader.itemsCalls == 4 && rig.mirror.counters.cached == 0)
    }

    @Test("Locked while it read, or while its app came forward: locked, nothing sent or kept")
    func lockedDuringFetch() async {
        let rig = MirrorRig()
        let v = await rig.ready()
        rig.now += 5
        rig.reader.setDuringItems { [unowned rig] in rig.locked = true }
        let read = await rig.mirror.fetch(path: [2], shownTitle: "File", version: v)
        #expect(read.status == .locked && read.items.isEmpty)
        #expect(rig.reader.itemsCalls == 2)
        rig.reader.setDuringItems(nil)
        rig.locked = false
        _ = await rig.mirror.fetch(path: [2], shownTitle: "File", version: v)
        #expect(rig.reader.itemsCalls == 3 && rig.mirror.counters.cached == 0)   // the locked read was not kept

        // A read kept while the app was not frontmost answers only while it still is not: here the app
        // stays back, but the Mac locked while it was asked forward.
        let back = MirrorRig()
        back.mirror.prepare = { false }
        let w = await back.ready()
        back.mirror.prepare = { [unowned back] in back.locked = true; return false }
        let answer = await back.mirror.fetch(path: [2], shownTitle: "File", version: w)
        #expect(answer.status == .locked && answer.items.isEmpty)
        #expect(back.reader.itemsCalls == 1 && back.mirror.counters.cached == 0)
    }

    @Test("A target change drops every kept read, and a read under way across one is not kept")
    func targetChangeDropsCache() async {
        let rig = MirrorRig()
        let v = await rig.ready()
        // Another window of the same app: the same version, but nothing kept answers.
        rig.mirror.setTarget(MenuMirror.Target(pid: 42, app: "Notes", bundleID: "com.apple.Notes", window: 9))
        #expect(rig.mirror.version == v)
        let again = await rig.mirror.fetch(path: [2], shownTitle: "File", version: v)
        #expect(again.status == .ok)
        #expect(rig.reader.itemsCalls == 2 && rig.mirror.counters.cached == 0)

        // The window changes while File is read: its answer goes (same menus), but is not kept.
        rig.now += 5
        rig.reader.setDuringItems { [unowned rig] in
            rig.mirror.setTarget(MenuMirror.Target(pid: 42, app: "Notes", bundleID: "com.apple.Notes", window: 10))
        }
        #expect(await rig.mirror.fetch(path: [2], shownTitle: "File", version: v).status == .ok)
        rig.reader.setDuringItems(nil)
        _ = await rig.mirror.fetch(path: [2], shownTitle: "File", version: v)
        #expect(rig.reader.itemsCalls == 4 && rig.mirror.counters.cached == 0)

        // Another app: the version moves, and the old one's paths are refused unread.
        rig.mirror.setTarget(rig.mail)
        #expect(await rig.mirror.fetch(path: [2], shownTitle: "File", version: v).status == .changed)
        #expect(rig.reader.itemsCalls == 4)
        await rig.settle()                                              // the new app's top-level read
    }

    @Test("Right before AXPress: a lock, a target change, the capture's app, a late turn or the session's word refuse it unpressed")
    func pressLastWord() async {
        func save(_ rig: MirrorRig, _ v: UInt32) async -> MenuMirror.PressAnswer {
            rig.now += 1                                                // within the press rate
            return await rig.mirror.press(path: [2, 2], shownTitle: "Save", version: v, appPID: 42)
        }
        // While its app came forward: nothing reaches the reader.
        let lockedRig = MirrorRig()
        var v = await lockedRig.ready()
        lockedRig.mirror.prepare = { [unowned lockedRig] in lockedRig.locked = true; return true }
        #expect(await save(lockedRig, v).outcome == .locked)
        #expect(lockedRig.reader.pressCalls == 0)

        let window = MirrorRig()
        v = await window.ready()
        window.mirror.prepare = { [unowned window] in
            window.mirror.setTarget(MenuMirror.Target(pid: 42, app: "Notes", bundleID: "com.apple.Notes", window: 9))
            return true
        }
        #expect(await save(window, v).outcome == .changed)               // another window: its key window took it
        #expect(window.reader.pressCalls == 0)

        let other = MirrorRig()
        v = await other.ready()
        other.mirror.prepare = { [unowned other] in other.mirror.setTarget(other.mail); return true }
        #expect(await save(other, v).outcome == .changed)
        #expect(other.reader.pressCalls == 0)
        await other.settle()                                            // the new app's top-level read

        let capture = MirrorRig()
        v = await capture.ready()
        capture.capture = capture.mail                                  // the capture moved; the glue hasn't said yet
        #expect(await save(capture, v).outcome == .changed)
        #expect(capture.reader.pressCalls == 0)

        let session = MirrorRig()
        v = await session.ready()
        session.sessionSays = .notAllowed
        let notAllowed = await save(session, v)
        #expect(notAllowed.outcome == .notAllowed && notAllowed.note == MenuRefusal.notAllowedNote)
        session.sessionSays = .locked
        #expect(await save(session, v).outcome == .locked)
        #expect(session.reader.pressCalls == 0)
        session.sessionSays = nil
        #expect(await save(session, v).outcome == .pressed)
        #expect(session.reader.pressCalls == 1 && session.reader.axPresses == 1)

        let late = MirrorRig()
        v = await late.ready()
        late.mirror.prepare = { [unowned late] in late.now += 4.5; return true }
        #expect(await save(late, v).outcome == .late)
        #expect(late.reader.pressCalls == 0)

        // While the reader found the item: asked, refused, and no AXPress.
        let lookup = MirrorRig()
        v = await lookup.ready()
        lookup.reader.setDuringLookup { [unowned lookup] in lookup.locked = true }
        #expect(await save(lookup, v).outcome == .locked)
        lookup.locked = false
        lookup.reader.setDuringLookup { [unowned lookup] in lookup.sessionSays = .notAllowed }
        #expect(await save(lookup, v).outcome == .notAllowed)
        lookup.sessionSays = nil
        lookup.reader.setDuringLookup { [unowned lookup] in
            lookup.mirror.setTarget(MenuMirror.Target(pid: 42, app: "Notes", bundleID: "com.apple.Notes", window: 9))
        }
        #expect(await save(lookup, v).outcome == .changed)
        lookup.reader.setDuringLookup { [unowned lookup] in lookup.now += 4.5 }
        #expect(await save(lookup, v).outcome == .late)
        lookup.reader.setDuringLookup { [unowned lookup] in lookup.mirror.unsubscribe() }
        #expect(await save(lookup, v).outcome == .changed)
        #expect(lookup.reader.pressCalls == 5 && lookup.reader.axPresses == 0)
        #expect(lookup.mirror.counters.presses == 0)
        #expect(lookup.mirror.version == v + 1)                         // only the unsubscribe moved it
    }

    @Test("Press: the reader's refusals come back as the wire's outcomes")
    func pressOutcomes() async {
        let rig = MirrorRig()
        let v = await rig.ready()
        rig.reader.setPress(MenuPressRead(outcome: .refused(.disabled)))
        #expect(await rig.mirror.press(path: [2, 2], shownTitle: "Save", version: v, appPID: 42).outcome == .disabled)
        rig.reader.setPress(MenuPressRead(outcome: .pressedNoAnswer))
        #expect(await rig.mirror.press(path: [2, 2], shownTitle: "Save", version: v, appPID: 42).outcome == .pressedNoAnswer)
        #expect(rig.mirror.version == v)
        rig.reader.setPress(MenuPressRead(outcome: .moved))
        let moved = await rig.mirror.press(path: [2, 2], shownTitle: "Save", version: v, appPID: 42)
        #expect(moved.outcome == .changed)
        #expect(rig.mirror.version == v + 1)                             // the tree changed
    }

    @Test("Rates: 20 fetches and 4 presses a second, the rest tooMany with no read")
    func rates() async {
        let rig = MirrorRig()
        let v = await rig.ready()
        rig.now += 2
        for _ in 0..<4 {
            #expect(await rig.mirror.press(path: [2, 2], shownTitle: "Save", version: v, appPID: 42).outcome == .pressed)
        }
        #expect(await rig.mirror.press(path: [2, 2], shownTitle: "Save", version: v, appPID: 42).outcome == .tooMany)
        #expect(rig.reader.pressCalls == 4)
        for _ in 0..<20 { _ = await rig.mirror.fetch(path: [2], shownTitle: "File", version: v) }
        let reads = rig.reader.itemsCalls
        #expect(await rig.mirror.fetch(path: [2], shownTitle: "File", version: v).status == .tooMany)
        #expect(rig.reader.itemsCalls == reads)
    }

    @Test("The version moves: another app, a changed top level, a tree changed in place, an unsubscribe")
    func versionMoves() async {
        let rig = MirrorRig()
        let v = await rig.ready()
        // Another app: the version moves, and its top level is pushed once read.
        rig.mirror.setTarget(rig.mail)
        #expect(rig.mirror.version == v + 1)
        await rig.settle()
        #expect(rig.pushed.last?.appPID == 77)
        #expect(rig.pushed.last?.version == v + 1)

        // Another window of the same app: the same version.
        rig.mirror.setTarget(MenuMirror.Target(pid: 77, app: "Mail", bundleID: "com.apple.mail", window: 5))
        #expect(rig.mirror.version == v + 1)

        // A re-read finds the top level changed: the version moves.
        rig.reader.setTop(.success(FakeMenuReader.topRead(["Mail", "File", "Edit", "Mailbox"])))
        rig.now += 5
        let fetched = await rig.mirror.fetch(path: [2], shownTitle: "File", version: v + 1)
        #expect(fetched.status == .changed)
        #expect(rig.mirror.version == v + 2)
        #expect(rig.pushed.last?.items.count == 4)

        // A submenu read again under another title: the tree changed below the top level.
        let w = rig.mirror.version
        rig.now += 5
        #expect(await rig.mirror.fetch(path: [2], shownTitle: "File", version: w).status == .ok)
        rig.reader.setItems("2", .success(FakeMenuReader.items([("New Note", false), ("Open Shared", true), ("Save", false)])))
        rig.now += 5
        #expect(await rig.mirror.fetch(path: [2], shownTitle: "File", version: w).status == .changed)
        #expect(rig.mirror.version == w + 1)

        // Leaving: the version moves, and what comes after is answered at once, unread.
        let calls = rig.reader.calls
        rig.mirror.unsubscribe()
        #expect(rig.subscribedChanges == [true, false])
        #expect(rig.mirror.version == w + 2)
        #expect(!rig.mirror.subscribed)
        #expect(await rig.mirror.fetch(path: [2], shownTitle: "File", version: w + 2).status == .changed)
        #expect(rig.reader.calls == calls)
    }

    @Test("Not answering: stale; presses refused unread; a poll that reads again clears it")
    func stale() async {
        let rig = MirrorRig()
        let v = await rig.ready()
        rig.reader.setItems("3", .failure(.notAnswering))
        let edit = await rig.mirror.fetch(path: [3], shownTitle: "Edit", version: v)
        #expect(edit.status == .notAnswering && edit.stale)
        #expect(edit.note == "Notes isn’t responding.")
        #expect(rig.pushed.last?.stale == true)
        #expect(rig.mirror.counters.axTimeouts == 1)
        let pressed = await rig.mirror.press(path: [2, 2], shownTitle: "Save", version: v, appPID: 42)
        #expect(pressed.outcome == .notAnswering)
        #expect(rig.reader.pressCalls == 0)
        let tops = rig.reader.topCalls
        rig.mirror.polled()
        await rig.settle()
        #expect(rig.reader.topCalls == tops + 2)                          // the poll's, then the settle's
        #expect(rig.pushed.last?.stale == false)                          // pushed by the poll's read
        #expect(rig.mirror.version == v)
    }

    @Test("Past its Viewer's wait: refused late, nothing read")
    func late() async {
        let rig = MirrorRig()
        let v = await rig.ready()
        rig.now += 5
        rig.mirror.prepare = { [unowned rig] in rig.now += 4.5; return true }   // the activation took too long
        let reads = rig.reader.itemsCalls
        let answer = await rig.mirror.fetch(path: [3], shownTitle: "Edit", version: v)
        #expect(answer.status == .late)
        #expect(rig.reader.itemsCalls == reads)
    }

    @Test("No Accessibility: the top level says so with Darko Host's note")
    func notTrusted() async {
        let rig = MirrorRig()
        rig.reader.setTop(.failure(.notTrusted))
        let top = await rig.mirror.subscribe()
        #expect(top.status == .notTrusted)
        #expect(top.items.isEmpty)
        #expect(top.note.contains("Darko Host"))
    }
}
