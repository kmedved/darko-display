// Copyright 2026 darko-display contributors. Licensed under the Apache License 2.0.
// SPDX-License-Identifier: Apache-2.0
//
// WindowAaResizer on a stand-in Mac: per-window Aa in place and on the stage, the clamps and the scale
// they leave, Aa Off, the shared window changing, Glass Act's own virtual display taking the stage away,
// a lock that leaves a way back pending until the unlock, Quit; then the pure parts (WindowAaGeometry,
// VirtualDisplaySize, AXWindowMatch) and WindowAaShutdown's quit and signal paths.

#if os(macOS)
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import SillWindowResize
import Testing

@MainActor
@Suite("WindowAaResizer: in place")
struct WindowAaResizerInPlaceTests {
    let home = R(100, 100, 1200, 800)

    /// A Mac with window 7 at `home`, shared by Glass Act.
    func shared(_ configure: (FakeMac) -> Void = { _ in }) async -> (FakeMac, WindowAaResizer<FakeMac>) {
        let mac = FakeMac()
        mac.add(7, home)
        configure(mac)
        let resizer = WindowAaResizer(system: mac, store: temporaryLedger())
        await resizer.captureTargetChanged(windowID: 7)
        return (mac, resizer)
    }

    func aa(_ aa: UInt16, _ w: UInt16 = 1200, _ h: UInt16 = 750, seq: UInt16 = 1, window: CGWindowID = 7) -> WindowAaRequest {
        WindowAaRequest(seq: seq, windowID: window, enabled: true, aaX100: aa, paneWidth: w, paneHeight: h)
    }

    func off(_ window: CGWindowID = 7, seq: UInt16 = 2) -> WindowAaRequest {
        WindowAaRequest(seq: seq, windowID: window, enabled: false, aaX100: 100, paneWidth: 1200, paneHeight: 750)
    }

