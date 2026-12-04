import DarkoCore
import DuoDerived
import Foundation
import Testing

@Suite("Unlock rate limiter (Host)")
struct UnlockRateLimiterTests {
    final class Clock: @unchecked Sendable {
        var now: TimeInterval = 1_000
    }

    let clock = Clock()
    let defaults = freshDefaults("ratelimit")
    let keyA = "aa" + String(repeating: "0", count: 62)
    let keyB = "bb" + String(repeating: "0", count: 62)
    let keyC = "cc" + String(repeating: "0", count: 62)

    func make() -> UnlockRateLimiter {
        let clock = clock
        return UnlockRateLimiter(defaults: defaults, clock: { clock.now })
    }

    @Test func constants() {
        #expect(UnlockRateLimiter.cooldownAfterWrong == 900 && UnlockRateLimiter.hardStopAfter == 2)
        #expect(UnlockRateLimiter.windowCap == 3 && UnlockRateLimiter.window == 600)
        #expect(UnlockRateLimiter.consecutiveWrongKey == "darko.unlock.consecutiveWrong")
    }

    @Test func oneTypedAttemptPerEpochPerKey() {
        let l = make()
        #expect(l.check(key: keyA, epoch: 1) == .allowed)
        #expect(l.check(key: keyA, epoch: 1) == .allowed) // checking uses nothing
        l.recordTyped(key: keyA, epoch: 1)
        #expect(l.check(key: keyA, epoch: 1) == .alreadyTriedThisEpoch)
        #expect(l.check(key: keyA.uppercased(), epoch: 1) == .alreadyTriedThisEpoch) // same key, other spelling
        #expect(l.check(key: keyB, epoch: 1) == .allowed)
        #expect(l.check(key: keyA, epoch: 2) == .allowed)
        // Something that typed nothing (not ready, not locked) never reaches recordTyped, so the lock may be tried.
        l.recordResult(.notReady, key: keyB)
        #expect(l.check(key: keyB, epoch: 1) == .allowed)
    }

    @Test func fifteenMinuteCooldownAfterAWrongPassword() {
        let l = make()
        l.recordTyped(key: keyA, epoch: 1)
        l.recordResult(.wrongPassword, key: keyA)
        #expect(l.check(key: keyA, epoch: 2) == .coolingDown(retryAfter: 900))
        #expect(l.check(key: keyA, epoch: 2).retryAfterSec == 900)
        clock.now += 899.5
        #expect(l.check(key: keyA, epoch: 2).retryAfterSec == 1) // rounded up
        #expect(l.check(key: keyB, epoch: 2) == .allowed) // per key
        clock.now += 0.5
        #expect(l.check(key: keyA, epoch: 2) == .allowed)
        // An observed unlock doesn't lift the key's cooldown: its saved password is still wrong.
        l.recordTyped(key: keyA, epoch: 2)
        l.recordResult(.wrongPassword, key: keyA)
        l.observedUnlock()
        #expect(l.check(key: keyA, epoch: 3) == .coolingDown(retryAfter: 900))
    }

    @Test func twoWrongInARowStopEveryoneUntilAnUnlock() {
        let l = make()
        l.recordTyped(key: keyA, epoch: 1)
        l.recordResult(.wrongPassword, key: keyA)
        #expect(l.consecutiveWrong == 1)
        #expect(l.check(key: keyB, epoch: 2) == .allowed)
        l.recordTyped(key: keyB, epoch: 2)
        l.recordResult(.wrongPassword, key: keyB)
        #expect(l.consecutiveWrong == 2)
        #expect(l.check(key: keyC, epoch: 3) == .stoppedUntilUnlocked)
        clock.now += 86_400
        #expect(l.check(key: keyC, epoch: 4) == .stoppedUntilUnlocked) // time alone doesn't clear it
        #expect(l.check(key: keyC, epoch: 4).retryAfterSec == 0)
        // Persisted: a relaunched Host still refuses.
        let relaunched = make()
        #expect(relaunched.check(key: keyC, epoch: 4) == .stoppedUntilUnlocked)
        #expect(defaults.integer(forKey: UnlockRateLimiter.consecutiveWrongKey) == 2)
        // Unlocked some other way: cleared.
        relaunched.observedUnlock()
        #expect(relaunched.check(key: keyC, epoch: 4) == .allowed)
        #expect(l.consecutiveWrong == 0)
    }

    @Test func aSuccessfulUnlockEndsTheRun() {
        let l = make()
        l.recordTyped(key: keyA, epoch: 1)
        l.recordResult(.wrongPassword, key: keyA)
        l.recordTyped(key: keyB, epoch: 2)
        l.recordResult(.unlocked, key: keyB)
        #expect(l.consecutiveWrong == 0)
        for code in UnlockResultCode.allCases where code != .wrongPassword && code != .unlocked {
            l.recordResult(code, key: keyC)
        }
        #expect(l.consecutiveWrong == 0 && l.check(key: keyC, epoch: 9) == .allowed)
    }

    @Test func atMostThreeTypedAttemptsInTenMinutes() {
        let l = make()
        l.recordTyped(key: keyA, epoch: 1)
        clock.now += 60
        l.recordTyped(key: keyB, epoch: 1)
        clock.now += 60
        l.recordTyped(key: keyC, epoch: 1)
        #expect(l.check(key: keyA, epoch: 2) == .capReached(retryAfter: 480))
        clock.now += 479
        #expect(l.check(key: keyA, epoch: 2).retryAfterSec == 1)
        clock.now += 1 // the first attempt is 10 minutes old
        #expect(l.check(key: keyA, epoch: 2) == .allowed)
    }

    /// The worst case the blueprint promises: at most 2 wrong passwords between real unlocks, whatever the Viewers do.
    @Test func neverMoreThanTwoWrongBetweenUnlocks() {
        let l = make()
        var wrong = 0
        let keys = (0 ..< 6).map { String(format: "%02x", $0) + String(repeating: "0", count: 62) }
        for epoch in UInt16(1) ... 200 {
            for key in keys where l.check(key: key, epoch: epoch) == .allowed {
                l.recordTyped(key: key, epoch: epoch)
                l.recordResult(.wrongPassword, key: key)
                wrong += 1
            }
            clock.now += 37
        }
        #expect(wrong == 2)
    }
}
