// Derived from Sill (github.com/Saffsanity/sill) Tests/checks/menus/main.swift at 16a7d44 (its MenuCache, PressDecision, SubmenuRecord, RequestRate and RequestDeadline checks). Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display: Swift Testing; the refusals' wire outcomes and statuses, the Accessibility timeouts' split and the .locked refusal are checked too.
// SPDX-License-Identifier: Apache-2.0
//
// The mirror's pure rules: the cache, the press's order, the tree's record, the rate and the deadline.

import SillMenuMirror
import Testing

@Suite("Menus: MenuPolicy")
struct SillMenuPolicyTests {
    let items = [MirroredMenuItem(index: 0, title: "New")]

    func entry(_ title: String = "File", at: Double, frontmost: Bool) -> MenuCache.Entry {
        MenuCache.Entry(title: title, items: items, more: 0, at: at, appWasFrontmost: frontmost)
    }

    @Test("Limits: per-element timeouts, never one for the whole process")
    func limits() {
        #expect(MenuLimits.attributeTimeout == 0.25)
        #expect(MenuLimits.openTimeout == 1.0)
        #expect(MenuLimits.readBudget == 1.5)
        #expect(MenuLimits.maxDepth == 8)
        #expect(MenuLimits.maxMenus == 32)
        #expect(MenuLimits.maxItems == 500)
    }

    @Test("Cache: fresh under a second, under its own title, frontmost reads answer either way")
    func cacheFresh() {
        var cache = MenuCache()
        cache.store("2", entry(at: 10, frontmost: true))
        #expect(cache.fresh("2", title: "File", now: 10.5, frontmostNow: true) != nil)
        #expect(cache.fresh("2", title: "File", now: 10.5, frontmostNow: false) != nil)
        #expect(cache.fresh("2", title: "File", now: 11.0, frontmostNow: true) == nil)      // a second old
        #expect(cache.fresh("2", title: "Edit", now: 10.5, frontmostNow: true) == nil)      // another title
        #expect(cache.fresh("3", title: "File", now: 10.5, frontmostNow: true) == nil)
        cache.clear()
        #expect(cache.isEmpty)
    }

    @Test("Cache: a read made in the background answers only a background ask; the frontmost one waits it out")
    func cacheBackground() {
        var cache = MenuCache()
        cache.store("2", entry(at: 10, frontmost: false))
        #expect(cache.fresh("2", title: "File", now: 10.2, frontmostNow: false) != nil)
        #expect(cache.fresh("2", title: "File", now: 10.2, frontmostNow: true) == nil)
        #expect(abs(cache.wait("2", now: 10.2) - 0.85) < 1e-9)
        #expect(cache.wait("2", now: 11.1) == 0)
        cache.store("4", entry(at: 10, frontmost: true))
        #expect(cache.wait("4", now: 10.2) == 0)
        #expect(cache.wait("9", now: 10.2) == 0)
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
        // 1. Title: a retitled, disabled submenu reads as changed.
        #expect(PressDecision.decide(elementValid: true, current: "Undo Paste", shown: "Undo Typing", enabled: false, hasChildren: true) == .refuse(.changed))
        #expect(PressDecision.decide(elementValid: true, current: nil, shown: "Save", enabled: true, hasChildren: false) == .refuse(.changed))
        #expect(PressDecision.decide(elementValid: true, current: "", shown: "", enabled: true, hasChildren: false) == .refuse(.changed))
        // 2. A leaf only, before enabled.
        #expect(PressDecision.decide(elementValid: true, current: "Open Recent", shown: "Open Recent", enabled: false, hasChildren: true) == .refuse(.changed))
        // 3. Enabled.
        #expect(PressDecision.decide(elementValid: true, current: "Save", shown: "Save", enabled: false, hasChildren: false) == .refuse(.disabled))
        // Pressed: the kept element, or the one found again by its path. A missing AXEnabled presses.
        #expect(PressDecision.decide(elementValid: true, current: "Save", shown: "Save", enabled: true, hasChildren: false) == .press)
        #expect(PressDecision.decide(elementValid: false, current: "Save", shown: "Save", enabled: nil, hasChildren: false) == .pressFound)
    }

    @Test("SubmenuRecord: a submenu moved or retitled within a version is a tree change")
    func submenuRecord() {
        var record = SubmenuRecord()
        #expect(record.read(menu: "4", found: [(2, "Open Recent", true), (3, "Save", false)], examined: 10) == true)
        #expect(record.title(of: "4.2") == "Open Recent")
        #expect(record.title(of: "4.3") == nil)                 // leaves are not recorded
        #expect(record.title(of: "4") == nil)                   // the bar's menus are the top level's
        #expect(record.count == 1)
        // The same again: fine.
        #expect(record.read(menu: "4", found: [(2, "Open Recent", true)], examined: 10) == true)
        // An item added above it: "Open Recent" moved to 3, another title at 2.
        #expect(record.read(menu: "4", found: [(2, "New Tab", false), (3, "Open Recent", true)], examined: 10) == false)
        #expect(record.title(of: "4.3") == nil)                 // nothing recorded on a change
        // A read that stops before the recorded place says nothing about it.
        #expect(record.read(menu: "4", found: [(0, "Share", true)], examined: 2) == true)
        #expect(record.count == 2)
        record.clear()
        #expect(record.count == 0 && record.title(of: "4.2") == nil)
    }

    @Test("SubmenuRecord: past its limit the version moves")
    func submenuLimit() {
        var record = SubmenuRecord()
        let many = (0..<SubmenuRecord.limit).map { (index: $0, title: "M\($0)", submenu: true) }
        #expect(record.read(menu: "1", found: many, examined: many.count) == true)
        #expect(record.count == SubmenuRecord.limit)
        #expect(record.read(menu: "2", found: [(0, "One more", true)], examined: 1) == false)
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

    @Test("RequestDeadline: 4 s, or four worst round trips; less one round trip and the margin")
    func deadline() {
        #expect(RequestDeadline.wait(rttMs: nil) == 4)
        #expect(RequestDeadline.wait(rttMs: -5) == 4)
        #expect(RequestDeadline.wait(rttMs: 2000) == 8)
        #expect(abs(RequestDeadline.answerBy(rttMs: nil) - 3.9) < 1e-9)
        #expect(abs(RequestDeadline.answerBy(rttMs: 200) - 3.7) < 1e-9)
        #expect(!RequestDeadline.expired(waited: 3.6, rttMs: 200))
        #expect(RequestDeadline.expired(waited: 3.7, rttMs: 200))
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