    @Test("Aa 1.5 on a 1200×750 pane: the window is 800×500, where it was; the ledger file has it")
    func inPlace() async {
        let (mac, resizer) = await shared()
        let result = await resizer.apply(aa(150, seq: 41))
        #expect(result == WindowAaResult(seq: 41, windowID: 7, status: .applied, flags: [], appliedAaX100: 150,
                                         actualWidth: 800, actualHeight: 500, stageDisplayID: 0))
        #expect(mac.frameOf(7) == R(100, 100, 800, 500))
        #expect(resizer.fittedInPlace == [7] && resizer.state(of: 7) == result)
        let onDisk = WindowLedgerStore(url: resizer.store.url).entry(7)
        #expect(onDisk?.original == home && onDisk?.set == R(100, 100, 800, 500) && onDisk?.staged == false && onDisk?.pendingAsked == nil)
        // A second step of the slider re-fits from where it is; the frame it goes back to is kept.
        let again = await resizer.apply(aa(200, seq: 42))
        #expect(again.status == .applied && again.appliedAaX100 == 200 && again.actualWidth == 600 && again.actualHeight == 375)
        #expect(WindowLedgerStore(url: resizer.store.url).entry(7)?.original == home)
        #expect(resizer.mode == .inPlace && resizer.caps == WindowAaCaps(accessibility: true, stageAvailable: false, stageEnabled: false, stageDisplayID: 0))
    }

    @Test("Aa Off: back whole where it was, the ledger file gone")
    func aaOff() async {
        let (mac, resizer) = await shared()
        _ = await resizer.apply(aa(150))
        let result = await resizer.apply(off())
        #expect(result == WindowAaResult(seq: 2, windowID: 7, status: .off, flags: [], appliedAaX100: 0,
                                         actualWidth: 1200, actualHeight: 800, stageDisplayID: 0))
        #expect(mac.frameOf(7) == home && resizer.fittedInPlace.isEmpty)
        #expect(resizer.store.isEmpty && !FileManager.default.fileExists(atPath: resizer.store.url.path))
        let writes = mac.writes.count
        #expect(resizer.applyInPlace(off(seq: 3)).status == .off && mac.writes.count == writes, "Off again writes nothing")
    }

    @Test("held at the least window: minClamped, and the scale it leaves")
    func minClampedByGeometry() async {
        let (mac, resizer) = await shared()
        let result = await resizer.apply(aa(200, 400, 300))      // 200×150 asked, held at 320×200
        #expect(result.status == .applied && result.minClamped && !result.maxClamped)
        #expect(mac.frameOf(7)?.size == CGSize(width: 320, height: 200))
        #expect(result.appliedAaX100 == 125, "min(400/320, 300/200)")
    }

    @Test("an app's minimum size: minClamped, appliedAaX100 from the size it took")
    func minClampedByApp() async {
        let (mac, resizer) = await shared { $0.wins[7]?.minSize = CGSize(width: 900, height: 600) }
        let result = await resizer.apply(aa(150, 1000, 710))     // 667×473 asked, 900×600 taken
        #expect(result.status == .applied && result.minClamped)
        #expect(result.actualWidth == 900 && result.actualHeight == 600 && mac.frameOf(7)?.size == CGSize(width: 900, height: 600))
        #expect(result.appliedAaX100 == 111, "round(100 × min(1000/900, 710/600))")
        _ = await resizer.apply(off())
        #expect(mac.frameOf(7) == home)
    }

    @Test("held at the display's visible area: maxClamped, kept on the display")
    func maxClamped() async {
        let (mac, resizer) = await shared()
        let result = await resizer.apply(aa(100, 2000, 1500))
        #expect(result.status == .applied && result.maxClamped && !result.minClamped)
        #expect(mac.frameOf(7) == R(0, 25, 1512, 920))
        #expect(result.appliedAaX100 == 132, "round(100 × min(2000/1512, 1500/920))")
        _ = await resizer.apply(off())
        #expect(mac.frameOf(7) == home)
    }

    @Test("not the shared window, no Accessibility, no pane: nothing written")
    func refusals() async {
        let (mac, resizer) = await shared()
        mac.add(9, R(300, 300, 600, 400))
        #expect(await resizer.apply(aa(150, window: 9)).status == .notShared)
        #expect(await resizer.apply(aa(150, window: 0)).status == .notShared)
        #expect(await resizer.apply(aa(150, 0, 750)).status == .refused)
        mac.trusted = false
        #expect(await resizer.apply(aa(150)).status == .noAccessibility)
        #expect(resizer.caps.flags == 0)
        #expect(mac.writes.isEmpty && resizer.store.isEmpty)
        let fresh = WindowAaResizer(system: FakeMac(), store: temporaryLedger())
        #expect(fresh.applyInPlace(aa(150)).status == .notShared, "nothing shared yet")
    }

    @Test("full screen, a fixed size, a busy app, a lock: told so, nothing left in the ledger")
    func windowRefusals() async {
        var (mac, resizer) = await shared { $0.wins[7]?.fullScreen = true }
        #expect(await resizer.apply(aa(150)).status == .fullScreen && mac.writes.isEmpty)
        (mac, resizer) = await shared { $0.wins[7]?.fixed = true }
        #expect(await resizer.apply(aa(150)).status == .refused && mac.writes.isEmpty)
        (mac, resizer) = await shared { $0.locked = true }
        let locked = await resizer.apply(aa(150))
        #expect(locked.status == .locked && locked.actualWidth == 1200)
        #expect(resizer.store.isEmpty && resizer.fittedInPlace.isEmpty && mac.frameOf(7) == home)
        (mac, resizer) = await shared { $0.sizeTimesOut = true }
        let busy = await resizer.apply(aa(150))
        #expect(busy.status == .timedOut && busy.flags.isEmpty)
        #expect(resizer.fittedInPlace == [7], "recorded as asked: the app may take it later")
        mac.sizeTimesOut = false
        mac.wins[7]?.frame.size = CGSize(width: 800, height: 500)   // it did
        _ = await resizer.apply(off())
        #expect(mac.frameOf(7) == home)
    }

    @Test("another window shared: the first goes back; a whole display: every window back")
    func captureChanges() async {
        let (mac, resizer) = await shared()
        mac.add(9, R(300, 300, 600, 400))
        _ = await resizer.apply(aa(150))
        let changed = await resizer.captureTargetChanged(windowID: 9)
        #expect(changed.map(\.windowID) == [7] && changed.first?.status == .off)
        #expect(mac.frameOf(7) == home && resizer.store.isEmpty)
        #expect(await resizer.apply(aa(150, window: 9)).status == .applied)
        #expect(await resizer.apply(aa(150, window: 7)).status == .notShared)
        let whole = await resizer.captureTargetChanged(windowID: 0)
        #expect(whole.map(\.windowID) == [9] && mac.frameOf(9) == R(300, 300, 600, 400))
        #expect(await resizer.apply(aa(150, window: 9)).status == .notShared)
    }

    @Test("a reconnect that shares the same window keeps it as it is")
    func sameWindowAgain() async {
        let (mac, resizer) = await shared()
        _ = await resizer.apply(aa(150))
        #expect(await resizer.captureTargetChanged(windowID: 7).isEmpty)
        #expect(mac.frameOf(7) == R(100, 100, 800, 500) && resizer.fittedInPlace == [7])
    }

    @Test("a lock leaves the way back pending (restorePending); the unlock puts it back")
    func lockThenUnlock() async {
        let (mac, resizer) = await shared()
        _ = await resizer.apply(aa(150))
        mac.locked = true
        #expect(resizer.screenLockChanged(locked: true).isEmpty, "a lock alone changes nothing")
        let reverted = await resizer.captureTargetChanged(windowID: 0)  // the Host's revert to a whole display
        #expect(reverted.count == 1)
        #expect(reverted.first?.status == .pending && reverted.first?.restorePending == true)
        #expect(resizer.restorePending == [7] && mac.frameOf(7) == R(100, 100, 800, 500))
        #expect(WindowLedgerStore(url: resizer.store.url).entry(7) != nil, "still in the file, should the Host die now")
        mac.locked = false
        let unlocked = resizer.screenLockChanged(locked: false)
        #expect(unlocked.map(\.status) == [.off] && unlocked.first?.restorePending == false)
        #expect(mac.frameOf(7) == home && resizer.restorePending.isEmpty && resizer.store.isEmpty)
    }

    @Test("Aa Off while locked: pending, then back on unlock")
    func offWhileLocked() async {
        let (mac, resizer) = await shared()
        _ = await resizer.apply(aa(150))
        mac.locked = true
        resizer.screenLockChanged(locked: true)
        let result = await resizer.apply(off())
        #expect(result.status == .pending && result.restorePending)
        mac.locked = false
        #expect(resizer.screenLockChanged(locked: false).map(\.status) == [.off])
        #expect(mac.frameOf(7) == home)
    }

    @Test("Aa again on a window whose way back is pending: fitted again, the first frame kept")
    func refitPending() async {
        let (mac, resizer) = await shared()
        _ = await resizer.apply(aa(150))
        mac.locked = true
        _ = await resizer.apply(off())
        mac.locked = false                                       // unlocked, but before the glue says so
        let result = await resizer.apply(aa(200))
        #expect(result.status == .applied && !result.restorePending && resizer.restorePending.isEmpty)
        _ = await resizer.apply(off())
        #expect(mac.frameOf(7) == home, "back to the frame from before the first fit")
    }

    @Test("Quit: every window back at once; one that will not go stays in the file for the next launch")
    func quit() async {
        var (mac, resizer) = await shared()
        _ = await resizer.apply(aa(150))
        #expect(resizer.restoreAll().map(\.status) == [.off])
        #expect(mac.frameOf(7) == home && resizer.store.isEmpty)
        (mac, resizer) = await shared()
        _ = await resizer.apply(aa(150))
        mac.locked = true
        #expect(resizer.restoreAll().map(\.status) == [.pending])
        resizer.store.releaseLock()                              // the Host has quit: its process lets the lock go
        let next = WindowLedgerStore(url: resizer.store.url, now: { Date(timeIntervalSince1970: 1_800_000_000) })
        mac.locked = false
        let relaunched = WindowAaResizer(system: mac, store: next)
        #expect(relaunched.recoverAtLaunch() == [WindowLedgerRecovery(windowID: 7, outcome: .restored(home, whole: true))])
        #expect(mac.frameOf(7) == home && next.isEmpty)
    }
}

