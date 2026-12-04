// Derived from Sill (github.com/Saffsanity/sill) Tests/checks/darken/main.swift at 16a7d44 (its checks of DarkenPolicy's rules 3, 4, 6–9 and 11–15 and the watchdog's decisions). Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display: Swift Testing; one Viewer session's `set` in place of counted sessions and scopes; the two-step raise (no show before the exclusion is confirmed, tokened answers, a refusal lifts as unsupported, one with no capture running yet waits for capture and is tried again once it starts); display changes that show the new windows before the old ones go, counting them only once shown; a remote Auto-Unlock that keeps the curtain dark; a lift's lock refused or not shown that keeps it dark and is asked again (Sill lifted anyway), and no gate or peer that may not curtain lifting it while its end is pending; Esc ×3 only with its setting; the screens' choice (the stage out, the mirror master in, a mirror slave out); darko-display's wire numbers; the review's findings F1–F4 (a display resized under the same ID, an unlock's attribution, the lock before a quit's and a refusal's lift).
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
private func isRequest(_ a: Action) -> Bool { if case .requestExclusion = a { true } else { false } }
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

/// The curtain asked for at 0 while no capture runs yet (the Viewer's window still to be picked): the exclusion
/// refused for that alone, so it waits for capture.
private func waitingForCapture(_ settings: Policy.Settings = Policy.Settings()) -> Policy.State {
    var s = ready(settings)
    _ = s.set(enabled: true, hideCursor: true, peerAllowed: true, at: 0)
    _ = s.exclusionResult(ok: false, token: s.exclusionToken, captureRunning: false, at: 0.1)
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

    @Test("Asked before capture runs: never shown nor active, then raised once capture starts")
    func raisedOnceCaptureStarts() {
        var s = ready()
        let ask = s.set(enabled: true, hideCursor: true, peerAllowed: true, at: 0)
        #expect(ask == [.prepare([1, 2]), .requestExclusion(token: 1)])
        let refused = s.exclusionResult(ok: false, token: 1, captureRunning: false, at: 0.1)
        #expect(refused.first == .line(Words.awaitingCapture))
        #expect(!refused.contains(.show) && refused.contains(.lift))
        #expect(s.phase == .off && s.awaitingCapture && !s.unsupported)
        #expect(!s.report.active && s.status == .off && s.report.screens == 0)
        #expect(!s.pending && !s.pointerHidden)
        // Nothing raises it meanwhile: a display change, a target with nothing captured, a late answer.
        #expect(!s.displaysChanged([1, 2], at: 1).contains(where: isPrepare))
        #expect(!s.captureChanged([1, 2], capturing: false, moved: true, at: 1.5).contains(where: isPrepare))
        #expect(s.exclusionResult(ok: true, token: 1, at: 1.6).isEmpty)
        #expect(s.awaitingCapture && s.phase == .off)
        // The window picked, capture runs: prepared, excluded, and shown only once confirmed.
        let started = s.captureChanged([1, 2], capturing: true, moved: true, at: 2)
        #expect(started.first == .line(Words.captureStarted))
        #expect(before(.prepare([1, 2]), .requestExclusion(token: 2), in: started))
        #expect(!started.contains(.show))
        #expect(!s.awaitingCapture && s.phase == .preparing && !s.report.active)
        let shown = s.exclusionResult(ok: true, token: 2, captureRunning: true, at: 2.1)
        #expect(shown.first == .show)
        #expect(before(.show, .pointer(hidden: true), in: shown))
        #expect(s.phase == .up && s.status == .active && s.report.active && s.report.screens == 2 && s.epoch == 1)
        // Up, the next target change only re-applies the exclusion (no new raise).
        let moved = s.captureChanged([1, 2], capturing: true, moved: true, at: 3)
        #expect(moved.contains(.requestExclusion(token: 3)) && !moved.contains(where: isPrepare))
        #expect(!moved.contains(.line(Words.captureStarted)) && s.phase == .up)

        // Still no capture at the retry (a capture stopped again): it waits again, one try per capture change.
        var again = waitingForCapture()
        _ = again.captureChanged([1, 2], capturing: true, moved: true, at: 2)
        _ = again.exclusionResult(ok: false, token: again.exclusionToken, captureRunning: false, at: 2.1)
        #expect(again.awaitingCapture && again.phase == .off && again.status == .off)
        #expect(!again.captureChanged([1, 2], capturing: true, moved: false, at: 2.2).contains(.show))
        _ = again.exclusionResult(ok: true, token: again.exclusionToken, at: 2.3)
        #expect(again.phase == .up && again.status == .active)

        // Up when capture stops: the re-applied exclusion has nothing to confirm against, so down until it runs again.
        var stopped = up()
        _ = stopped.wake([1, 2], at: 5)
        let down = stopped.exclusionResult(ok: false, token: stopped.exclusionToken, captureRunning: false, at: 5.1)
        #expect(down.first == .line(Words.awaitingCapture) && down.contains(.lift))
        #expect(stopped.phase == .off && stopped.awaitingCapture && stopped.status == .off)
        #expect(stopped.captureChanged([1, 2], capturing: true, moved: true, at: 6).contains(where: isPrepare))
        _ = stopped.exclusionResult(ok: true, token: stopped.exclusionToken, at: 6.1)
        #expect(stopped.status == .active && stopped.epoch == 2)
    }

    @Test("Waiting for capture: off, a closed gate, the session's end, a take-back or quitting cancel it")
    func captureWaitCancelled() {
        let starts = { (s: inout Policy.State) -> [Action] in s.captureChanged([1, 2], capturing: true, moved: true, at: 9) }

        var off = waitingForCapture()
        let o = off.set(enabled: false, hideCursor: true, peerAllowed: true, at: 1)
        #expect(!o.contains(where: isPrepare) && !off.awaitingCapture)
        #expect(!starts(&off).contains(where: isPrepare))
        #expect(off.phase == .off && off.status == .off && !off.report.active)

        var ended = waitingForCapture()
        _ = ended.sessionEnded(at: 1)
        #expect(!ended.awaitingCapture && ended.status == .off && !ended.pending)
        #expect(!starts(&ended).contains(where: isPrepare))
        _ = ended.sessionBegan(at: 10)                                       // a new session, nothing asked yet
        #expect(!ended.captureChanged([1, 2], capturing: true, moved: true, at: 11).contains(where: isPrepare))

        var host = waitingForCapture()
        _ = host.configure(Policy.Settings(allowed: false), at: 1)
        #expect(!host.awaitingCapture && host.status == .disabledOnHost)
        #expect(!starts(&host).contains(where: isPrepare))

        var permission = waitingForCapture()
        _ = permission.update(Policy.Environment(actsForReal: true, screenRecording: false), at: 1)
        #expect(!permission.awaitingCapture && permission.status == .noPermission)
        #expect(!starts(&permission).contains(where: isPrepare))

        var peer = waitingForCapture()
        _ = peer.set(enabled: true, hideCursor: true, peerAllowed: false, at: 1)
        #expect(!peer.awaitingCapture && peer.status == .notAllowed)
        #expect(!starts(&peer).contains(where: isPrepare))

        var hatch = waitingForCapture()
        #expect(hatch.escapeHatch(at: 1).first == .line(Words.hatch))
        #expect(!hatch.awaitingCapture && hatch.status == .takenBack)
        #expect(!starts(&hatch).contains(where: isPrepare))

        // Unlocked here by someone at the Mac (not the Viewer's Auto-Unlock): taken back, as if it were up.
        var unlocked = waitingForCapture()
        _ = unlocked.screenLock(.locked, at: 1)
        #expect(unlocked.screenLock(.unlocked, at: 2).first == .line(Words.takenBack))
        #expect(!unlocked.awaitingCapture && unlocked.status == .takenBack)
        #expect(!starts(&unlocked).contains(where: isPrepare))
        var remote = waitingForCapture()
        _ = remote.screenLock(.locked, at: 1)
        remote.remoteInputAtLockScreen(at: 1.5)
        #expect(remote.screenLock(.unlocked, at: 2).first == .line(Words.remoteUnlock))
        #expect(remote.awaitingCapture && starts(&remote).contains(where: isPrepare))

        var quit = waitingForCapture()
        _ = quit.quit(at: 1)
        #expect(!quit.awaitingCapture && starts(&quit).isEmpty)

        // The Viewer asking again tries at once (and, still without a capture, waits again).
        var asked = waitingForCapture()
        let again = asked.set(enabled: true, hideCursor: true, peerAllowed: true, at: 1)
        #expect(again.contains(where: isPrepare) && again.contains(.requestExclusion(token: 2)) && !asked.awaitingCapture)
        _ = asked.exclusionResult(ok: false, token: 2, captureRunning: false, at: 1.1)
        #expect(asked.awaitingCapture && asked.status == .off)
    }

    @Test("Refused while capture runs (the system picker's filter): unsupported, never tried again by itself")
    func refusedWhileCapturing() {
        var s = ready()
        _ = s.set(enabled: true, hideCursor: true, peerAllowed: true, at: 0)
        let refused = s.exclusionResult(ok: false, token: 1, captureRunning: true, at: 0.1)
        #expect(refused.first == .line(Words.unsupported) && refused.contains(.lift))
        #expect(s.status == .unsupported && !s.awaitingCapture && s.phase == .off)
        var t = 1.0
        for moved in [true, false, true, true, false] {
            let out = s.captureChanged([1, 2], capturing: true, moved: moved, at: t)
                + s.displaysChanged([1, 2], at: t + 0.1) + s.wake([1, 2], at: t + 0.2)
            #expect(!out.contains(where: isPrepare) && !out.contains(where: isRequest) && !out.contains(.show))
            t += 1
        }
        #expect(s.status == .unsupported && s.phase == .off && s.exclusionToken == 1)

        // The retry after a wait for capture, refused with capture running: unsupported too, no loop.
        var w = waitingForCapture()
        _ = w.captureChanged([1, 2], capturing: true, moved: true, at: 2)
        let token = w.exclusionToken
        #expect(w.exclusionResult(ok: false, token: token, captureRunning: true, at: 2.1).first == .line(Words.unsupported))
        #expect(w.status == .unsupported && !w.awaitingCapture)
        for i in 0..<10 {
            #expect(!w.captureChanged([1, 2], capturing: true, moved: true, at: 3 + Double(i)).contains(where: isRequest))
        }
        #expect(w.exclusionToken == token && w.phase == .off)
    }

    @Test("A screen added while up: prepared at alpha 0, neither counted nor the virtual display's status until shown")
    func addedScreenUnshown() {
        var s = up()
        let change = s.displaysChanged([1, 2, 7], virtualDisplay: 7, at: 3)
        #expect(change.first == .prepare([7]) && !change.contains(.show))
        #expect(s.unshown == [7] && s.covered == [1, 2, 7])
        #expect(s.status == .active && s.report.screens == 2)                // not .virtualDisplay yet
        let confirmed = s.exclusionResult(ok: true, token: s.exclusionToken, at: 3.1)
        #expect(confirmed.first == .show)
        #expect(s.unshown.isEmpty && s.status == .virtualDisplay && s.report.screens == 3)
        #expect(confirmed.last == .state(s.report))

        // Removed again before its exclusion is confirmed: dropped at once (it never showed), out of the count.
        var gone = up()
        _ = gone.displaysChanged([1, 2, 7], virtualDisplay: 7, at: 3)
        #expect(gone.displaysChanged([1, 2], at: 3.05).first == .drop([7]))
        #expect(gone.covered == [1, 2] && gone.unshown.isEmpty && gone.report.screens == 2)
        let late = gone.exclusionResult(ok: true, token: gone.exclusionToken, at: 3.1)
        #expect(late.first == .show && !late.contains(where: isDrop))
        #expect(gone.status == .active && gone.report.screens == 2)

        // Refused: everything lifts, nothing is left unshown (without "Lock This Mac When the Curtain Lifts": at once;
        // with it, once the lock shows).
        var refused = up(Policy.Settings(lockOnLift: false))
        _ = refused.displaysChanged([1, 2, 7], at: 3)
        #expect(refused.exclusionResult(ok: false, token: refused.exclusionToken, at: 3.1).contains(.lift))
        #expect(refused.unshown.isEmpty && refused.covered.isEmpty && refused.status == .unsupported)
        var locking = up()
        _ = locking.displaysChanged([1, 2, 7], at: 3)
        let asked = locking.exclusionResult(ok: false, token: locking.exclusionToken, at: 3.1)
        #expect(asked.contains(.lock) && !asked.contains(.lift))
        #expect(locking.screenLock(.locked, at: 3.5).contains(.lift))
        #expect(locking.unshown.isEmpty && locking.covered.isEmpty && locking.status == .unsupported)

        // While the session's end is pending (no Viewer to see black), a refusal covers the new screen all the same.
        var ending = up()
        _ = ending.sessionEnded(at: 10)
        _ = ending.displaysChanged([2, 3], at: 11)
        let held = ending.exclusionResult(ok: false, token: ending.exclusionToken, captureRunning: false, at: 11.1)
        #expect(held.first == .line(Words.unsupportedHolding))
        #expect(before(.show, .drop([1]), in: held) && !held.contains(.lift))
        #expect(ending.phase == .up && ending.status == .liftPending && !ending.awaitingCapture)
        #expect(ending.unshown.isEmpty && ending.covered == [2, 3] && ending.report.screens == 2)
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

    @Test("No screen to cover as the session ends (a KVM switched away, a lid): the grace, then the lock all the same")
    func noScreensAtSessionEnd() {
        var s = up()
        let gone = s.displaysChanged([], at: 5)
        #expect(gone.contains(.lift) && s.phase == .off && s.wanted)
        let ended = s.sessionEnded(at: 10)
        #expect(ended.first == .line(Words.sessionEndedNoScreens))
        #expect(s.waitingSince == 10 && s.sessionEnding && s.pending && s.wanted)
        #expect(!s.tick(at: 14.9).contains(.lock))
        let grace = s.tick(at: 15)
        #expect(Array(grace.prefix(2)) == [.line(Words.lockingToLift), .lock], "Lock on Lift: this Mac locks")
        #expect(s.lockingSince == 15 && s.pending)
        let shown = s.screenLock(.locked, at: 16)
        #expect(shown.first == .line(Words.lockedThenLifted))
        #expect(s.phase == .off && !s.pending && !s.wanted && !s.sessionEnding)

        // The screens back before the lock shows: covered at once, lifted only under the lock screen.
        var back = up()
        _ = back.displaysChanged([], at: 5)
        _ = back.sessionEnded(at: 10)
        _ = back.tick(at: 15)
        let returned = back.displaysChanged([1, 2], at: 16)
        #expect(returned.first == .prepare([1, 2]) && returned.contains(where: isRequest))
        _ = back.exclusionResult(ok: true, token: back.exclusionToken, at: 16.1)
        #expect(back.phase == .up && back.status == .liftPending)
        let locked = back.screenLock(.locked, at: 17)
        #expect(locked.first == .line(Words.lockedThenLifted) && before(.pointer(hidden: false), .lift, in: locked))
        #expect(back.phase == .off && !back.pending)

        // A lock refused there is asked again, as with the curtain up.
        var refused = up()
        _ = refused.displaysChanged([], at: 5)
        _ = refused.sessionEnded(at: 10)
        _ = refused.tick(at: 15)
        _ = refused.lockCall(ok: false, at: 15.1)
        #expect(refused.liftLockRetryAt == 20.1 && refused.sessionEnding)
        #expect(refused.tick(at: 20.1).contains(.lock))
    }

    @Test("No screen at the session's end: nothing kept without an ask; no lock without Lock on Lift; a local unlock takes it back")
    func noScreensAtSessionEndOtherwise() {
        var unasked = ready(screens: [])
        #expect(unasked.sessionEnded(at: 10).allSatisfy { if case .line = $0 { false } else { true } })
        #expect(!unasked.pending && !unasked.wanted)

        var noLock = up(Policy.Settings(lockOnLift: false))
        _ = noLock.displaysChanged([], at: 5)
        _ = noLock.sessionEnded(at: 10)
        let over = noLock.tick(at: 15)
        #expect(over.contains(.line(Words.graceOver)) && !over.contains(.lock))
        #expect(!noLock.pending && !noLock.wanted)

        var takenBack = up()
        _ = takenBack.displaysChanged([], at: 5)
        _ = takenBack.screenLock(.locked, at: 6)
        _ = takenBack.sessionEnded(at: 10)
        #expect(takenBack.sessionEnding)
        let unlocked = takenBack.screenLock(.unlocked, at: 12)          // someone at the Mac
        #expect(unlocked.contains(.line(Words.takenBack)) && !takenBack.sessionEnding)
        #expect(!takenBack.tick(at: 15).contains(.lock) && takenBack.status == .takenBack)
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

        // Quitting: this Mac locked first (synchronously, by the glue), then the lift.
        var quit = held()
        let q = quit.quit(at: 16)
        #expect(Array(q.prefix(2)) == [.line(Words.lockingToQuit), .lock])
        #expect(before(.lock, .lift, in: q) && before(.pointer(hidden: false), .lift, in: q))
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

    @Test("Quit locks first (Lock on Lift), then lifts synchronously, the pointer first, and nothing after")
    func quit() {
        var s = up()
        let quit = s.quit(at: 3)
        #expect(quit == [.line(Words.lockingToQuit), .lock, .pointer(hidden: false), .lift, .line(Words.quitting),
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

// MARK: - The review's findings (F1–F4)

private let small = Policy.Bounds(width: 1280, height: 800)
private let large = Policy.Bounds(width: 1728, height: 1117)

/// Unlocked, a session connected, the curtain up over `bounds`' screens (their bounds known), its exclusion confirmed.
private func upCovering(_ bounds: [UInt32: Policy.Bounds], virtual: UInt32? = nil,
                        _ settings: Policy.Settings = Policy.Settings()) -> Policy.State {
    var s = Policy.State(settings: settings, environment: Policy.Environment(actsForReal: true))
    _ = s.screenLock(.unlocked, at: 0)
    _ = s.displaysChanged(bounds.keys.sorted(), bounds: bounds, virtualDisplay: virtual, at: 0)
    _ = s.sessionBegan(at: 0)
    _ = s.set(enabled: true, hideCursor: true, peerAllowed: true, at: 0)
    _ = s.exclusionResult(ok: true, token: s.exclusionToken, at: 0)
    return s
}

@Suite("Curtain: the review's findings (F1–F4)")
struct CurtainReviewFindingsTests {
    @Test("Bounds: each screen's, from the displays the glue lists")
    func boundsOfScreens() {
        let displays = [Policy.Display(id: 1, x: 0, y: 0, width: 1512, height: 982),
                        Policy.Display(id: 7, x: 1512, y: -100, width: 1280, height: 800),
                        Policy.Display(id: 9, mirrors: 1, width: 1512, height: 982)]
        let screens = Policy.screens(displays, stage: nil)
        #expect(screens == [1, 7])
        #expect(Policy.bounds(displays, of: screens) == [1: Policy.Bounds(width: 1512, height: 982),
                                                         7: Policy.Bounds(x: 1512, y: -100, width: 1280, height: 800)])
    }

    /// Glass Act's virtual display 7 (the panels mirror it), resized in place by a Fit or Scale switch: same ID, new
    /// bounds. WindowCurtain re-frames its windows only in `prepare`, so the resize must lead to one.
    @Test("F1: a covered display resized under the same ID is re-framed and its exclusion confirmed again")
    func sameIDResize() {
        var s = upCovering([7: small], virtual: 7)
        #expect(s.phase == .up && s.status == .virtualDisplay && s.report.screens == 1)
        let resized = s.displaysChanged([7], bounds: [7: large], virtualDisplay: 7, at: 10)
        #expect(resized.contains(.prepare([7])), "didChangeScreenParameters, same IDs → \(resized)")
        #expect(resized.contains(.requestExclusion(token: s.exclusionToken)) && s.awaitingExclusion)
        #expect(!resized.contains(.lift) && !resized.contains(where: isDrop))
        // Still black (never back to alpha 0), but not counted, nor the virtual display's status, until confirmed.
        #expect(s.phase == .up && s.report.active)
        #expect(s.status == .active && s.report.screens == 0 && s.unshown == [7])
        let confirmed = s.exclusionResult(ok: true, token: s.exclusionToken, at: 10.1)
        #expect(confirmed.first == .show)
        #expect(s.status == .virtualDisplay && s.report.screens == 1 && s.unshown.isEmpty && s.epoch == 1)

        // The same bounds again: nothing to re-frame, nothing to ask.
        let same = s.displaysChanged([7], bounds: [7: large], virtualDisplay: 7, at: 11)
        #expect(!same.contains(where: isPrepare) && !same.contains(where: isRequest))
        // The capture restart that follows a resize (HostCurtain.captureTargetChanged → captureChanged, or a wake)
        // with bounds the reconfiguration hadn't shown yet: re-framed then.
        let restarted = s.captureChanged([7], bounds: [7: small], virtualDisplay: 7, capturing: true, moved: true, at: 12)
        #expect(restarted.contains(.prepare([7])) && restarted.contains(where: isRequest))
        #expect(s.report.active, "and the Viewer is still told the curtain is up")
        let woke = s.wake([7], bounds: [7: large], virtualDisplay: 7, at: 13)
        #expect(woke.contains(.prepare([7])) && woke.contains(where: isRequest))
        _ = s.exclusionResult(ok: true, token: s.exclusionToken, at: 13.1)
        #expect(s.status == .virtualDisplay && s.report.screens == 1)
        // Moved, not resized (another arrangement): the frame changes too.
        let moved = s.displaysChanged([7], bounds: [7: Policy.Bounds(x: 200, y: 0, width: 1728, height: 1117)],
                                      virtualDisplay: 7, at: 14)
        #expect(moved.contains(.prepare([7])))
    }

    @Test("F1: bounds kept while down; a resize refused mid-session never bares an unlocked Mac")
    func resizeWhileDownAndRefused() {
        // Down: the bounds follow, nothing is done; once up, a later resize compares with them.
        var s = Policy.State(environment: Policy.Environment(actsForReal: true))
        _ = s.screenLock(.unlocked, at: 0)
        _ = s.displaysChanged([1], bounds: [1: small], at: 0)
        #expect(s.displaysChanged([1], bounds: [1: large], at: 1).filter { !isState($0) }.isEmpty)
        #expect(s.bounds == [1: large])
        _ = s.sessionBegan(at: 2)
        _ = s.set(enabled: true, hideCursor: true, peerAllowed: true, at: 2)
        _ = s.exclusionResult(ok: true, token: s.exclusionToken, at: 2)
        #expect(s.displaysChanged([1], bounds: [1: small], at: 3).contains(.prepare([1])))
        // The re-confirmation refused: dark until the lock shows, then down (unsupported).
        let refused = s.exclusionResult(ok: false, token: s.exclusionToken, at: 3.1)
        #expect(refused.contains(.lock) && !refused.contains(.lift) && s.phase == .up)
        // A screen that went is forgotten; one that comes back has nothing to compare with.
        var t = upCovering([1: small, 2: small])
        _ = t.displaysChanged([1], at: 1)
        #expect(t.bounds == [1: small])
        let back = t.displaysChanged([1, 2], bounds: [2: large], at: 2)
        #expect(back.contains(.prepare([2])) && !back.contains(.prepare([1])))
    }

    /// The session's end, then the Glass Act capture stop 1 s later (HostController.stopCaptureIfIdle →
    /// restoreDisplayMode): the display returns to its own, larger mode under the same ID, 4 s before the lock.
    @Test("F1b: the display restore during the 5 s grace is re-framed")
    func restoreDuringGrace() {
        var s = upCovering([1: small])
        _ = s.sessionEnded(at: 100)
        let restored = s.displaysChanged([1], bounds: [1: large], at: 101)
        #expect(restored.contains(.prepare([1])), "mode restored at +1 s → \(restored); status \(s.status)")
        #expect(restored.contains(where: isRequest) && !restored.contains(.lift))
        // Refused (no Viewer to see black): held up, shown and counted all the same; the grace still ends in the lock.
        let held = s.exclusionResult(ok: false, token: s.exclusionToken, captureRunning: false, at: 101.2)
        #expect(held.first == .line(Words.unsupportedHolding) && held.contains(.show) && !held.contains(.lift))
        #expect(s.phase == .up && s.status == .liftPending && s.report.screens == 1)
        #expect(!s.tick(at: 104.9).contains(.lock), "still unlocked at +4.9 s")
        #expect(s.tick(at: 105).contains(.lock))
        #expect(s.screenLock(.locked, at: 105.5).contains(.lift))
    }

    /// The Viewer types the password at the lock screen. Secure input withholds those keys from the Host's event
    /// tap; Glass Act's `onRemoteInputWhileLocked` (a key, typed text) and Auto-Unlock's typer tell the curtain.
    @Test("F2: an unlock typed from the Viewer keeps the curtain")
    func typedRemoteUnlock() {
        var s = upCovering([1: small])
        _ = s.screenLock(.locked, at: 100)
        s.remoteInputAtLockScreen(at: 125)                                    // onRemoteInputWhileLocked: a key
        let unlocked = s.screenLock(.unlocked, at: 130)
        #expect(unlocked.first == .line(Words.remoteUnlock) && !unlocked.contains(.lift))
        #expect(!s.takenBack && s.phase == .up && s.status == .active)
        let again = s.set(enabled: true, hideCursor: true, peerAllowed: true, at: 140)
        #expect(s.phase == .up && !again.contains(.lift), "the Viewer asks again → \(again), status \(s.status)")
        // Auto-Unlock's typer, as an Escape key at the lock screen counts too.
        var auto = upCovering([1: small])
        _ = auto.screenLock(.locked, at: 100)
        auto.remoteInputAtLockScreen(.escape, at: 101)
        #expect(!auto.screenLock(.unlocked, at: 102).contains(.lift))
    }

    /// The Viewer's pointer moved over the lock screen (an own event), then the owner unlocks with Touch ID: the
    /// owner's unlock, never the Viewer's.
    @Test("F2b: the owner's unlock while the Viewer's pointer moves takes the Mac back")
    func ownersUnlockDuringRemotePointer() {
        for kind in [Policy.Local.move, .click] {
            var s = upCovering([1: small])
            _ = s.screenLock(.locked, at: 100)
            s.remoteInputAtLockScreen(kind, at: 108)                          // the Viewer's pointer over the lock screen
            #expect(s.remoteInputAt == nil, "\(kind) never counts")
            let unlocked = s.screenLock(.unlocked, at: 115)
            #expect(unlocked.first == .line(Words.takenBack) && unlocked.contains(.lift), "\(kind)")
            #expect(s.takenBack && s.status == .takenBack)
        }
        // A key long before the unlock (stale): the owner's too.
        var stale = upCovering([1: small])
        _ = stale.screenLock(.locked, at: 100)
        stale.remoteInputAtLockScreen(at: 101)
        #expect(stale.screenLock(.unlocked, at: 111.5).contains(.lift))
    }

    @Test("F3: quitting the Host locks before it lifts (with Lock on Lift, dark, not locked)")
    func quitLocks() {
        var s = upCovering([1: small])
        let actions = s.quit(at: 50)
        #expect(actions.contains(.lock) && before(.lock, .lift, in: actions), "quit → \(actions)")

        var noSetting = upCovering([1: small], Policy.Settings(lockOnLift: false))
        let plain = noSetting.quit(at: 50)
        #expect(!plain.contains(.lock) && plain.contains(.lift))

        var locked = upCovering([1: small])
        _ = locked.screenLock(.locked, at: 10)
        #expect(!locked.quit(at: 50).contains(.lock), "the lock screen shows already")

        var preparing = ready()                                                // asked, its exclusion not answered yet
        _ = preparing.set(enabled: true, hideCursor: true, peerAllowed: true, at: 1)
        #expect(preparing.phase == .preparing && !preparing.quit(at: 2).contains(.lock), "nothing black yet")

        var off = ready()
        #expect(!off.quit(at: 2).contains(.lock))
    }

    /// Mid-session the capture moved (another display, a window, a restart): the rule re-asks the exclusion. A
    /// refusal keeps it dark until the lock shows, then lifts (unsupported): never an unlocked Mac bared.
    @Test("F4: a refused exclusion mid-session never bares an unlocked Mac")
    func refusedMidSession() {
        var s = upCovering([1: small])
        _ = s.wake([1], at: 60)
        let refused = s.exclusionResult(ok: false, token: s.exclusionToken, at: 60.2)
        #expect(refused.first == .line(Words.unsupportedLocking))
        #expect(refused.contains(.lock) && !refused.contains(.lift), "exclusion refused → \(refused)")
        #expect(s.phase == .up && s.status == .liftPending && s.lockingForRefusal && s.pending)
        // Refused or not shown: asked again, dark all along.
        #expect(!s.lockCall(ok: false, at: 60.3).contains(.lift))
        #expect(s.tick(at: 65.3).contains(.lock))
        // It shows: the lift under the lock screen, the Viewer's ask kept (unsupported: it may ask again).
        let locked = s.screenLock(.locked, at: 66)
        #expect(locked.first == .line(Words.lockedThenLifted) && locked.contains(.lift))
        #expect(s.phase == .off && s.status == .unsupported && s.wanted && !s.pending)
        // Unlocked from the Viewer (Auto-Unlock): nothing to take back; asked again, tried again.
        s.remoteInputAtLockScreen(at: 70)
        #expect(!s.screenLock(.unlocked, at: 71).contains(where: isPrepare))
        #expect(s.set(enabled: true, hideCursor: true, peerAllowed: true, at: 72).contains(where: isPrepare))

        // Without the setting: down at once, as before.
        var plain = upCovering([1: small], Policy.Settings(lockOnLift: false))
        _ = plain.wake([1], at: 60)
        let down = plain.exclusionResult(ok: false, token: plain.exclusionToken, at: 60.2)
        #expect(down.first == .line(Words.unsupported) && down.contains(.lift) && !down.contains(.lock))
        // Already locked: the lock screen covers it; down at once.
        var under = upCovering([1: small])
        _ = under.screenLock(.locked, at: 50)
        _ = under.wake([1], at: 60)
        let lifted = under.exclusionResult(ok: false, token: under.exclusionToken, at: 60.2)
        #expect(lifted.contains(.lift) && !lifted.contains(.lock))
    }

    @Test("F4: during the refusal's lock, a confirmation, the Viewer, the session's end and the hatch settle it")
    func refusalLockSettled() {
        func refusing() -> Policy.State {
            var s = upCovering([1: small])
            _ = s.wake([1], at: 60)
            _ = s.exclusionResult(ok: false, token: s.exclusionToken, at: 60.2)
            return s
        }
        // The capture moved on and leaves it out after all: no lock, no lift.
        var confirmed = refusing()
        _ = confirmed.captureChanged([1], capturing: true, moved: true, at: 61)
        let ok = confirmed.exclusionResult(ok: true, token: confirmed.exclusionToken, at: 61.1)
        #expect(ok.contains(.line(Words.exclusionRestored)) && !ok.contains(.lift))
        #expect(confirmed.status == .active && !confirmed.pending && !confirmed.unsupported)
        #expect(!confirmed.tick(at: 70).contains(.lock))

        // The Viewer asks again: the exclusion asked again at once, the lock no longer.
        var asked = refusing()
        let again = asked.set(enabled: true, hideCursor: true, peerAllowed: true, at: 61)
        #expect(again.contains(.requestExclusion(token: asked.exclusionToken)) && !again.contains(.lift))
        #expect(asked.status == .active && !asked.lockingForRefusal && !asked.tick(at: 70).contains(.lock))
        // ...and its own switch off is its choice: down at once.
        var off = refusing()
        #expect(off.set(enabled: false, hideCursor: true, peerAllowed: true, at: 61).contains(.lift))

        // The session ends meanwhile: its lock is the session's end's now; nothing of the session stays.
        var ended = refusing()
        _ = ended.sessionEnded(at: 61)
        #expect(!ended.lockingForRefusal && ended.phase == .up)
        _ = ended.screenLock(.locked, at: 62)
        #expect(ended.phase == .off && !ended.wanted && ended.status == .off)

        // Someone at the Mac: the hotkey lifts at once.
        var hatch = refusing()
        #expect(hatch.escapeHatch(at: 61).contains(.lift))
        #expect(hatch.status == .takenBack && !hatch.pending)
    }
}
