// DarkoAudio tests — ScreenLockMonitor: the session dictionary is the only authority; loginwindow's
// notifications only make it read again, at once and in a bounded recheck.
//
// Copyright 2026 darko-display contributors. Licensed under the Apache License, Version 2.0 (see LICENSE).
// Written for darko-display (no Sill code): the monitor checked is ScreenLockMonitor.swift's, whose notification
// names and dictionary keys are derived from Sill's (see that file and NOTICE).

#if os(macOS)
import DarkoAudioHost
import Foundation
import Testing

/// A session dictionary the test sets, and a clock that moves only when told.
@MainActor
private final class FakeConsole {
    var dictionary: [String: Any]?
    private(set) var reads = 0
    private(set) var now = 0.0
    private var pending: [(id: Int, at: Double, body: @MainActor @Sendable () -> Void)] = []
    private var nextID = 0
    /// What the monitor reported, in order: `onChange`'s Bools and `onStateChange`'s states.
    private(set) var changes: [Bool] = []
    private(set) var states: [ScreenLockState] = []

    init(_ state: ScreenLockState) { set(state) }

    /// Reads now pending on the clock.
    var scheduled: Int { pending.count }

    func set(_ state: ScreenLockState) {
        switch state {
        case .unlocked: dictionary = ["kCGSSessionOnConsoleKey": true, "CGSSessionScreenIsLocked": false]
        case .locked: dictionary = ["kCGSSessionOnConsoleKey": true, "CGSSessionScreenIsLocked": true]
        case .offConsole: dictionary = ["kCGSSessionOnConsoleKey": false]
        }
    }

    func read() -> [String: Any]? {
        reads += 1
        return dictionary
    }

    func schedule(_ seconds: Double, _ body: @escaping @MainActor @Sendable () -> Void) -> @MainActor () -> Void {
        nextID += 1
        let id = nextID
        pending.append((id, now + seconds, body))
        return { [weak self] in self?.pending.removeAll { $0.id == id } }
    }

    /// Runs every read due within `seconds`, in time order, the clock at each one's time.
    func advance(by seconds: Double) {
        let end = now + seconds
        while let next = pending.filter({ $0.at <= end + 1e-9 }).min(by: { $0.at < $1.at }) {
            pending.removeAll { $0.id == next.id }
            now = next.at
            next.body()
        }
        now = end
    }

    /// A started monitor over this console, its reports recorded here.
    func monitor() -> ScreenLockMonitor {
        let m = ScreenLockMonitor(sessionDictionary: { [unowned self] in self.read() },
                                  schedule: { [unowned self] in self.schedule($0, $1) }, listens: false)
        m.onChange = { [unowned self] in self.changes.append($0) }
        m.onStateChange = { [unowned self] in self.states.append($0) }
        m.start()
        return m
    }
}

@MainActor
@Suite("ScreenLockMonitor: the session dictionary decides")
struct ScreenLockMonitorTests {
    @Test("Constants: 100 ms × 20, 2 s at most")
    func constants() {
        #expect(ScreenLockMonitor.recheckInterval == 0.1 && ScreenLockMonitor.recheckLimit == 20)
    }

    @Test("Back on the console (Fast User Switching) onto a login window still locked: never an unlock")
    func backOnConsoleStillLocked() {
        let console = FakeConsole(.offConsole)
        let monitor = console.monitor()
        #expect(monitor.state == .offConsole && monitor.isLocked && !monitor.isOnConsole)
        console.set(.locked)
        monitor.notificationReceived("com.apple.sessionDidMoveOnConsole")
        #expect(monitor.state == .locked && monitor.isLocked && monitor.isOnConsole)
        #expect(console.changes.isEmpty, "locked all along: no onChange, least of all false")
        #expect(console.states == [.locked])
        #expect(console.scheduled == 0 && monitor.recheckClaim == nil, "back on the console shows: no recheck")
        console.advance(by: 5)
        #expect(console.changes.isEmpty && monitor.isLocked)
    }

    @Test("Back on the console with the dictionary lagging: still locked through the recheck, unlocked only once it says so")
    func backOnConsoleLagging() {
        let console = FakeConsole(.offConsole)
        let monitor = console.monitor()
        monitor.notificationReceived("com.apple.sessionDidMoveOnConsole")
        #expect(monitor.state == .offConsole && monitor.recheckClaim == .onConsole && console.scheduled == 1)
        console.advance(by: 0.35)
        #expect(console.changes.isEmpty && monitor.isLocked)
        console.set(.locked)                                          // the login window, still locked
        console.advance(by: 0.1)
        #expect(monitor.state == .locked && console.changes.isEmpty && console.states == [.locked])
        #expect(monitor.recheckClaim == nil && console.scheduled == 0, "the claim shows: the recheck is over")
        // The person types their password: loginwindow's unlock, the dictionary already unlocked.
        console.set(.unlocked)
        monitor.notificationReceived("com.apple.screenIsUnlocked")
        #expect(console.changes == [false] && console.states == [.locked, .unlocked])
    }