@MainActor
@Suite("WindowAaResizer: on the stage")
struct WindowAaResizerStageTests {
    let home = R(100, 100, 1200, 800)

    func staging(preferStage: Bool = true, _ configure: (FakeMac, FakeStageProvider) -> Void = { _, _ in })
        async -> (FakeMac, FakeStageProvider, WindowAaResizer<FakeMac>) {
        let mac = FakeMac()
        mac.add(7, home)
        let provider = FakeStageProvider(mac: mac)
        configure(mac, provider)
        let resizer = WindowAaResizer(system: mac, store: temporaryLedger(), stageProvider: provider, preferStage: preferStage)
        await resizer.captureTargetChanged(windowID: 7)
        return (mac, provider, resizer)
    }

    func aa(_ aa: UInt16, _ w: UInt16 = 1200, _ h: UInt16 = 750, seq: UInt16 = 1) -> WindowAaRequest {
        WindowAaRequest(seq: seq, windowID: 7, enabled: true, aaX100: aa, paneWidth: w, paneHeight: h)
    }

    var off: WindowAaRequest { WindowAaRequest(seq: 9, windowID: 7, enabled: false, aaX100: 100, paneWidth: 1200, paneHeight: 750) }

    @Test("Aa 1.5 staged: 800×500 on a stage display, the display's ID sent back")
    func staged() async throws {
        let (mac, provider, resizer) = await staging()
        #expect(resizer.mode == .stage)
        #expect(resizer.caps == WindowAaCaps(accessibility: true, stageAvailable: true, stageEnabled: true, stageDisplayID: 0))
        let result = await resizer.apply(aa(150, seq: 5))
        let display = try #require(provider.made.first)
        #expect(result == WindowAaResult(seq: 5, windowID: 7, status: .applied, flags: [.staged], appliedAaX100: 150,
                                         actualWidth: 800, actualHeight: 500, stageDisplayID: display.displayID))
        let frame = try #require(mac.frameOf(7))
        #expect(mac.displayBounds(display.displayID).contains(frame) && frame.size == CGSize(width: 800, height: 500))
        #expect(display.widthPoints == 2400, "the envelope: the pane's longer edge ÷ 0.5")
        #expect(resizer.caps.stageDisplayID == display.displayID && resizer.caps.flags == 7)
        let onDisk = WindowLedgerStore(url: resizer.store.url).entry(7)
        #expect(onDisk?.staged == true && onDisk?.original == home)
        #expect(resizer.fittedInPlace.isEmpty)
        // Another step of the slider: the same display, the window re-sized on it.
        let again = await resizer.apply(aa(200, seq: 6))
        #expect(again.staged && again.appliedAaX100 == 200 && again.actualWidth == 600 && again.stageDisplayID == display.displayID)
        #expect(provider.made.count == 1)
    }

    @Test("Aa Off staged: home, then the display gone once the window has left it")
    func stagedOff() async {
        let (mac, provider, resizer) = await staging()
        _ = await resizer.apply(aa(150))
        let result = await resizer.apply(off)
        #expect(result.status == .off && !result.staged && result.actualWidth == 1200 && result.actualHeight == 800)
        #expect(mac.frameOf(7) == home && provider.removed.count == 1 && resizer.stage?.display == nil)
        #expect(resizer.store.isEmpty)
    }

    @Test("an app's minimum size on the stage: minClamped, appliedAaX100 from the size it took")
    func stagedMinClamped() async {
        let (_, _, resizer) = await staging { mac, _ in mac.wins[7]?.minSize = CGSize(width: 900, height: 600) }
        let result = await resizer.apply(aa(150, 1000, 710))
        #expect(result.status == .applied && result.staged && result.minClamped)
        #expect(result.appliedAaX100 == 111)
    }

    @Test("Glass Act's own virtual display arriving: the stage goes at once, Aa in place from then on")
    func hostVirtualDisplayArrives() async {
        let (mac, provider, resizer) = await staging()
        _ = await resizer.apply(aa(150))
        let t0 = mac.clock
        provider.hostVirtualDisplayActive = true
        let changed = resizer.hostVirtualDisplayChanged(active: true)
        #expect(changed.map(\.status) == [.off])
        #expect(mac.frameOf(7) == home && provider.removed.count == 1 && mac.clock == t0, "home and gone without a wait")
        #expect(resizer.mode == .inPlace && !resizer.caps.stageAvailable && !resizer.caps.stageEnabled)
        let inPlace = await resizer.apply(aa(150))
        #expect(inPlace.status == .applied && !inPlace.staged && inPlace.stageDisplayID == 0)
        #expect(mac.frameOf(7) == R(100, 100, 800, 500) && provider.made.count == 1)
        #expect(resizer.hostVirtualDisplayChanged(active: true).isEmpty, "nothing staged: nothing to do")
    }

    @Test("a stage that cannot be made: in place instead; twice, and the stage is off")
    func fallback() async {
        let (mac, provider, resizer) = await staging { _, p in p.failMake = true }
        let first = await resizer.apply(aa(150))
        #expect(first.status == .applied && !first.staged && mac.frameOf(7) == R(100, 100, 800, 500))
        #expect(WindowLedgerStore(url: resizer.store.url).entry(7)?.staged == false)
        _ = await resizer.apply(aa(200))
        #expect(resizer.mode == .inPlace && !resizer.caps.stageAvailable)
        #expect(provider.made.isEmpty)
        _ = await resizer.apply(off)
        #expect(mac.frameOf(7) == home)
    }

    @Test("in place, then staged: the stage takes the frame it would have gone back to")
    func inPlaceThenStaged() async {
        let (mac, provider, resizer) = await staging(preferStage: false)
        _ = await resizer.apply(aa(150))
        #expect(mac.frameOf(7) == R(100, 100, 800, 500))
        resizer.preferStage = true
        let staged = await resizer.apply(aa(150))
        #expect(staged.staged && resizer.fittedInPlace.isEmpty && provider.made.count == 1)
        #expect(WindowLedgerStore(url: resizer.store.url).entry(7)?.original == home)
        _ = await resizer.apply(off)
        #expect(mac.frameOf(7) == home)
    }

    @Test("staged, then the setting off: home from the stage first, then fitted in place")
    func stagedThenInPlace() async {
        let (mac, provider, resizer) = await staging()
        _ = await resizer.apply(aa(150))
        resizer.preferStage = false
        let inPlace = await resizer.apply(aa(150))
        #expect(!inPlace.staged && provider.removed.count == 1 && mac.frameOf(7) == R(100, 100, 800, 500))
        #expect(WindowLedgerStore(url: resizer.store.url).entry(7)?.staged == false)
        _ = await resizer.apply(off)
        #expect(mac.frameOf(7) == home)
    }

    @Test("locked while staged: the way back is pending, the display still goes; the unlock puts it back")
    func lockedWhileStaged() async {
        let (mac, provider, resizer) = await staging()
        _ = await resizer.apply(aa(150))
        mac.locked = true
        resizer.screenLockChanged(locked: true)
        #expect(resizer.mode == .inPlace, "no stage is made while locked")
        let reverted = await resizer.captureTargetChanged(windowID: 0)
        await resizer.stage?.waitForAfterLook()
        #expect(reverted.map(\.status) == [.pending] && reverted.first?.restorePending == true)
        #expect(provider.removed.count == 1 && provider.dumped == [7], "macOS dumped it as the display went")
        #expect(WindowLedgerStore(url: resizer.store.url).entry(7)?.staged == true)
        mac.locked = false
        let unlocked = resizer.screenLockChanged(locked: false)
        #expect(unlocked.map(\.status) == [.off] && mac.frameOf(7) == home && resizer.store.isEmpty)
    }

    @Test("the cursor on the stage display: warped home as the window goes back, onWarp just before")
    func cursorWarpedHome() async throws {
        let (mac, provider, resizer) = await staging()
        resizer.onWarp = { mac.calls.append("onWarp") }
        _ = await resizer.apply(aa(150))
        let display = try #require(provider.made.first)
        let stage = mac.displayBounds(display.displayID)
        mac.cursor = CGPoint(x: stage.midX, y: stage.midY)               // the device drove it there
        _ = await resizer.apply(off)
        let warp = try #require(mac.calls.firstIndex(of: "warp 700,400"), "back where it was before the stage")
        #expect(mac.calls.firstIndex(of: "onWarp") == warp - 1)
        #expect(mac.cursor == CGPoint(x: 700, y: 400) && provider.removed.count == 1)
    }

    @Test("the cursor on the stage display while locked or off the console: never warped, no onWarp")
    func cursorNotWarpedLocked() async throws {
        for windowServerLocked in [false, true] {
            let (mac, provider, resizer) = await staging()
            var warps = 0
            resizer.onWarp = { warps += 1 }
            _ = await resizer.apply(aa(150))
            let display = try #require(provider.made.first)
            let stage = mac.displayBounds(display.displayID)
            let onStage = CGPoint(x: stage.midX, y: stage.midY)
            mac.cursor = onStage
            mac.locked = windowServerLocked                                  // false: off the console, as the monitor says
            resizer.screenLockChanged(locked: true)
            _ = await resizer.captureTargetChanged(windowID: 0)
            await resizer.stage?.waitForAfterLook()
            #expect(resizer.stage?.stagedWindowID == nil && provider.removed.count == 1, "the window left the stage")
            #expect(!mac.calls.contains { $0.hasPrefix("warp") } && warps == 0 && mac.cursor == onStage)
        }
    }

    @Test("staged, pending after a lock, then Aa in place: off the stage in the file too")
    func pendingStagedThenInPlace() async {
        let (mac, provider, resizer) = await staging()
        _ = await resizer.apply(aa(150))
        mac.locked = true
        provider.hostVirtualDisplayActive = true
        #expect(resizer.hostVirtualDisplayChanged(active: true).map(\.status) == [.pending])
        #expect(mac.frameOf(7) == R(0, 25, 800, 500), "dumped on the main display")
        mac.locked = false
        let result = await resizer.apply(aa(200))
        #expect(result.status == .applied && !result.staged && !result.restorePending)
        let onDisk = WindowLedgerStore(url: resizer.store.url).entry(7)
        #expect(onDisk?.staged == false && onDisk?.original == home)
        _ = await resizer.apply(off)
        #expect(mac.frameOf(7) == home && resizer.store.isEmpty)
    }

    @Test("the stage display torn down by the window server: the window put where it belongs")
    func displayLost() async {
        let (mac, provider, resizer) = await staging()
        _ = await resizer.apply(aa(150))
        #expect(resizer.stageDisplayLost().map(\.status) == [.off])
        #expect(mac.frameOf(7) == home && provider.removed.count == 1 && resizer.store.isEmpty)
    }

    @Test("Quit while staged: home and the display gone synchronously")
    func quitStaged() async {
        let (mac, provider, resizer) = await staging()
        _ = await resizer.apply(aa(150))
        let t0 = mac.clock
        #expect(resizer.restoreAll().map(\.status) == [.off])
        #expect(mac.frameOf(7) == home && provider.removed.count == 1 && mac.clock == t0 && resizer.store.isEmpty)
        #expect(mac.emergency == nil, "the exit-time snapshot disarmed")
    }

    @Test("another window shared: the staged one goes home, the display after it")
    func switchWindows() async {
        let (mac, provider, resizer) = await staging()
        mac.add(9, R(300, 300, 600, 400))
        _ = await resizer.apply(aa(150))
        let changed = await resizer.captureTargetChanged(windowID: 9)
        #expect(changed.map(\.windowID) == [7] && mac.frameOf(7) == home && provider.removed.count == 1)
        let nine = await resizer.apply(WindowAaRequest(windowID: 9, enabled: true, aaX100: 150, paneWidth: 1200, paneHeight: 750))
        #expect(nine.staged && provider.made.count == 2)
    }
}

