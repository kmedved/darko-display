// Derived from Sill (github.com/Saffsanity/sill) Tests/checks/stage-release/main.swift at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display.
// SPDX-License-Identifier: Apache-2.0

#if os(macOS)
import CoreGraphics
import Foundation
import SillWindowResize
import Testing

// StageRelease on its own: when the stage display may be removed after the staged window was sent home, and
// what the look after the removal does; then WindowStage.releaseHome on a stand-in Mac.

// The main display at 0,0; another to its left; the stage to its right.
private let lenovo = CGRect(x: 0, y: 0, width: 2560, height: 1440)
private let dell = CGRect(x: -1920, y: 156, width: 1920, height: 1080)
private let stage = CGRect(x: 2560, y: 0, width: 2234, height: 1250)
private let chromeHome = CGRect(x: -1920, y: 186, width: 1920, height: 1050)        // filling the Dell below its menu bar
private let chromeStaged = CGRect(x: 2560, y: 30, width: 2234, height: 1220)
private let chromeOnMain = CGRect(x: 0, y: 30, width: 2560, height: 1410)           // where it came back: filling the main display

@Suite("StageRelease (Sill's stage-release check)")
struct StageReleaseRuleTests {
    @Test("leftStage")
    func leftStage() {
        #expect(StageRelease.leftStage(listed: nil, home: chromeHome, stage: stage), "a window not listed (closed) has left")
        #expect(StageRelease.leftStage(listed: chromeHome, home: chromeHome, stage: stage), "a window listed at its home has left")
        #expect(!StageRelease.leftStage(listed: chromeStaged, home: chromeHome, stage: stage), "a window still listed on the stage has not left")
        #expect(StageRelease.leftStage(listed: chromeHome.offsetBy(dx: 2, dy: -2), home: chromeHome, stage: stage), "2 pt from home is home")
        #expect(StageRelease.leftStage(listed: chromeOnMain, home: chromeHome, stage: stage), "off the display anywhere (kept on the main display) has left")
        let halfOn = CGRect(x: 2400, y: 100, width: 400, height: 300)               // half on the main display, half on the stage
        #expect(!StageRelease.leftStage(listed: halfOn, home: chromeHome, stage: stage), "a window half on the stage has not left")
        #expect(StageRelease.leftStage(listed: halfOn, home: halfOn, stage: stage), "a home that itself reaches over the stage is home all the same")
        #expect(!StageRelease.leftStage(listed: halfOn.offsetBy(dx: 3, dy: 0), home: halfOn, stage: stage), "3 pt from such a home, on the display, has not left")
        let touching = CGRect(x: 2160, y: 100, width: 400, height: 300)            // its right edge on the display's left edge
        #expect(StageRelease.leftStage(listed: touching, home: chromeHome, stage: stage), "a window touching the display's edge is off it")
        let onePointIn = CGRect(x: 2161, y: 100, width: 400, height: 300)
        #expect(!StageRelease.leftStage(listed: onePointIn, home: chromeHome, stage: stage), "a window one point onto the display is on it")
        let below = CGRect(x: 2600, y: 1250, width: 400, height: 300)              // under the display, its top on the display's bottom
        #expect(StageRelease.leftStage(listed: below, home: chromeHome, stage: stage), "a window touching the display's bottom edge is off it")
        #expect(!lenovo.intersects(stage.insetBy(dx: 1, dy: 1)) && !dell.intersects(stage), "the desk's displays do not overlap the stage")
    }

