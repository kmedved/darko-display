// Derived from Sill (github.com/Saffsanity/sill) Tests/checks/darken/main.swift at 16a7d44 (its checks of DarkenPolicy's rules 3, 4, 6–9 and 11–15 and the watchdog's decisions). Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display: Swift Testing; one Viewer session's `set` in place of counted sessions and scopes; the two-step raise (no show before the exclusion is confirmed, tokened answers, a refusal lifts as unsupported); display changes that show the new windows before the old ones go; a remote Auto-Unlock that keeps the curtain dark; a lift's lock refused or not shown that keeps it dark and is asked again (Sill lifted anyway), and no gate or peer that may not curtain lifting it while its end is pending; Esc ×3 only with its setting; the screens' choice (the stage out, the mirror master in, a mirror slave out); darko-display's wire numbers.
// SPDX-License-Identifier: Apache-2.0
//
// CurtainPolicy: the exact state machine, events in and actions out, on a clock the test owns.

import SillPrivacyCurtain
import Testing

private typealias Policy = CurtainPolicy
private typealias Action = CurtainPolicy.Action
private typealias Words = CurtainPolicy.Words

private func isPrepare(_ a: Action) -> Bool { if case .prepare = a { true } else { false } }
private func isDrop(_ a: Action) -> Bool { if case .drop = a { true } else { false } }
private func isState(_ a: Action) -> Bool { if case .state = a { true } else { false } }
private func before(_ first: Action, _ second: Action, in actions: [Action]) -> Bool {
    guard let a = actions.firstIndex(of: first), let b = actions.firstIndex(of: second) else { return false }
    return a < b
}

/// Unlocked, screens 1 and 2 listed, a session connected: nothing asked yet.
private func ready(_ settings: Policy.Settings = Policy.Settings(),
                   environment: Policy.Environment = Policy.Environment(actsForReal: true),
                   screens: [UInt32] = [1, 2]) -> Policy.State {
    var s = Policy.State(settings: settings, environment: environment)
    _ = s.screenLock(.unlocked, at: 0)
    _ = s.displaysChanged(screens, at: 0)
    _ = s.sessionBegan(at: 0)
    return s
}

/// The curtain asked for at 0 and its exclusion confirmed: up.
private func up(_ settings: Policy.Settings = Policy.Settings(),
                environment: Policy.Environment = Policy.Environment(actsForReal: true),
                hideCursor: Bool = true) -> Policy.State {
    var s = ready(settings, environment: environment)
    _ = s.set(enabled: true, hideCursor: hideCursor, peerAllowed: true, at: 0)
    _ = s.exclusionResult(ok: true, token: s.exclusionToken, at: 0)
    return s
}

@Suite("Curtain: CurtainPolicy")
struct CurtainPolicyTests {
    @Test("Constants as the blueprint fixes them")
    func constants() {
        #expect(Policy.windowLevel == 1501)
        #expect(Policy.windowOpaque)
        #expect(Policy.liftGrace == 5)
        #expect(Policy.lockConfirm == 3)
        #expect(Policy.holdSlack == 1)
        #expect(Policy.lockRetryInterval == 5 && Policy.lockRetryMax == 60)
        #expect(Policy.remoteUnlockWindow == 10)
        #expect(Policy.hintFor == 10)
        #expect(Policy.beat == 1)
        #expect(Policy.hangLimit == 10)
        #expect(Policy.relaunchSpacing == 600)
        #expect(Policy.escTripleWindow == 1.5)
        #expect(Policy.escTripleCount == 3)
    }

    @Test("Wire numbers: DarkoCurtainStatus and DarkoCurtainFlags")
    func wire() {
        #expect(Policy.Status.allCases.map(\.rawValue) == (0...9).map { UInt8($0) })
        #expect(Policy.Status.liftPending.rawValue == 9 && Policy.Status.takenBack.rawValue == 6)
        #expect(Policy.Flags.cursorHidden.rawValue == 1 && Policy.Flags.cursorHideUnavailable.rawValue == 2)
        #expect(Policy.Flags.localKeysUnobserved.rawValue == 4 && Policy.Flags.locksOnLocalInput.rawValue == 8)
        #expect(Policy.Flags.locksOnLift.rawValue == 16 && Policy.Flags.dryRun.rawValue == 32)
        #expect(Policy.Flags.recoveredByWatchdog.rawValue == 64)
    }

