// Derived from Sill (github.com/Saffsanity/sill) Tests/checks/menus/main.swift (its MenuCache, PressDecision, SubmenuRecord, RequestRate and RequestDeadline checks) at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display.
// SPDX-License-Identifier: Apache-2.0
//
// The mirror's pure rules: the cache, the press's order, the tree's record, the rate and the deadline.

import DarkoCore
import SillMenuMirror
import Testing

private func path(_ indexes: UInt16...) -> MenuPath { MenuPath(indexes)! }

@Suite("Menus: MenuPolicy")
struct SillMenuPolicyTests {
    let items = [DarkoMenuBarItem(index: 0, title: "New")]

    func entry(_ title: String = "File", at: Double, frontmost: Bool) -> MenuCache.Entry {
        MenuCache.Entry(title: title, items: items, more: 0, at: at, appWasFrontmost: frontmost)
    }

    @Test("Cache: fresh under a second, under its own title, frontmost reads answer either way")
    func cacheFresh() {
        var cache = MenuCache()
        cache.store(path(2), entry(at: 10, frontmost: true))
        #expect(cache.fresh(path(2), title: "File", now: 10.5, frontmostNow: true) != nil)
        #expect(cache.fresh(path(2), title: "File", now: 10.5, frontmostNow: false) != nil)
        #expect(cache.fresh(path(2), title: "File", now: 11.0, frontmostNow: true) == nil)      // a second old
        #expect(cache.fresh(path(2), title: "Edit", now: 10.5, frontmostNow: true) == nil)      // another title
        #expect(cache.fresh(path(3), title: "File", now: 10.5, frontmostNow: true) == nil)
        cache.clear()
        #expect(cache.fresh(path(2), title: "File", now: 10.5, frontmostNow: true) == nil)
    }

    @Test("Cache: a read made in the background answers only a background ask; the frontmost one waits it out")
    func cacheBackground() {
        var cache = MenuCache()
        cache.store(path(2), entry(at: 10, frontmost: false))
        #expect(cache.fresh(path(2), title: "File", now: 10.2, frontmostNow: false) != nil)
        #expect(cache.fresh(path(2), title: "File", now: 10.2, frontmostNow: true) == nil)
        #expect(abs(cache.wait(path(2), now: 10.2) - 0.85) < 1e-9)
        #expect(cache.wait(path(2), now: 11.1) == 0)
        cache.store(path(4), entry(at: 10, frontmost: true))
        #expect(cache.wait(path(4), now: 10.2) == 0)
        #expect(cache.wait(path(9), now: 10.2) == 0)
    }

    @Test("ShownTitle: empty or missing never matches")
    func shownTitle() {
        #expect(ShownTitle.matches(now: "Save", shown: "Save"))
        #expect(!ShownTitle.matches(now: "Save", shown: "Save As…"))
        #expect(!ShownTitle.matches(now: "", shown: ""))
        #expect(!ShownTitle.matches(now: nil, shown: nil))
    }

    @Test("PressDecision: the title first, then a leaf, then enabled")
    func pressOrder() {
        func refusal(_ now: String?, shown: String, enabled: Bool?, hasChildren: Bool = false) -> MenuRefusal? {
            PressDecision.refusal(current: now, shown: shown, enabled: enabled, hasChildren: hasChildren)
        }
        // 1. Title: a retitled, disabled submenu reads as changed.
        #expect(refusal("Undo Paste", shown: "Undo Typing", enabled: false, hasChildren: true) == .changed)
        #expect(refusal(nil, shown: "Save", enabled: true) == .changed)
        #expect(refusal("", shown: "", enabled: true) == .changed)
        // 2. A leaf only, before enabled.
        #expect(refusal("Open Recent", shown: "Open Recent", enabled: false, hasChildren: true) == .changed)
        // 3. Enabled.
        #expect(refusal("Save", shown: "Save", enabled: false) == .disabled)
        // Pressed. A missing AXEnabled presses.
        #expect(refusal("Save", shown: "Save", enabled: true) == nil)
        #expect(refusal("Save", shown: "Save", enabled: nil) == nil)
    }

    func submenu(_ index: UInt16, _ title: String) -> DarkoMenuBarItem { DarkoMenuBarItem(index: index, flags: .submenu, title: title) }