    @Test("decide: wait, then remove")
    func decide() {
        #expect(StageRelease.decide(elapsed: 0, listed: chromeStaged, home: chromeHome, stage: stage) == .wait, "still on the display at once: wait")
        #expect(StageRelease.decide(elapsed: 0.999, listed: chromeStaged, home: chromeHome, stage: stage) == .wait, "still on it at 999 ms: wait")
        #expect(StageRelease.decide(elapsed: 1.0, listed: chromeStaged, home: chromeHome, stage: stage) == .remove(left: false),
                "still on it at the deadline: remove it all the same, the window not off it")
        #expect(StageRelease.decide(elapsed: 5, listed: chromeStaged, home: chromeHome, stage: stage) == .remove(left: false), "past the deadline: remove")
        #expect(StageRelease.decide(elapsed: 0.03, listed: chromeHome, home: chromeHome, stage: stage) == .remove(left: true), "home at 30 ms: remove now")
        #expect(StageRelease.decide(elapsed: 0, listed: nil, home: chromeHome, stage: stage) == .remove(left: true), "a closed window: remove at once")
        #expect(StageRelease.decide(elapsed: 0, listed: chromeHome, home: chromeHome, stage: stage) == .remove(left: true), "home already: remove at once")
        #expect(StageRelease.commitDeadline == 1.0, "the deadline is prepare's own 1 s")
        #expect(StageRelease.pollInterval > 0 && StageRelease.pollInterval <= 0.02, "the list read every 20 ms or less")
    }

    @Test("afterRemoval")
    func afterRemoval() {
        #expect(StageRelease.afterRemoval(listed: nil, settled: chromeHome, home: chromeHome) == .gone, "closed after the removal: nothing to watch")
        #expect(StageRelease.afterRemoval(listed: chromeHome, settled: chromeHome, home: chromeHome) == .stay, "still home: stay")
        #expect(StageRelease.afterRemoval(listed: chromeOnMain, settled: chromeHome, home: chromeHome) == .putBack,
                "macOS moved it to the main display after the removal: put it back")
        #expect(StageRelease.afterRemoval(listed: chromeOnMain, settled: nil, home: chromeHome) == .putBack,
                "never left in time and dumped on the main display: put it back")
        #expect(StageRelease.afterRemoval(listed: chromeHome, settled: nil, home: chromeHome) == .stay, "never left in time but home after all: stay")
        let kept = CGRect(x: 640, y: 300, width: 1280, height: 800)                // its home display unplugged: kept on the main display
        #expect(StageRelease.afterRemoval(listed: kept, settled: kept, home: chromeHome) == .stay,
                "kept on the main display (its home gone) and still there: stay, never a put-back to a home on no display")
        #expect(StageRelease.afterRemoval(listed: chromeHome.offsetBy(dx: -2, dy: 2), settled: chromeHome, home: chromeHome) == .stay, "2 pt: the same place")
        #expect(StageRelease.afterRemoval(listed: chromeHome.offsetBy(dx: 3, dy: 0), settled: chromeHome, home: chromeHome) == .putBack, "3 pt: moved")
        #expect(StageRelease.afterRemoval(listed: CGRect(x: chromeHome.minX, y: chromeHome.minY, width: chromeHome.width, height: chromeHome.height + 3),
                                          settled: chromeHome, home: chromeHome) == .putBack, "3 pt taller: another frame")
        #expect(StageRelease.afterLook >= 1.0 && StageRelease.afterLook <= 3, "watched 1 to 3 s after the removal")
        #expect(StageRelease.afterPoll > 0 && StageRelease.afterPoll <= 0.2, "looked at every 200 ms or less")
    }
}

// MARK: WindowStage.releaseHome on a stand-in Mac

@MainActor
@Suite("WindowStage.releaseHome: the wait, the deadline, a cancel, the look after; the exit-time snapshot")
struct StageReleaseStageTests {
    /// A window staged on a fresh stage.
    func staged() async throws -> (FakeMac, FakeStageProvider, WindowStage<FakeMac>, CGRect) {
        let mac = FakeMac()
        mac.add(7, home)
        let provider = FakeStageProvider(mac: mac)
        let stage = WindowStage(system: mac, provider: provider, store: temporaryLedger())
        let frame = try await stage.prepare(windowID: 7, handle: 7, wanted: CGSize(width: 800, height: 500),
                                            envelope: VirtualDisplaySize.envelope(pane: CGSize(width: 800, height: 500)))
        #expect(stage.stagedWindowID == 7)
        #expect(frame.size == CGSize(width: 800, height: 500))
        #expect(mac.displayBounds(try #require(stage.displayID)).contains(frame), "the window is on the stage")
        return (mac, provider, stage, frame)
    }

    @Test("a window that commits at once: the display goes at once, nothing put back")
    func commitsAtOnce() async throws {
        let (mac, provider, stage, _) = try await staged()
        let t0 = mac.clock
        let released = try #require(await stage.releaseHome())
        #expect(released.done && released.windowID == 7)
        #expect(mac.frameOf(7) == home)
        #expect(provider.removed.count == 1 && stage.display == nil)
        #expect(mac.clock - t0 < 0.02, "no wait for a window already home")
        await stage.waitForAfterLook()
        #expect(mac.frameOf(7) == home && provider.dumped.isEmpty)
        #expect(mac.writes.filter { $0.hasPrefix("put") }.count == 1, "one put, no put-back")
    }

    @Test("a late commit is waited for: the display goes right after it")
    func lateCommit() async throws {
        let (mac, provider, stage, stagedFrame) = try await staged()
        let t0 = mac.clock
        mac.listedBounds = { [unowned mac] _ in mac.clock - t0 < 0.3 ? stagedFrame : nil }
        await stage.releaseHome()
        #expect(mac.clock - t0 >= 0.3 && mac.clock - t0 < 0.32, "removed right after the commit, at \(mac.clock - t0) s")
        #expect(provider.dumped.isEmpty, "the window was off the display before it went")
        await stage.waitForAfterLook()
        #expect(mac.frameOf(7) == home)
        #expect(mac.writes.filter { $0.hasPrefix("put") }.count == 1, "no put-back")
    }