@Suite("WindowAaGeometry, VirtualDisplaySize and AXWindowMatch")
struct WindowAaPureTests {
    @Test("the scale, the in-place size and its holds")
    func geometry() {
        #expect(WindowAaGeometry.scale(aaX100: 10) == 0.25 && WindowAaGeometry.scale(aaX100: 1000) == 4 && WindowAaGeometry.scale(aaX100: 150) == 1.5)
        let g = WindowAaGeometry.inPlaceSize(pane: CGSize(width: 1200, height: 750), aaX100: 150, visible: CGSize(width: 1512, height: 920))
        #expect(g.size == CGSize(width: 800, height: 500) && !g.minClamped && !g.maxClamped)
        let small = WindowAaGeometry.inPlaceSize(pane: CGSize(width: 400, height: 300), aaX100: 400, visible: nil)
        #expect(small.size == CGSize(width: 320, height: 200) && small.minClamped)
        let big = WindowAaGeometry.inPlaceSize(pane: CGSize(width: 1200, height: 750), aaX100: 25, visible: CGSize(width: 1512, height: 920))
        #expect(big.size == CGSize(width: 1512, height: 920) && big.maxClamped)
        #expect(WindowAaGeometry.appliedAaX100(pane: CGSize(width: 1200, height: 750), actual: CGSize(width: 800, height: 500)) == 150)
        #expect(WindowAaGeometry.appliedAaX100(pane: CGSize(width: 1200, height: 750), actual: .zero) == 0)
        #expect(WindowAaGeometry.clamps(asked: CGSize(width: 667, height: 473), took: CGSize(width: 900, height: 600)) == .minClamped)
        #expect(WindowAaGeometry.clamps(asked: CGSize(width: 800, height: 500), took: CGSize(width: 802, height: 499)).isEmpty, "within the tolerance")
        #expect(WindowAaGeometry.clamps(asked: CGSize(width: 800, height: 500), took: CGSize(width: 700, height: 500)) == .maxClamped)
        #expect(WindowAaGeometry.points(-3) == 0 && WindowAaGeometry.points(70_000) == 65535 && WindowAaGeometry.points(.nan) == 0)
        #expect(WindowAaCaps(accessibility: true, stageAvailable: true, stageEnabled: false, stageDisplayID: 0).flags == 3)
    }