    @Test("SubmenuRecord: a submenu moved or retitled within a version is a tree change")
    func submenuRecord() {
        var record = SubmenuRecord()
        #expect(record.read(menu: path(4), items: [submenu(2, "Open Recent"), DarkoMenuBarItem(index: 3, title: "Save")], examined: 10) == true)
        #expect(record.title(of: path(4, 2)) == "Open Recent")
        #expect(record.title(of: path(4, 3)) == nil)            // leaves are not recorded
        #expect(record.title(of: path(4)) == nil)               // the bar's menus are the top level's
        #expect(record.count == 1)
        // The same again: fine.
        #expect(record.read(menu: path(4), items: [submenu(2, "Open Recent")], examined: 10) == true)
        // An item added above it: "Open Recent" moved to 3, another title at 2.
        #expect(record.read(menu: path(4), items: [DarkoMenuBarItem(index: 2, title: "New Tab"), submenu(3, "Open Recent")], examined: 10) == false)
        #expect(record.title(of: path(4, 3)) == nil)            // nothing recorded on a change
        // A read that stops before the recorded place says nothing about it.
        #expect(record.read(menu: path(4), items: [submenu(0, "Share")], examined: 2) == true)
        #expect(record.count == 2)
        record.clear()
        #expect(record.count == 0 && record.title(of: path(4, 2)) == nil)
    }

    @Test("SubmenuRecord: past its limit the version moves")
    func submenuLimit() {
        var record = SubmenuRecord()
        let many = (0..<SubmenuRecord.limit).map { submenu(UInt16($0), "M\($0)") }
        #expect(record.read(menu: path(1), items: many, examined: many.count) == true)
        #expect(record.count == SubmenuRecord.limit)
        #expect(record.read(menu: path(2), items: [submenu(0, "One more")], examined: 1) == false)
    }

    @Test("RequestRate: 20 fetches and 4 presses a second; refusals don't count; one ignored line a second")
    func rate() {
        var rate = RequestRate()
        for i in 0..<20 { #expect(rate.allowFetch(now: 5 + Double(i) * 0.01) == true) }
        #expect(rate.allowFetch(now: 5.5) == false)
        #expect(rate.allowFetch(now: 5.9) == false)
        #expect(rate.allowFetch(now: 6.0) == true)                      // the first fell out of the second
        for _ in 0..<4 { #expect(rate.allowPress(now: 7) == true) }
        #expect(rate.allowPress(now: 7.5) == false)
        #expect(rate.allowPress(now: 8) == true)
        #expect(rate.ignoredLineDue(now: 1) == true)
        #expect(rate.ignoredLineDue(now: 1.9) == false)
        #expect(rate.ignoredLineDue(now: 2.0) == true)
    }

    @Test("RequestDeadline: the Viewer's 4 s less a margin")
    func deadline() {
        #expect(!RequestDeadline.expired(waited: 3.8))
        #expect(RequestDeadline.expired(waited: 3.9))
    }

    @Test("Refusals: notes, wire outcomes and statuses")
    func refusals() {
        #expect(MenuRefusal.locked.note(app: "Notes") == "The Mac is locked.")
        #expect(MenuRefusal.locked.outcome == .locked && MenuRefusal.locked.status == .locked)
        #expect(MenuRefusal.notTrusted.note(app: "") .contains("Darko Host"))
        #expect(MenuRefusal.gone.note(app: "") == "The app is no longer open.")
        #expect(MenuRefusal.notAnswering.note(app: "Xcode") == "Xcode isn’t responding.")
        #expect(MenuRefusal.late(4.2).outcome == .late && MenuRefusal.late(4.2).note(app: "") == MenuRefusal.tooManyNote)
        #expect(MenuRefusal.disabled.outcome == .disabled && MenuRefusal.disabled.status == .changed)
        #expect(MenuRefusal.failed("x").outcome == .failed)
        #expect(MenuReadFailure.moved.refusal == .changed)
        #expect(MenuReadFailure.notShown(found: "x").refusal == .changed)
    }

    @Test("MenuLog: the app, each menu and the item; nil for any unknown")
    func log() {
        #expect(MenuLog.path(app: "Code", titles: ["File", "Save"]) == "Code › File › Save")
        #expect(MenuLog.path(app: "Code", titles: ["File", nil]) == nil)
        #expect(MenuLog.path(app: "Code", titles: ["File", ""]) == nil)
    }
}
