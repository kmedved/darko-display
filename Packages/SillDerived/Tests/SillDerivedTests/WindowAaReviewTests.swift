// Copyright 2026 darko-display contributors. Licensed under the Apache License 2.0.
// SPDX-License-Identifier: Apache-2.0
//
// Per-window Aa's crash and busy-app cases, on the stand-in Mac.
//
// A window full screen when sharing stops goes back once it leaves full screen (in place and staged); a second
// Host never recovers the windows a live Host holds; a ledger that cannot be written moves nothing; a busy app's
// timed-out staged step keeps the window's real home (never the stage's coordinates); the ledger's lock and its
// atomic writes; random sessions.

#if os(macOS)
import CoreGraphics
import DarkoCore
import Foundation
import SillWindowResize
import Testing

@MainActor
@Suite("WindowAaResizer: full screen, a second Host, the ledger, a busy app")
struct WindowAaReviewTests {
    // MARK: Full screen when sharing stops

    @Test("In place: full screen when sharing stops, pending (and in the file) until it leaves full screen")
    func fullScreenInPlace() async {
        let (mac, resizer) = await shared()
        _ = await resizer.apply(aa(150))
        #expect(mac.frameOf(7) == R(100, 100, 800, 500))
        mac.wins[7]?.fullScreen = true
        let stopped = await resizer.captureTargetChanged(windowID: 0)      // session over / End Session / lock
        #expect(stopped.map(\.status) == [.pending] && stopped.first?.restorePending == true)
        #expect(resizer.restorePending == [7] && WindowLedgerStore(url: resizer.store.url).entry(7) != nil,
                "kept: a crash now still has its way back")
        // Still full screen at the next look: still pending.
        #expect(resizer.retryPendingRestores().map(\.status) == [.pending])
        // macOS gives it its windowed frame back as it leaves full screen; the next look puts it home.
        mac.wins[7]?.fullScreen = false
        #expect(resizer.screenLockChanged(locked: false).map(\.status) == [.off])
        #expect(mac.frameOf(7) == home && resizer.restorePending.isEmpty && resizer.store.entries.isEmpty)
    }

    @Test("Staged: full screen when sharing stops, put home once it leaves full screen")
    func fullScreenStaged() async {
        let (mac, _, resizer) = await staging()
        #expect(await resizer.apply(aa(150)).staged)
        mac.wins[7]?.fullScreen = true
        let stopped = await resizer.captureTargetChanged(windowID: 0)
        await resizer.stage?.waitForAfterLook()
        #expect(stopped.map(\.status) == [.pending] && resizer.restorePending == [7])
        #expect(WindowLedgerStore(url: resizer.store.url).entry(7)?.original == home)
        mac.wins[7]?.fullScreen = false
        _ = resizer.screenLockChanged(locked: false)
        #expect(mac.frameOf(7) == home && resizer.restorePending.isEmpty && resizer.store.entries.isEmpty)
    }

    @Test("Full screen at Quit: the file keeps it; the next launch puts it home once it is windowed")
    func fullScreenAtQuit() async {
        let (mac, resizer) = await shared()
        _ = await resizer.apply(aa(150))
        mac.wins[7]?.fullScreen = true
        #expect(resizer.restoreAll().map(\.status) == [.pending])
        resizer.store.releaseLock()                                        // the Host has quit
        mac.wins[7]?.fullScreen = false
        let relaunched = WindowAaResizer(system: mac, store: WindowLedgerStore(url: resizer.store.url))
        #expect(relaunched.recoverAtLaunch() == [WindowLedgerRecovery(windowID: 7, outcome: .restored(home, whole: true))])
        #expect(mac.frameOf(7) == home)
    }

    // MARK: A second Host

    @Test("A second Host's launch never recovers the windows a live Host holds")
    func secondHostLeavesALiveHostsWindows() async {
        let mac = FakeMac()
        mac.add(7, home)
        let first = WindowAaResizer(system: mac, store: temporaryLedger())
        #expect(first.recoverAtLaunch().isEmpty && first.store.holdsLock, "the lock is the live Host's from launch")
        await first.captureTargetChanged(windowID: 7)
        _ = await first.apply(aa(150))
        #expect(mac.frameOf(7) == R(100, 100, 800, 500) && first.fittedInPlace == [7])
        let second = WindowAaResizer(system: mac, store: WindowLedgerStore(url: first.store.url))
        #expect(second.recoverAtLaunch().isEmpty, "a window a live Host is holding is not stranded")
        #expect(mac.frameOf(7) == R(100, 100, 800, 500) && !second.store.holdsLock)
        #expect(FileManager.default.fileExists(atPath: first.store.url.path))
        // Nor does the second Host move a window of its own: its ledger can't be written.
        mac.add(8, R(300, 300, 1000, 700))
        await second.captureTargetChanged(windowID: 8)
        let refused = await second.apply(aa(150, window: 8))
        #expect(refused.status == .refused && mac.frameOf(8) == R(300, 300, 1000, 700))
        #expect(WindowLedgerStore(url: first.store.url).entry(8) == nil && second.store.lastWriteError != nil)
        // The first one ends (its process lets the lock go): the next launch is the owner, and recovers.
        first.store.releaseLock()
        let third = WindowAaResizer(system: mac, store: WindowLedgerStore(url: first.store.url))
        #expect(third.recoverAtLaunch() == [WindowLedgerRecovery(windowID: 7, outcome: .restored(home, whole: true))])
        #expect(mac.frameOf(7) == home && third.store.holdsLock)
    }

    // MARK: A ledger that cannot be written

    @Test("The ledger can't be written: the window is not moved (in place, and on the stage)")
    func ledgerWriteFails() async {
        let blocker = FileManager.default.temporaryDirectory.appendingPathComponent("darko-ledger-blocked-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: blocker.path, contents: Data())     // a FILE where the directory should be
        defer { try? FileManager.default.removeItem(at: blocker) }
        let url = blocker.appendingPathComponent("Host").appendingPathComponent(WindowLedgerStore.fileName)

        let (mac, resizer) = await shared(store: WindowLedgerStore(url: url))
        let result = await resizer.apply(aa(150))
        #expect(result.status == .refused && mac.frameOf(7) == home && mac.writes.isEmpty)
        #expect(resizer.store.entries.isEmpty && resizer.fittedInPlace.isEmpty, "nothing half-recorded in memory either")

        let (staged, _, stageResizer) = await staging(store: WindowLedgerStore(url: url))
        let onStage = await stageResizer.apply(aa(150))
        #expect(onStage.status == .refused && !onStage.staged && staged.frameOf(7) == home)
        #expect(stageResizer.stage?.stagedWindowID == nil)
    }

    @Test("begin and willAsk that fail leave the entry as it was")
    func failedWritesLeaveMemoryAsItWas() {
        let first = temporaryLedger()
        let second = WindowLedgerStore(url: first.url)
        #expect(first.acquireLock() && !second.acquireLock())
        let r = WindowRestore.Record(original: home, set: R(100, 100, 800, 500), asked: CGSize(width: 800, height: 500), moved: false)
        let e = WindowLedgerEntry(windowID: 7, identity: WindowIdentity(pid: 1, pidStartTime: 1, appName: "App", titleHash: ""),
                                  record: r, pendingAsked: nil, staged: false, homeDisplayUUID: nil, bootSessionUUID: "B",
                                  savedAt: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(!second.begin(e) && second.entry(7) == nil)
        #expect(first.begin(e))
        let loaded = WindowLedgerStore(url: first.url)
        #expect(loaded.entry(7) == e && !loaded.willAsk(7, size: CGSize(width: 640, height: 400)))
        #expect(loaded.entry(7)?.pendingAsked == nil)
        first.releaseLock()
        #expect(loaded.willAsk(7, size: CGSize(width: 640, height: 400)) && loaded.holdsLock)
        #expect(WindowLedgerStore(url: first.url).entry(7)?.pendingAsked == CGSize(width: 640, height: 400))
    }

    // MARK: A busy app during a staged step

    @Test("A staged step while the app beachballs: the session's end still puts it home")
    func busyAppDuringAStagedStep() async {
        let (mac, _, resizer) = await staging()
        #expect(await resizer.apply(aa(150)).staged)
        mac.busy = true
        let step = await resizer.apply(aa(100, seq: 2))
        #expect(step.status == .timedOut && step.restorePending, "not answering: its way home is pending")
        #expect(resizer.restorePending == [7] && resizer.fittedInPlace.isEmpty)
        #expect(WindowLedgerStore(url: resizer.store.url).entry(7)?.original == home)
        mac.busy = false
        let ended = await resizer.captureTargetChanged(windowID: 0)
        await resizer.stage?.waitForAfterLook()
        #expect(ended.map(\.status) == [.off])
        #expect(mac.frameOf(7) == home && resizer.store.entries.isEmpty)
    }

    @Test("A staged step while the app beachballs, then another step: home is the real one, never the stage's")
    func busyAppThenAnotherStep() async {
        let (mac, _, resizer) = await staging()
        #expect(await resizer.apply(aa(150)).staged)
        mac.busy = true
        _ = await resizer.apply(aa(100, seq: 2))
        mac.busy = false
        await resizer.captureTargetChanged(windowID: 7)                     // still shared: the way home goes through
        let again = await resizer.apply(aa(125, seq: 3))
        #expect(again.status == .applied && again.staged)
        #expect(WindowLedgerStore(url: resizer.store.url).entry(7)?.original == home)
        _ = await resizer.captureTargetChanged(windowID: 0)
        await resizer.stage?.waitForAfterLook()
        #expect(mac.frameOf(7) == home && resizer.store.entries.isEmpty)
    }

    @Test("A window not staged takes the ledger's staged home over the frame it was left at")
    func storedHomeWins() async {
        let mac = FakeMac()
        mac.add(7, R(0, 25, 800, 500))                                     // left where macOS dumped it
        let store = temporaryLedger()
        let r = WindowRestore.Record(original: home, set: R(1612, 24, 800, 500), asked: CGSize(width: 800, height: 500), moved: false)
        #expect(store.begin(store.makeEntry(windowID: 7, handle: 7, record: r, pendingAsked: nil, staged: true, on: mac)))
        let provider = FakeStageProvider(mac: mac)
        let stage = WindowStage(system: mac, provider: provider, store: store)
        _ = try? await stage.prepare(windowID: 7, handle: 7, wanted: CGSize(width: 960, height: 600),
                                     envelope: CGSize(width: 960, height: 600))
        #expect(stage.stagedWindowID == 7 && store.entry(7)?.original == home)
        stage.release()
        #expect(mac.frameOf(7) == home)
    }

    // MARK: The file

    @Test("Atomic writes land whole, no temporary file left; the lock file is 0600 beside it")
    func atomicWrite() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("darko-ledger-sync-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(WindowLedgerStore.fileName)
        try WindowLedgerStore.atomicWrite(Data("one".utf8), to: url)
        try WindowLedgerStore.atomicWrite(Data("two".utf8), to: url)
        #expect(try Data(contentsOf: url) == Data("two".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == [WindowLedgerStore.fileName])
        let store = WindowLedgerStore(url: url)
        #expect(store.acquireLock())
        let attributes = try FileManager.default.attributesOfItem(atPath: store.lockURL.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        store.releaseLock()
        #expect(!store.holdsLock && WindowLedgerStore(url: url).acquireLock())
    }

    // MARK: Random sessions

    /// SplitMix64: a failing session runs again by its seed.
    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9e37_79b9_7f4a_7c15
            let a = (state ^ (state >> 30)) &* 0xbf58_476d_1ce4_e5b9
            let b = (a ^ (a >> 27)) &* 0x94d0_49bb_1331_11eb
            return b ^ (b >> 31)
        }
    }

    @Test("Random sessions: a window the Host lets go is home, or its own size where the person moved it")
    func randomSessions() async {
        for seed: UInt64 in 0..<300 {
            var g = Seeded(state: seed)
            let (mac, provider, resizer) = await staging()
            mac.add(8, R(600, 300, 700, 500), pid: 200, minSize: CGSize(width: 500, height: 400))
            var homes = mac.wins.mapValues(\.frame)
            var moved: Set<CGWindowID> = []                                  // by the person, while the Host had it sized
            func check() {
                let held = resizer.fittedInPlace.union(resizer.restorePending).union(resizer.stage?.stagedWindowID.map { [$0] } ?? [])
                for id in mac.wins.keys where !held.contains(id) {
                    if moved.remove(id) != nil { homes[id]?.origin = mac.wins[id]!.frame.origin }
                    #expect(mac.frameOf(id) == homes[id], "seed \(seed), window \(id)")
                }
            }
            for _ in 0..<30 {
                let id: CGWindowID = Bool.random(using: &g) ? 7 : 8
                switch Int.random(in: 0..<10, using: &g) {
                case 0...3:
                    _ = await resizer.apply(aa(DarkoWindowAaSet.allowedAaX100.randomElement(using: &g)!, .random(in: 300...1400, using: &g),
                                               .random(in: 300...1000, using: &g), window: id))
                case 4: _ = await resizer.apply(off(id))
                case 5: await resizer.captureTargetChanged(windowID: [0, 7, 8].randomElement(using: &g))
                case 6:
                    mac.locked.toggle()
                    resizer.screenLockChanged(locked: mac.locked)
                case 7: resizer.preferStage.toggle()
                case 8:
                    provider.hostVirtualDisplayActive.toggle()
                    resizer.hostVirtualDisplayChanged(active: provider.hostVirtualDisplayActive)
                default:                                                     // the person moves it, on the display
                    if mac.locked || resizer.stage?.stagedWindowID == id || resizer.restorePending.contains(id) { continue }
                    mac.wins[id]?.frame.origin = CGPoint(x: .random(in: 0...300, using: &g), y: .random(in: 25...140, using: &g))
                    if resizer.fittedInPlace.contains(id) { moved.insert(id) } else { homes[id] = mac.frameOf(id) }
                }
                await resizer.stage?.waitForAfterLook()
                check()
            }
            mac.locked = false
            resizer.screenLockChanged(locked: false)
            await resizer.captureTargetChanged(windowID: nil)
            await resizer.stage?.waitForAfterLook()
            check()
            #expect(resizer.fittedInPlace.isEmpty && resizer.restorePending.isEmpty && resizer.store.entries.isEmpty, "seed \(seed)")
            #expect(resizer.stage?.display == nil, "seed \(seed)")
        }
    }
}
#endif