    @Test("the stage display's size and the staged window's (Sill's CaptureScale)")
    func virtualDisplaySize() {
        #expect(VirtualDisplaySize.clamp(CGSize(width: 100, height: 5000)) == CGSize(width: 800, height: 4096))
        #expect(VirtualDisplaySize.envelope(panel: CGSize(width: 1200, height: 750), windowSize: .zero) == CGSize(width: 2400, height: 2400))
        #expect(VirtualDisplaySize.envelope(panel: nil, windowSize: CGSize(width: 500, height: 300)) == CGSize(width: 800, height: 800))
        #expect(VirtualDisplaySize.envelope(panel: CGSize(width: 2732, height: 2048), windowSize: .zero) == CGSize(width: 4096, height: 4096))
        #expect(VirtualDisplaySize.displaySize(envelope: CGSize(width: 4096, height: 4096), menuBar: 30) == CGSize(width: 4096, height: 4096))
        #expect(VirtualDisplaySize.displaySize(envelope: CGSize(width: 900, height: 900), menuBar: 30) == CGSize(width: 900, height: 930))
        let own = CGSize(width: 1000, height: 700)
        #expect(VirtualDisplaySize.windowSize(panel: CGSize(width: 1200, height: 750), scale: 1.5, own: own) == CGSize(width: 800, height: 500))
        #expect(VirtualDisplaySize.windowSize(panel: CGSize(width: 1200, height: 750), scale: 0, own: own) == CGSize(width: 1200, height: 750))
        #expect(VirtualDisplaySize.windowSize(panel: nil, scale: 2, own: own) == own)
        #expect(VirtualDisplaySize.windowSize(panel: CGSize(width: CGFloat.infinity, height: 1), scale: 1, own: own) == own)
    }