    @Test("no commit by the deadline: the display goes at 1 s, macOS dumps the window, it is put back once")
    func neverCommits() async throws {
        let (mac, provider, stage, stagedFrame) = try await staged()
        let t0 = mac.clock
        mac.listedBounds = { _ in stagedFrame }
        provider.dumpFrame = R(0, 30, 1512, 952)                // filling the main display, as Chrome did
        await stage.releaseHome()
        #expect(mac.clock - t0 >= 1.0 && mac.clock - t0 < 1.02, "removed at the deadline, at \(mac.clock - t0) s")
        #expect(provider.dumped == [7])
        await stage.waitForAfterLook()
        #expect(mac.frameOf(7) == home, "put back home after macOS moved it")
        #expect(mac.writes.filter { $0.hasPrefix("put") }.count == 2, "the way home and one put-back")
    }

    @Test("a teardown during the wait cancels it: the display goes once, no look after")
    func teardownCancels() async throws {
        let (mac, provider, stage, stagedFrame) = try await staged()
        mac.listedBounds = { _ in stagedFrame }
        let waiting = Task { @MainActor in _ = await stage.releaseHome() }
        for _ in 0..<100_000 where mac.clock < 0.2 { await Task.yield() }
        #expect(mac.clock >= 0.2, "the wait is under way")
        stage.release()                                         // Quit, a signal: the synchronous way out
        await waiting.value
        #expect(provider.removed.count == 1, "removed by the teardown alone")
        await stage.waitForAfterLook()
        #expect(mac.writes.filter { $0.hasPrefix("put") }.count == 1, "nothing put back after a teardown")
    }

    @Test("the look after stands down for a window that streams again")
    func lookStandsDown() async throws {
        let (mac, provider, stage, stagedFrame) = try await staged()
        mac.listedBounds = { _ in stagedFrame }
        provider.dumpFrame = R(0, 30, 1512, 952)
        stage.isWindowBusy = { $0 == 7 }                        // fitted in place again meanwhile
        await stage.releaseHome()
        await stage.waitForAfterLook()
        #expect(mac.frameOf(7) == R(0, 30, 1512, 952), "left where the orchestrator has it")
        #expect(mac.writes.filter { $0.hasPrefix("put") }.count == 1)
    }

    @Test("the exit-time snapshot is disarmed before the put home: a put stuck in a wedged app never meets the atexit restore")
    func disarmBeforePut() async throws {
        let (mac, provider, stage, _) = try await staged()
        #expect(mac.emergency?.id == 7 && mac.emergency?.frame == home, "armed with the way home while staged")
        var armedAtPut: Bool?
        mac.beforeWrite = { [unowned mac] what in if what.hasPrefix("put 7") { armedAtPut = mac.emergency != nil } }
        mac.calls.removeAll()
        let released = try #require(stage.release())            // Quit, a signal: the synchronous way out
        #expect(released.done && mac.frameOf(7) == home && provider.removed.count == 1)
        #expect(armedAtPut == false, "already disarmed as the put was written")
        let disarm = try #require(mac.calls.firstIndex(of: "disarm"))
        let put = try #require(mac.calls.firstIndex { $0.hasPrefix("put 7") })
        #expect(disarm < put, "disarm, then put: \(mac.calls)")
        #expect(mac.calls.filter { $0 == "disarm" }.count == 1 && !mac.calls.contains { $0.hasPrefix("arm") }, "disarmed once, never armed again")
    }

    @Test("a put that does not go through: disarmed before it all the same, the window left to the ledger")
    func disarmBeforeRefusedPut() async throws {
        let (mac, _, stage, _) = try await staged()
        mac.locked = true                                       // every write refused, as a wedged app's would be
        mac.calls.removeAll()
        let released = try #require(stage.releaseWindow())
        #expect(!released.done && mac.emergency == nil, "not home, and no atexit restore to retry it")
        #expect(mac.calls.prefix(2) == ["disarm", "put 7 \(WindowRestore.text(home))"], "disarm, then put: \(mac.calls)")
    }

    @Test("a pick of another window keeps the display (releaseWindow alone)")
    func switchKeepsDisplay() async throws {
        let (mac, provider, stage, _) = try await staged()
        mac.add(8, R(300, 200, 900, 700))
        let frame = try await stage.prepare(windowID: 8, handle: 8, wanted: CGSize(width: 800, height: 500),
                                            envelope: CGSize(width: 1600, height: 1600))
        #expect(mac.frameOf(7) == home, "A went home")
        #expect(stage.stagedWindowID == 8 && provider.made.count == 1 && provider.removed.isEmpty, "B on the same display")
        #expect(mac.displayBounds(try #require(stage.displayID)).contains(frame))
    }
}
#endif