    @Test("Curtains for real only in the bundle, never synthetic or under XCTest")
    func forReal() {
        #expect(Policy.actsForReal(bundled: true, synthetic: false, underXCTest: false))
        #expect(!Policy.actsForReal(bundled: false, synthetic: false, underXCTest: false))
        #expect(!Policy.actsForReal(bundled: true, synthetic: true, underXCTest: false))
        #expect(!Policy.actsForReal(bundled: true, synthetic: false, underXCTest: true))
        #expect(Policy.underXCTest(environment: ["XCTestConfigurationFilePath": "/x"]))
        #expect(!Policy.underXCTest(environment: ["HOME": "/Users/x"]))
    }

    @Test("Screens: the stage out, the mirror master in, a mirror slave out")
    func screens() {
        let displays = [
            Policy.Display(id: 1, width: 3024, height: 1964),                // the built-in panel
            Policy.Display(id: 7, width: 2560, height: 1600),                // Glass Act's virtual display: the master
            Policy.Display(id: 2, mirrors: 7, width: 2560, height: 1600),    // a panel mirroring it
            Policy.Display(id: 9, width: 1920, height: 1080),                // the per-window Aa stage
            Policy.Display(id: 4, width: 0, height: 0),
        ]
        #expect(Policy.screens(displays, stage: 9) == [1, 7])
        #expect(Policy.screens(displays, stage: nil) == [1, 7, 9])
    }