    @Test("matching an Accessibility window: one, or none when it cannot be told apart")
    func axWindowMatch() {
        let a = AXWindowMatch.Candidate(title: "Doc", frame: R(0, 0, 800, 600))
        let b = AXWindowMatch.Candidate(title: "Other", frame: R(0, 0, 800, 600))
        let c = AXWindowMatch.Candidate(title: "Doc", frame: R(50, 50, 800, 600))
        #expect(AXWindowMatch.pick([a, b], title: "Other", bounds: .zero) == 1, "a unique title")
        #expect(AXWindowMatch.pick([a, c], title: "Doc", bounds: R(52, 49, 800, 600)) == 1, "the title twice, the frame once")
        #expect(AXWindowMatch.pick([a, a], title: "Doc", bounds: R(0, 0, 800, 600)) == nil, "ambiguous: nothing, not the first")
        #expect(AXWindowMatch.pick([a, b], title: nil, bounds: R(0, 0, 800, 600)) == nil)
        #expect(AXWindowMatch.pick([a, c], frame: R(50, 50, 800, 600), titleHash: nil) == 1)
        #expect(AXWindowMatch.pick([a, b], frame: R(0, 0, 800, 600), titleHash: WindowTitleHash.hash("Other")) == 1, "a frame tie broken by the title")
        #expect(AXWindowMatch.pick([a, b], frame: R(0, 0, 800, 600), titleHash: nil) == nil)
        #expect(AXWindowMatch.pick([a, a], frame: R(0, 0, 800, 600), titleHash: WindowTitleHash.hash("Doc")) == nil)
    }

