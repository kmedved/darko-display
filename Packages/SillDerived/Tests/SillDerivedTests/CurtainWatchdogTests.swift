// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 darko-display contributors. Written for darko-display (not derived from Sill's sources):
// CurtainWatchdog with its hooks stood in for, so `_exit` and `open` are recorded, never made.
//
// Fires at 10 s of silence while armed; a beat resets it; disarmed never fires; the relaunch at most once
// in 600 s (its record written before the end); a dry run only says so and never exits.

#if os(macOS)
import Foundation
import SillPrivacyCurtain
import Testing

/// What the watchdog called out to.
final class WatchdogRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _now = 100.0
    private var _wall = 1_800_000_000.0
    private var _exits: [Int32] = []
    private var _launches: [[String]] = []
    private var _lines: [String] = []
    private var _flushes = 0
    private var _locks: [Double] = []
    /// Every call, in order: "lock", "log", "exit", for the lock-before-exit order.
    private var _calls: [String] = []
    var lockShows = true

    var now: Double {
        get { lock.withLock { _now } }
        set { lock.withLock { _now = newValue } }
    }
    var wall: Double {
        get { lock.withLock { _wall } }
        set { lock.withLock { _wall = newValue } }
    }
    var exits: [Int32] { lock.withLock { _exits } }
    var launches: [[String]] { lock.withLock { _launches } }
    var lines: [String] { lock.withLock { _lines } }
    var flushes: Int { lock.withLock { _flushes } }
    var locks: [Double] { lock.withLock { _locks } }
    var calls: [String] { lock.withLock { _calls } }

    let recordURL: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("darko-curtain-watchdog-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent("curtain-watchdog")

    func hooks(backupExitDelay: Double = 3600) -> CurtainWatchdog.Hooks {
        CurtainWatchdog.Hooks(now: { [self] in now },
                              wallClock: { [self] in wall },
                              hardExit: { [self] code in lock.withLock { _exits.append(code); _calls.append("exit") } },
                              launch: { [self] command in lock.withLock { _launches.append(command) } },
                              recordURL: recordURL,
                              backupExitDelay: backupExitDelay,
                              log: { [self] line in lock.withLock { _lines.append(line); _calls.append("log") } },
                              flush: { [self] in lock.withLock { _flushes += 1 } },
                              // A stand-in: this Mac is never locked by a test.
                              lock: { [self] wait in lock.withLock { _locks.append(wait); _calls.append("lock") }; return lockShows })
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: recordURL.deletingLastPathComponent())
    }
}

@Suite("Curtain: CurtainWatchdog")
struct CurtainWatchdogTests {
    let bundle = "/Applications/Darko Host.app"

    @Test("Fires at 10 s without a beat while armed: logs, flushes, reopens, records, exits 70")
    func fires() {
        let r = WatchdogRecorder()
        defer { r.cleanUp() }
        let dog = CurtainWatchdog(mode: .real(bundlePath: bundle), hooks: r.hooks())
        dog.arm(timer: false)
        #expect(dog.armed)
        r.now = 109
        #expect(!dog.check())
        dog.beat()                                                   // the main actor answered at 109
        r.now = 118
        #expect(!dog.check())
        #expect(r.exits.isEmpty)
        r.now = 119
        #expect(dog.check())
        #expect(r.exits == [70])
        #expect(r.lines == [CurtainPolicy.Words.watchdog])
        #expect(r.flushes == 1)
        #expect(r.launches == [["/usr/bin/open", "-n", "-g", bundle]])
        #expect(CurtainWatchdog.lastReopen(at: r.recordURL) == r.wall)
    }

    @Test("Lock This Mac When the Curtain Lifts: the end locks first, then exits (F3/F4: never an unlocked Mac)")
    func locksBeforeExit() {
        let r = WatchdogRecorder()
        defer { r.cleanUp() }
        let dog = CurtainWatchdog(mode: .real(bundlePath: bundle), hooks: r.hooks(backupExitDelay: 2))
        dog.arm(timer: false, locksOnEnd: true)
        #expect(dog.locksOnEnd)
        r.now += 10
        #expect(dog.check())
        #expect(r.locks == [0.9], "waited at most lockWait (under half the backup exit)")
        #expect(r.calls.first == "lock" && r.calls.last == "exit")
        #expect(r.lines == [CurtainPolicy.Words.watchdog, CurtainPolicy.Words.watchdogLocked])
        #expect(r.exits.first == 70)

        // Not shown in time: said so, and the end comes all the same.
        let notShown = WatchdogRecorder()
        defer { notShown.cleanUp() }
        notShown.lockShows = false
        let late = CurtainWatchdog(mode: .real(bundlePath: bundle), hooks: notShown.hooks())
        late.arm(timer: false, locksOnEnd: true)
        notShown.now += 10
        #expect(late.check())
        #expect(notShown.lines.last == CurtainPolicy.Words.watchdogLockFailed && notShown.exits == [70])

        // The setting off (or turned off while up): no lock.
        let off = WatchdogRecorder()
        defer { off.cleanUp() }
        let plain = CurtainWatchdog(mode: .real(bundlePath: bundle), hooks: off.hooks())
        plain.arm(timer: false, locksOnEnd: true)
        plain.setLocksOnEnd(false)
        off.now += 10
        #expect(plain.check())
        #expect(off.locks.isEmpty && off.exits == [70] && off.lines == [CurtainPolicy.Words.watchdog])

        // A dry run never locks.
        let dry = WatchdogRecorder()
        defer { dry.cleanUp() }
        let dryDog = CurtainWatchdog(mode: .dry, hooks: dry.hooks())
        dryDog.arm(timer: false, locksOnEnd: true)
        dry.now += 10
        #expect(dryDog.check())
        #expect(dry.locks.isEmpty && dry.exits.isEmpty)
    }