    @Test("Which local events count")
    func localKinds() {
        #expect(Policy.localKind(eventType: 10, keyCode: 53) == .escape)
        #expect(Policy.localKind(eventType: 10, keyCode: 0) == .key)
        for click in [1, 3, 25] { #expect(Policy.localKind(eventType: click) == .click) }
        for move in [5, 6, 7, 27, 22] { #expect(Policy.localKind(eventType: move) == .move) }
        for nothing in [2, 4, 11, 12, 26] { #expect(Policy.localKind(eventType: nothing) == nil) }
        #expect(Set(Policy.watchedEventTypes) == [10, 1, 3, 25, 5, 6, 7, 27, 22])
    }

    @Test("Nothing shows until the exclusion is confirmed; an older answer is ignored")
    func noShowBeforeExclusion() {
        var s = ready()
        let ask = s.set(enabled: true, hideCursor: true, peerAllowed: true, at: 0)
        #expect(ask == [.prepare([1, 2]), .requestExclusion(token: 1)])
        #expect(s.phase == .preparing)
        #expect(!s.report.active)
        #expect(!s.shouldHidePointer)
        #expect(s.exclusionResult(ok: true, token: 99, at: 0).isEmpty)
        #expect(s.phase == .preparing)
        let shown = s.exclusionResult(ok: true, token: 1, at: 0.1)
        #expect(shown.first == .show)
        #expect(before(.show, .pointer(hidden: true), in: shown))
        #expect(shown.contains(.hint(.lock, seconds: 10)))
        let report = Policy.Report(active: true, status: .active, flags: [.cursorHidden, .locksOnLocalInput, .locksOnLift],
                                   epoch: 1, screens: 2)
        #expect(s.report == report)
        #expect(shown.last == .state(report))
        // A second answer to the same request: nothing.
        #expect(s.exclusionResult(ok: true, token: 1, at: 0.2).isEmpty)
    }

    @Test("A refused exclusion never shows: down, unsupported, tried again when asked")
    func refusedExclusion() {
        var s = ready()
        _ = s.set(enabled: true, hideCursor: true, peerAllowed: true, at: 0)
        let refused = s.exclusionResult(ok: false, token: 1, at: 0)
        #expect(refused.first == .line(Words.unsupported))
        #expect(!refused.contains(.show))
        #expect(refused.contains(.lift))
        #expect(s.phase == .off && s.status == .unsupported)
        let again = s.set(enabled: true, hideCursor: true, peerAllowed: true, at: 1)
        #expect(again.contains(.requestExclusion(token: 2)))
        #expect(s.phase == .preparing)
    }

    @Test("The session's end: 5 s grace, then a lock, then the lift once the lock shows")
    func graceLockLift() {
        var s = up()
        let ended = s.sessionEnded(at: 10)
        #expect(ended.first == .line(Words.sessionEnded))
        #expect(s.status == .liftPending && s.pending)
        #expect(!s.tick(at: 14.9).contains(.lift))
        let grace = s.tick(at: 15)
        #expect(Array(grace.prefix(2)) == [.line(Words.lockingToLift), .lock])
        #expect(!grace.contains(.lift))
        #expect(s.phase == .up)
        let locked = s.screenLock(.locked, at: 16)
        #expect(locked.first == .line(Words.lockedThenLifted))
        #expect(before(.pointer(hidden: false), .lift, in: locked))
        #expect(s.phase == .off && s.status == .off && !s.report.active)
        #expect(!s.pending)
    }

    @Test("The lift's lock not shown within 3 + 1 s: dark still, asked again 5 s on, then 10; lifted once it shows")
    func lockNotShownHolds() {
        var s = up()
        _ = s.sessionEnded(at: 10)
        _ = s.tick(at: 15)                                                   // the grace is over: .lock
        #expect(!s.tick(at: 18.9).contains(.lift))
        let timedOut = s.tick(at: 19)
        #expect(timedOut.first == .line(Words.lockNotShownHolding(5)))
        #expect(!timedOut.contains(.lift) && !timedOut.contains(.lock))
        #expect(s.phase == .up && s.report.active && s.status == .liftPending && s.pending)
        #expect(s.pointerHidden)                                              // nothing of the desktop shows
        #expect(!s.tick(at: 23.9).contains(.lock))
        let again = s.tick(at: 24)
        #expect(Array(again.prefix(2)) == [.line(Words.lockingAgain(2)), .lock])
        #expect(!again.contains(.lift))
        // Not shown again: dark still, the next one 10 s on.
        #expect(s.tick(at: 28).first == .line(Words.lockNotShownHolding(10)))
        #expect(!s.tick(at: 37.9).contains(.lock))
        #expect(s.tick(at: 38).contains(.lock))
        #expect(s.phase == .up && s.liftLockFailures == 2)
        // The lock shows at last: the curtain lifts under the lock screen, the pointer first.
        let locked = s.screenLock(.locked, at: 39)
        #expect(locked.first == .line(Words.lockedThenLifted))
        #expect(before(.pointer(hidden: false), .lift, in: locked))
        #expect(s.phase == .off && s.status == .off && !s.pending)
        #expect(s.liftLockFailures == 0 && s.liftLockAskedAt == nil && s.liftLockRetryAt == nil)
    }

    @Test("The lift's lock refused by macOS: never lifted; asked again with backoff to 60 s; lifted once a lock shows")
    func lockRefusedHolds() {
        #expect([1, 2, 3, 4, 5, 50].map { Policy.lockRetryDelay(failures: $0) } == [5, 10, 20, 40, 60, 60])
        var r = up()
        _ = r.sessionEnded(at: 10)
        _ = r.tick(at: 15)
        let refused = r.lockCall(ok: false, at: 15.2)
        #expect(refused.first == .line(Words.couldNotLockHolding(5)))
        #expect(!refused.contains(.lift))
        #expect(r.phase == .up && r.report.active && r.status == .liftPending)
        // The refused lock's showing is no longer awaited, and nothing lifts at its old deadline.
        let quiet = r.tick(at: 19.2)
        #expect(!quiet.contains(.lift) && !quiet.contains(.lock))
        #expect(r.tick(at: 20.2).contains(.lock))                             // 5 s after the refusal
        _ = r.lockCall(ok: false, at: 20.3)
        #expect(!r.tick(at: 30.2).contains(.lock))
        #expect(r.tick(at: 30.3).contains(.lock))                             // 10 s after the second
        // Refused for minutes on end: dark all along, asked at most once a minute.
        var t = 30.4
        var locks = 0
        for _ in 0..<600 {
            let out = r.lockCall(ok: false, at: t) + r.tick(at: t + 0.5)
            #expect(!out.contains(.lift))
            locks += out.filter { $0 == .lock }.count
            t += 1
        }
        #expect(r.phase == .up && r.status == .liftPending)
        #expect(locks <= 600 / 60 + 3)
        // A stray refusal while no lift's lock is awaited changes nothing.
        _ = r.lockCall(ok: false, at: t)
        #expect(r.liftLockAskedAt == nil && r.liftLockRetryAt != nil)
        let failures = r.liftLockFailures
        #expect(!r.lockCall(ok: false, at: t + 0.1).contains(.lift))
        #expect(r.liftLockFailures == failures)
        let locked = r.screenLock(.locked, at: t + 1)
        #expect(locked.first == .line(Words.lockedThenLifted) && locked.contains(.lift))
        #expect(r.phase == .off && !r.pending)
    }

    @Test("Held for its lock: the hotkey, Esc ×3, a local unlock and quitting lift at once")
    func heldEscapes() {
        func held(_ settings: Policy.Settings = Policy.Settings()) -> Policy.State {
            var s = up(settings)
            _ = s.sessionEnded(at: 10)
            _ = s.tick(at: 15)
            _ = s.lockCall(ok: false, at: 15.1)
            #expect(s.phase == .up && s.status == .liftPending)
            return s
        }
        var hatch = held()
        let h = hatch.escapeHatch(at: 16)
        #expect(h.first == .line(Words.hatch) && before(.pointer(hidden: false), .lift, in: h))
        #expect(hatch.status == .takenBack && !hatch.pending)
        #expect(!hatch.tick(at: 30).contains(.lock))                          // no more locks asked

        var esc = held(Policy.Settings(escTriple: true))
        var third: [Action] = []
        for t in [16.0, 16.4, 16.8] { third = esc.local(.escape, own: false, at: t) }
        #expect(third.first == .line(Words.escLifted) && third.contains(.lift))
        #expect(esc.status == .takenBack && !esc.pending)

        var quit = held()
        #expect(Array(quit.quit(at: 16).prefix(2)) == [.pointer(hidden: false), .lift])
        #expect(!quit.pending)

        // ⌃⌘Q at the Mac: the lock shows, the curtain lifts under it.
        var ctrlCmdQ = held()
        #expect(ctrlCmdQ.screenLock(.locked, at: 16).contains(.lift))
        #expect(!ctrlCmdQ.pending)
    }

    @Test("Pending its end, no gate lifts it: a peer that may not curtain, the Host's switch, a permission, a refused exclusion")
    func pendingEndHolds() {
        func held() -> Policy.State {
            var s = up()
            _ = s.sessionEnded(at: 10)
            _ = s.tick(at: 15)
            _ = s.lockCall(ok: false, at: 15.1)
            return s
        }
        var peer = held()
        _ = peer.sessionBegan(at: 16)
        #expect(!peer.set(enabled: false, hideCursor: false, peerAllowed: false, at: 16).contains(.lift))
        #expect(peer.status == .liftPending && peer.pointerHidden)
        #expect(peer.tick(at: 20.1).contains(.lock))                          // still asked again
        _ = peer.screenLock(.locked, at: 21)
        #expect(peer.phase == .off && peer.status == .notAllowed)            // lifted under the lock; the peer's gate stands

        var host = held()
        #expect(!host.configure(Policy.Settings(allowed: false), at: 16).contains(.lift))
        #expect(host.status == .liftPending)

        var permission = held()
        #expect(!permission.update(Policy.Environment(actsForReal: true, screenRecording: false), at: 16).contains(.lift))
        #expect(permission.tick(at: 20.1).contains(.lock))
        #expect(permission.screenLock(.locked, at: 21).contains(.lift))

        var exclusion = held()
        let woke = exclusion.wake([1, 2], at: 16)
        #expect(woke.contains(.requestExclusion(token: exclusion.exclusionToken)))
        let refused = exclusion.exclusionResult(ok: false, token: exclusion.exclusionToken, at: 16.1)
        #expect(refused.first == .line(Words.unsupportedHolding) && !refused.contains(.lift))
        #expect(exclusion.phase == .up && exclusion.status == .liftPending)

        // In the grace too: a peer that may not curtain doesn't end it; it still ends in the lock.
        var grace = up()
        _ = grace.sessionEnded(at: 10)
        _ = grace.sessionBegan(at: 11)
        #expect(!grace.set(enabled: false, hideCursor: true, peerAllowed: false, at: 11).contains(.lift))
        #expect(grace.status == .liftPending)
        let over = grace.tick(at: 15)
        #expect(over.contains(.lock) && !over.contains(.lift))

        // The Viewer back with a key that may: up for it, the lock no longer asked.
        var back = held()
        _ = back.sessionBegan(at: 16)
        let on = back.set(enabled: true, hideCursor: true, peerAllowed: true, at: 16)
        #expect(!on.contains(.lift) && back.status == .active && !back.pending)
        #expect(!back.tick(at: 30).contains(.lock))
        // ...and its own switch off is its choice: down at once.
        #expect(back.set(enabled: false, hideCursor: true, peerAllowed: true, at: 31).contains(.lift))
    }

    @Test("The grace over with the lock reading unknown: a lock first, never a bare lift")
    func unknownReadingLocks() {
        var s = Policy.State(environment: Policy.Environment(actsForReal: true))
        _ = s.displaysChanged([1], at: 0)
        _ = s.sessionBegan(at: 0)
        _ = s.set(enabled: true, hideCursor: true, peerAllowed: true, at: 0)
        _ = s.exclusionResult(ok: true, token: s.exclusionToken, at: 0)
        #expect(s.phase == .up && s.mac == .unknown)
        _ = s.sessionEnded(at: 1)
        let over = s.tick(at: 6)
        #expect(Array(over.prefix(2)) == [.line(Words.lockingToLift), .lock])
        #expect(!over.contains(.lift))
        #expect(!s.tick(at: 10).contains(.lift))                              // not shown: dark still
        #expect(s.screenLock(.locked, at: 11).contains(.lift))
    }

    @Test("Without Lock on Lift, or with the Mac locked already: the grace ends in a lift, no lock")
    func graceWithoutLock() {
        var s = up(Policy.Settings(lockOnLift: false))
        _ = s.sessionEnded(at: 10)
        let lifted = s.tick(at: 15)
        #expect(lifted.first == .line(Words.graceOver) && lifted.contains(.lift) && !lifted.contains(.lock))

        var l = up()
        _ = l.sessionEnded(at: 10)
        _ = l.screenLock(.locked, at: 12)
        let under = l.tick(at: 15)
        #expect(under.contains(.lift) && !under.contains(.lock))
    }

    @Test("The Viewer back within the grace: up as it was, no new raise")
    func viewerBack() {
        var s = up()
        _ = s.sessionEnded(at: 10)
        _ = s.sessionBegan(at: 12)
        let back = s.set(enabled: true, hideCursor: true, peerAllowed: true, at: 12)
        #expect(!back.contains(.lift) && !back.contains(where: isPrepare))
        #expect(s.status == .active && !s.pending)
        #expect(s.tick(at: 30).isEmpty)
        #expect(s.epoch == 1)
    }

    @Test("The Viewer turns it off: down at once, the pointer first")
    func viewerOff() {
        var s = up()
        let off = s.set(enabled: false, hideCursor: true, peerAllowed: true, at: 3)
        #expect(off.first == .line(Words.lifted))
        #expect(before(.pointer(hidden: false), .lift, in: off))
        #expect(s.status == .off)
    }

    @Test("The Host's own input never counts as someone at the Mac")
    func ownEvents() {
        #expect(Policy.ownEvent(sourcePID: 321, ownPID: 321))
        #expect(!Policy.ownEvent(sourcePID: 0, ownPID: 321))
        var s = up()
        for kind in [Policy.Local.key, .click, .move, .escape] {
            #expect(s.local(kind, own: true, at: 1).isEmpty)
        }
        #expect(s.askedAt == nil && s.phase == .up)
    }

    @Test("A key or click here locks, once per 3 s; a lock that doesn't show switches the hint to ⌃⌘Q")
    func localKeyLocks() {
        var s = up()
        let key = s.local(.key, own: false, at: 20)
        #expect(Array(key.prefix(2)) == [.line(Words.locking), .lock])
        #expect(key.contains(.hint(.lock, seconds: 10)))
        #expect(s.phase == .up)
        #expect(!s.local(.click, own: false, at: 21).contains(.lock))
        let still = s.tick(at: 23)
        #expect(still.first == .line(Words.stillUnlocked))
        #expect(still.contains(.hint(.pass, seconds: 10)))
        #expect(!s.flags.contains(.locksOnLocalInput))
        #expect(!s.local(.key, own: false, at: 30).contains(.lock))          // keys ask no more
        // ⌃⌘Q: the lock shows, the pointer comes back for it, and keys may lock again.
        let locked = s.screenLock(.locked, at: 31)
        #expect(locked.contains(.pointer(hidden: false)))
        #expect(s.status == .locked && s.phase == .up)
        #expect(s.flags.contains(.locksOnLocalInput))
        #expect(s.local(.key, own: false, at: 32).isEmpty)                    // the lock screen has them

        var r = up()
        _ = r.local(.click, own: false, at: 5)
        let refused = r.lockCall(ok: false, at: 5.1)
        #expect(refused.first == .line(Words.couldNotLock) && refused.contains(.hint(.pass, seconds: 10)))
        #expect(r.phase == .up)
    }

    @Test("With keys not locking: a key only shows the hint")
    func keysDontLock() {
        var s = up(Policy.Settings(keysLock: false))
        let key = s.local(.key, own: false, at: 20)
        #expect(!key.contains(.lock))
        #expect(key == [.hint(.pass, seconds: 10)])
    }

    @Test("A pointer move only shows the hint, at most once a second")
    func moves() {
        var s = up()                                                          // the hint showed at 0
        #expect(s.local(.move, own: false, at: 0.5).isEmpty)
        #expect(s.local(.move, own: false, at: 1.0) == [.hint(.lock, seconds: 10)])
        #expect(s.local(.move, own: false, at: 1.5).isEmpty)
        #expect(s.local(.move, own: false, at: 2.0) == [.hint(.lock, seconds: 10)])
        #expect(s.askedAt == nil)
    }

    @Test("A local unlock takes the Mac back for the rest of the session")
    func localUnlock() {
        var s = up()
        _ = s.screenLock(.locked, at: 5)
        #expect(s.status == .locked && s.phase == .up && !s.pointerHidden)
        let unlocked = s.screenLock(.unlocked, at: 6)
        #expect(unlocked.first == .line(Words.takenBack) && unlocked.contains(.lift))
        #expect(s.status == .takenBack)
        #expect(!s.set(enabled: true, hideCursor: true, peerAllowed: true, at: 7).contains(where: isPrepare))
        _ = s.sessionEnded(at: 8)
        #expect(s.status == .off)
    }

    @Test("A remote unlock (Auto-Unlock) keeps it dark; input over 10 s before, or before the lock, doesn't")
    func remoteUnlock() {
        var s = up()
        _ = s.screenLock(.locked, at: 5)
        s.remoteInputAtLockScreen(at: 6)
        let unlocked = s.screenLock(.unlocked, at: 9)
        #expect(unlocked.first == .line(Words.remoteUnlock))
        #expect(!unlocked.contains(.lift))
        #expect(unlocked.contains(.pointer(hidden: true)))
        #expect(s.status == .active && s.phase == .up)

        var late = up()
        _ = late.screenLock(.locked, at: 5)
        late.remoteInputAtLockScreen(at: 6)
        #expect(late.screenLock(.unlocked, at: 16.5).contains(.lift))
        #expect(late.status == .takenBack)

        var early = up()
        early.remoteInputAtLockScreen(at: 4)                                  // unlocked then: not at the lock screen
        _ = early.screenLock(.locked, at: 5)
        #expect(early.screenLock(.unlocked, at: 6).contains(.lift))
    }

    @Test("Esc ×3 lifts only with its setting; otherwise Esc is a key")
    func escTriple() {
        var off = up()
        #expect(off.local(.escape, own: false, at: 20).contains(.lock))
        _ = off.local(.escape, own: false, at: 20.2)
        _ = off.local(.escape, own: false, at: 20.4)
        #expect(off.phase == .up && !off.takenBack)

        var on = up(Policy.Settings(escTriple: true))
        #expect(on.local(.escape, own: false, at: 20) == [.hint(.lock, seconds: 10)])
        #expect(!on.local(.escape, own: false, at: 20.5).contains(.lift))
        let third = on.local(.escape, own: false, at: 21.4)
        #expect(third.first == .line(Words.escLifted))
        #expect(before(.pointer(hidden: false), .lift, in: third))
        #expect(on.status == .takenBack)

        var slow = up(Policy.Settings(escTriple: true))
        for t in [20.0, 21.0, 22.0] { _ = slow.local(.escape, own: false, at: t) }
        #expect(slow.phase == .up)
    }

    @Test("The ⌃⌥⌘⎋ hotkey lifts at once")
    func hatch() {
        var s = up()
        let hatch = s.escapeHatch(at: 4)
        #expect(hatch.first == .line(Words.hatch) && hatch.contains(.lift))
        #expect(s.status == .takenBack)
    }

    @Test("Quit lifts synchronously, the pointer first, and nothing after")
    func quit() {
        var s = up()
        let quit = s.quit(at: 3)
        #expect(quit == [.pointer(hidden: false), .lift, .line(Words.quitting),
                         .state(Policy.Report(active: false, status: .off, flags: [.locksOnLocalInput, .locksOnLift],
                                              epoch: 1, screens: 0))])
        #expect(s.set(enabled: true, hideCursor: true, peerAllowed: true, at: 4).isEmpty)
        #expect(s.tick(at: 5).isEmpty)
        #expect(s.sessionEnded(at: 5).isEmpty)
        #expect(s.displaysChanged([1, 2, 3], at: 5).isEmpty)
        #expect(s.screenLock(.locked, at: 6).isEmpty)
        #expect(s.quit(at: 7).isEmpty)
    }

    @Test("A display change shows the new windows before the old ones go")
    func resync() {
        var s = up()
        let change = s.displaysChanged([2, 3], at: 5)
        #expect(change.first == .prepare([3]))
        #expect(change.contains(.requestExclusion(token: 2)))
        #expect(!change.contains(where: isDrop))
        #expect(s.covered == [1, 2, 3])
        #expect(s.report.active)
        #expect(s.exclusionResult(ok: true, token: 1, at: 5).isEmpty)        // the older request's answer
        let confirmed = s.exclusionResult(ok: true, token: 2, at: 5.1)
        #expect(before(.show, .drop([1]), in: confirmed))
        #expect(confirmed.contains(.renewPointer))
        #expect(s.covered == [2, 3] && s.report.screens == 2)
        #expect(s.epoch == 1)                                                // not a new raise

        let removed = s.displaysChanged([3], at: 6)
        #expect(removed.first == .drop([2]))
        let woke = s.wake([3], at: 7)
        #expect(woke.contains(.requestExclusion(token: 3)) && woke.contains(.renewPointer))
        #expect(!woke.contains(where: isPrepare))

        let none = s.displaysChanged([], at: 8)
        #expect(none.contains(.lift))
        #expect(s.phase == .off)
    }

    @Test("Gates: the Host's switch, Screen Recording, the peer, a debugger; flags for a dry run")
    func gates() {
        func asked(_ s: inout Policy.State, peer: Bool = true) -> [Action] {
            s.set(enabled: true, hideCursor: true, peerAllowed: peer, at: 1)
        }
        var host = ready(Policy.Settings(allowed: false))
        #expect(!asked(&host).contains(where: isPrepare))
        #expect(host.status == .disabledOnHost)

        var permission = ready(environment: Policy.Environment(actsForReal: true, screenRecording: false))
        #expect(!asked(&permission).contains(where: isPrepare))
        #expect(permission.status == .noPermission)

        var peer = ready()
        #expect(!asked(&peer, peer: false).contains(where: isPrepare))
        #expect(peer.status == .notAllowed)

        var debugger = ready(environment: Policy.Environment(actsForReal: true, refusedUnderDebugger: true))
        #expect(!asked(&debugger).contains(where: isPrepare))
        #expect(debugger.status == .disabledOnHost)

        let dry = up(environment: Policy.Environment(actsForReal: false, keysObservable: false, recoveredByWatchdog: true))
        #expect(dry.flags.isSuperset(of: [.dryRun, .localKeysUnobserved, .recoveredByWatchdog]))
        #expect(dry.report.active)

        // The Host's switch turned off while up: down.
        var configured = up()
        #expect(configured.configure(Policy.Settings(allowed: false), at: 2).contains(.lift))
        #expect(configured.status == .disabledOnHost)
    }

    @Test("The pointer: hidden only with the Viewer's choice and the calls; virtual display status")
    func pointerAndStatus() {
        let shown = up(hideCursor: false)
        #expect(!shown.pointerHidden && !shown.flags.contains(.cursorHidden))
        let noCalls = up(environment: Policy.Environment(actsForReal: true, cursorHideAvailable: false))
        #expect(!noCalls.pointerHidden && noCalls.flags.contains(.cursorHideUnavailable))

        var virtual = up()
        _ = virtual.displaysChanged([1, 2, 7], virtualDisplay: 7, at: 3)
        _ = virtual.exclusionResult(ok: true, token: virtual.exclusionToken, at: 3)
        #expect(virtual.status == .virtualDisplay)
    }

    @Test("The watchdog's decisions: 10 s while armed; reopen at most once in 600 s, only an .app")
    func watchdogDecisions() {
        #expect(!Policy.watchdogFires(lastBeat: 100, now: 109.9, armed: true))
        #expect(Policy.watchdogFires(lastBeat: 100, now: 110, armed: true))
        #expect(!Policy.watchdogFires(lastBeat: 100, now: 500, armed: false))
        #expect(Policy.reopens(lastReopen: nil, now: 1000))
        #expect(!Policy.reopens(lastReopen: 1000, now: 1599))
        #expect(Policy.reopens(lastReopen: 1000, now: 1600))
        #expect(Policy.reopens(lastReopen: 1000, now: 900))                    // the clock went back
        #expect(Policy.followsWatchdog(record: 1000, now: 1030))
        #expect(!Policy.followsWatchdog(record: 1000, now: 1061))
        #expect(!Policy.followsWatchdog(record: nil, now: 1000))
        #expect(Policy.reopenCommand(bundlePath: "/Applications/Darko Host.app") == ["/usr/bin/open", "-n", "-g", "/Applications/Darko Host.app"])
        #expect(Policy.reopenCommand(bundlePath: "/usr/local/bin/darko-host") == nil)
    }
}