    @Test("the Mac's probes: this boot, this process")
    func probes() {
        #expect(!(MacSystemProbe.bootSessionUUID() ?? "").isEmpty)
        let start = MacSystemProbe.processStartTime(pid: getpid())
        #expect((start ?? 0) > 0)
        #expect(MacSystemProbe.processStartTime(pid: getpid()) == start, "the same process, the same start")
        #expect(MacSystemProbe.processStartTime(pid: -1) == nil)
        #expect(WindowSizer.homeFrame(size: CGSize(width: 800, height: 500), main: R(0, 0, 1512, 982)) == R(356, 258, 800, 500))
        #expect(WindowSizer.write(.success) == .done && WindowSizer.write(.cannotComplete) == .timedOut)
        #expect(WindowSizer.write(.apiDisabled) == .refused(AXError.apiDisabled.rawValue))
    }
}

/// The exit codes a WindowAaShutdown asked for, from any thread (its watchdog fires off the main queue).
final class Exits: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [Int32] = []
    func record(_ code: Int32) { lock.lock(); list.append(code); lock.unlock() }
    var codes: [Int32] { lock.lock(); defer { lock.unlock() }; return list }
}

@MainActor
@Suite("WindowAaShutdown: Quit, the signals and the watchdog (Sill's HostShutdown)")
struct WindowAaShutdownTests {
    @Test("Quit: every window home once, no exit")
    func quit() {
        let exits = Exits(), hard = Exits()
        var restores = 0
        let shutdown = WindowAaShutdown(watchdog: 60, exit: { exits.record($0) }, hardExit: { hard.record($0) }, restore: { restores += 1 })
        shutdown.releaseForQuit()
        shutdown.releaseForQuit()
        #expect(restores == 1 && shutdown.began && exits.codes.isEmpty && hard.codes.isEmpty)
    }