    @Test("Reopens at most once in 600 s; the end still comes")
    func relaunchSpacing() {
        let r = WatchdogRecorder()
        defer { r.cleanUp() }
        CurtainWatchdog.record(r.wall - 599, at: r.recordURL)
        let dog = CurtainWatchdog(mode: .real(bundlePath: bundle), hooks: r.hooks())
        dog.arm(timer: false)
        r.now += 10
        #expect(dog.check())
        #expect(r.launches.isEmpty)
        #expect(r.lines == [CurtainPolicy.Words.watchdogNoReopen])
        #expect(r.exits == [70])
        #expect(CurtainWatchdog.lastReopen(at: r.recordURL) == r.wall - 599)   // unchanged

        let later = WatchdogRecorder()
        defer { later.cleanUp() }
        CurtainWatchdog.record(later.wall - 600, at: later.recordURL)
        let again = CurtainWatchdog(mode: .real(bundlePath: bundle), hooks: later.hooks())
        again.arm(timer: false)
        later.now += 10
        #expect(again.check())
        #expect(later.launches.count == 1)
    }

    @Test("Not an .app: no reopening, the end still comes")
    func bareBinary() {
        let r = WatchdogRecorder()
        defer { r.cleanUp() }
        let dog = CurtainWatchdog(mode: .real(bundlePath: "/usr/local/bin/darko-host"), hooks: r.hooks())
        dog.arm(timer: false)
        r.now += 10
        #expect(dog.check())
        #expect(r.launches.isEmpty && r.exits == [70])
    }

    @Test("Disarmed, or never armed: never fires")
    func disarmed() {
        let r = WatchdogRecorder()
        defer { r.cleanUp() }
        let dog = CurtainWatchdog(mode: .real(bundlePath: bundle), hooks: r.hooks())
        r.now += 60
        #expect(!dog.check())
        dog.arm(timer: false)
        dog.disarm()
        #expect(!dog.armed)
        r.now += 60
        #expect(!dog.check())
        #expect(r.exits.isEmpty && r.launches.isEmpty && r.lines.isEmpty)
    }

    @Test("A dry run says so, never exits or reopens, and counts again")
    func dry() {
        let r = WatchdogRecorder()
        defer { r.cleanUp() }
        let dog = CurtainWatchdog(mode: .dry, hooks: r.hooks())
        dog.arm(timer: false)
        r.now += 10
        #expect(dog.check())
        #expect(r.lines == [CurtainPolicy.Words.dryWatchdog])
        r.now += 5
        #expect(!dog.check())
        r.now += 5
        #expect(dog.check())
        #expect(r.exits.isEmpty && r.launches.isEmpty && r.flushes == 0)
        #expect(CurtainWatchdog.lastReopen(at: r.recordURL) == nil)
    }

    @Test("A second exit follows in case the first's line or log is what is stuck")
    func backupExit() async throws {
        let r = WatchdogRecorder()
        defer { r.cleanUp() }
        let dog = CurtainWatchdog(mode: .real(bundlePath: bundle), hooks: r.hooks(backupExitDelay: 0.01))
        dog.arm(timer: false)
        r.now += 10
        #expect(dog.check())
        for _ in 0..<100 where r.exits.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(r.exits == [70, 70])
    }

    @Test("The record: written, read back; the clock stops in sleep")
    func record() {
        let r = WatchdogRecorder()
        defer { r.cleanUp() }
        #expect(CurtainWatchdog.lastReopen(at: r.recordURL) == nil)
        CurtainWatchdog.record(1_800_000_123.5, at: r.recordURL)
        #expect(CurtainWatchdog.lastReopen(at: r.recordURL) == 1_800_000_123.5)
        #expect(CurtainWatchdog.lastReopen(at: nil) == nil)
        #expect(CurtainWatchdog.defaultRecordURL?.path.hasSuffix("Darko Host/curtain-watchdog") == true)
        let a = CurtainWatchdog.uptime()
        #expect(a > 0 && CurtainWatchdog.uptime() >= a)
    }
}
#endif