    @Test("A spoofed screenIsLocked on an unlocked console reports nothing, however long it is rechecked")
    func spoofedLock() {
        let console = FakeConsole(.unlocked)
        let monitor = console.monitor()
        let readsAtStart = console.reads
        monitor.notificationReceived("com.apple.screenIsLocked")
        #expect(!monitor.isLocked && monitor.state == .unlocked && console.changes.isEmpty)
        #expect(monitor.recheckClaim == .locked)
        console.advance(by: 10)
        #expect(!monitor.isLocked && console.changes.isEmpty && console.states.isEmpty)
        #expect(console.reads - readsAtStart == 1 + ScreenLockMonitor.recheckLimit, "one read now, then 20: bounded")
        #expect(monitor.recheckClaim == nil && console.scheduled == 0)
    }

    @Test("A spoofed screenIsUnlocked on a locked console reports nothing")
    func spoofedUnlock() {
        let console = FakeConsole(.locked)
        let monitor = console.monitor()
        monitor.notificationReceived("com.apple.screenIsUnlocked")
        console.advance(by: 10)
        #expect(monitor.isLocked && console.changes.isEmpty && console.scheduled == 0)
    }

    @Test("A real lock the dictionary shows 250 ms late: picked up by the recheck, which then stops")
    func lateLock() {
        let console = FakeConsole(.unlocked)
        let monitor = console.monitor()
        monitor.notificationReceived("com.apple.screenIsLocked")
        console.advance(by: 0.2)
        #expect(console.changes.isEmpty, "two reads, the dictionary still unlocked")
        console.set(.locked)
        console.advance(by: 0.1)
        #expect(console.changes == [true] && console.states == [.locked] && monitor.isLocked)
        #expect(monitor.recheckClaim == nil && console.scheduled == 0)
        let reads = console.reads
        console.advance(by: 5)
        #expect(console.reads == reads, "no read after the claim showed")
    }

    @Test("A real lock the dictionary already shows: reported at once, no recheck")
    func immediateLock() {
        let console = FakeConsole(.unlocked)
        let monitor = console.monitor()
        console.set(.locked)
        monitor.notificationReceived("com.apple.screenIsLocked")
        #expect(console.changes == [true] && monitor.state == .locked && console.scheduled == 0)
    }

    @Test("Off the console after a lock: the state changes (onStateChange), isLocked does not (no onChange)")
    func lockedThenOffConsole() {
        let console = FakeConsole(.locked)
        let monitor = console.monitor()
        console.set(.offConsole)
        monitor.notificationReceived("com.apple.sessionDidMoveOffConsole")
        #expect(monitor.state == .offConsole && console.changes.isEmpty && console.states == [.offConsole])
    }

    @Test("A later notification replaces the recheck; stop ends it; nothing while stopped or for another name")
    func replacedAndStopped() {
        let console = FakeConsole(.unlocked)
        let monitor = console.monitor()
        monitor.notificationReceived("com.apple.screenIsLocked")              // spoofed
        console.advance(by: 0.15)
        monitor.notificationReceived("com.apple.sessionDidMoveOffConsole")    // spoofed too
        #expect(monitor.recheckClaim == .offConsole && console.scheduled == 1, "one recheck at a time")
        monitor.stop()
        #expect(monitor.recheckClaim == nil && console.scheduled == 0)
        let reads = console.reads
        console.set(.locked)
        monitor.notificationReceived("com.apple.screenIsLocked")
        monitor.notificationReceived("com.example.screenIsLocked")
        console.advance(by: 5)
        #expect(console.reads == reads && !monitor.isLocked && console.changes.isEmpty, "stopped: nothing read")
        monitor.start()
        #expect(monitor.isLocked && console.changes.isEmpty, "start reads the state without a callback")
    }

    @Test("A recheck that was cancelled but runs all the same changes nothing")
    func cancelledRecheckIgnored() {
        // A schedule whose cancel does nothing: the read runs late, after another notification replaced it.
        final class Bodies { var list: [@MainActor @Sendable () -> Void] = [] }
        let console = FakeConsole(.unlocked)
        let bodies = Bodies()
        let monitor = ScreenLockMonitor(sessionDictionary: { console.read() },
                                        schedule: { _, body in bodies.list.append(body); return {} }, listens: false)
        monitor.start()
        monitor.notificationReceived("com.apple.screenIsLocked")
        monitor.notificationReceived("com.apple.screenIsUnlocked")         // met at once: the recheck is over
        #expect(monitor.recheckClaim == nil && bodies.list.count == 1)
        console.set(.locked)
        let reads = console.reads
        bodies.list[0]()
        #expect(console.reads == reads && !monitor.isLocked, "the stale read never ran")
    }
}
#endif