    @Test("a signal: home, then the exit its default disposition gives; a second leaves at once")
    func signal() {
        let exits = Exits(), hard = Exits()
        var restores = 0
        let shutdown = WindowAaShutdown(watchdog: 60, exit: { exits.record($0) }, hardExit: { hard.record($0) }, restore: { restores += 1 })
        shutdown.handleSignal(SIGTERM)
        #expect(restores == 1 && exits.codes == [143])
        shutdown.handleSignal(SIGINT)
        #expect(restores == 1 && exits.codes == [143, 130], "the second signal does not restore again")
        #expect(hard.codes.isEmpty, "the orderly exit, not the watchdog's")
        #expect(WindowAaShutdown.exitCode(for: SIGHUP) == 129 && WindowAaShutdown.signals == [SIGINT, SIGTERM, SIGHUP])
    }

    @Test("a Quit restore that hangs: the watchdog's hard exit (_exit, no atexit) with 0")
    func watchdog() {
        let exits = Exits(), hard = Exits()
        let shutdown = WindowAaShutdown(watchdog: 0.05, exit: { exits.record($0) }, hardExit: { hard.record($0) }, restore: {
            let until = Date().addingTimeInterval(2)
            while hard.codes.isEmpty, Date() < until { usleep(5_000) }    // a wedged app's AX call
        })
        shutdown.releaseForQuit()
        #expect(hard.codes == [0], "Quit's watchdog hard-exits with 0")
        #expect(exits.codes.isEmpty, "never Darwin.exit, whose atexit handlers could hang the watchdog")
    }

    @Test("a signal's restore that hangs: the watchdog's hard exit with 128 + sig")
    func signalWatchdog() {
        let exits = Exits(), hard = Exits()
        let shutdown = WindowAaShutdown(watchdog: 0.05, exit: { exits.record($0) }, hardExit: { hard.record($0) }, restore: {
            let until = Date().addingTimeInterval(2)
            while hard.codes.isEmpty, Date() < until { usleep(5_000) }
        })
        shutdown.handleSignal(SIGTERM)
        #expect(hard.codes == [143], "the watchdog hard-exits with the signal's status")
        // Real `_exit` never returns; the stand-in does, so the orderly exit follows here.
        #expect(exits.codes == [143])
    }

    @Test("a hung window's writes fit inside the watchdog")
    func messagingTimeouts() {
        #expect(WindowSizer.windowMessagingTimeout == 0.25 && WindowSizer.lookupMessagingTimeout == 0.5)
        // WindowSizer.restore at its worst: two moves of three writes and an onto-screen nudge.
        #expect(7 * Double(WindowSizer.windowMessagingTimeout) < WindowAaShutdown.defaultWatchdog)
    }

    @Test("the exit-time snapshot arms and disarms")
    func emergency() {
        WindowAaEmergency.disarm()
        #expect(!WindowAaEmergency.isArmed)
        WindowAaEmergency.arm(AXUIElementCreateApplication(getpid()), frame: R(0, 0, 10, 10))
        #expect(WindowAaEmergency.isArmed)
        WindowAaEmergency.disarm()
        #expect(!WindowAaEmergency.isArmed)
    }
}
#endif
