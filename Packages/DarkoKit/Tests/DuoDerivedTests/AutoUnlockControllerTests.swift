import DarkoCore
import DuoDerived
import Foundation
import LocalAuthentication
import Testing

/// A clock the test moves by hand.
@MainActor
final class ManualScheduler: AutoUnlockScheduling {
    @MainActor final class Item: AutoUnlockTimer {
        let at: TimeInterval
        let action: @MainActor () -> Void
        var cancelled = false
        init(at: TimeInterval, action: @escaping @MainActor () -> Void) {
            self.at = at
            self.action = action
        }
        func cancel() { cancelled = true }
    }

    private(set) var now: TimeInterval = 0
    private var items: [Item] = []

    func schedule(after seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> any AutoUnlockTimer {
        let item = Item(at: now + seconds, action: action)
        items.append(item)
        return item
    }

    /// Seconds until each pending timer fires.
    var pending: [TimeInterval] { items.filter { !$0.cancelled }.map { $0.at - now } }

    func advance(_ seconds: TimeInterval) {
        let target = now + seconds
        while let next = items.filter({ !$0.cancelled && $0.at <= target }).min(by: { $0.at < $1.at }) {
            now = next.at
            next.cancelled = true
            next.action()
        }
        now = target
    }
}

@Suite("Auto-Unlock session controller") @MainActor
struct AutoUnlockControllerTests {
    let defaults = freshDefaults("controller")
    let vault = FakeVault()
    let clock = ManualScheduler()
    let box = Box()

    /// What the controller did, in order.
    @MainActor final class Box {
        var sent: [DarkoUnlockRequest] = []
        var events: [String] = []
        var appUnlocked = true
        var appLockOn = true
    }

    init() {
        UnlockMethod.forced = .touchID // no LocalAuthentication reads in tests
    }

    func make(saved: Bool = true, settingOn: Bool = true, features: DarkoFeatures = .all,
              path: AutoUnlockRules.Path = .direct, observed: String? = hostFP.uppercased(),
              tofu: Bool = false) -> AutoUnlockController {
        if saved { vault.items[hostFP] = Data(word.utf8) }
        AutoUnlockRules.setOn(settingOn, fingerprint: hostFP, in: defaults)
        let box = box
        let c = AutoUnlockController(fingerprint: hostFP, vault: vault, defaults: defaults,
                                     context: { box.appUnlocked ? LAContext() : nil },
                                     appLockOn: { box.appLockOn }, scheduler: clock)
        c.send = { r in
            box.events.append("send")
            box.sent.append(r)
        }
        c.releaseHeldInput = { box.events.append("release") }
        c.sessionReady(features: features, path: path, observedFingerprint: observed, trustOnFirstUse: tofu)
        return c
    }

    func locked(_ epoch: UInt16, ready: Bool = false) -> DarkoLockState {
        DarkoLockState(epoch: epoch, state: ready ? .lockedReady : .locked, canUnlock: true)
    }

    func result(_ c: AutoUnlockController, _ code: UnlockResultCode, id: UInt16? = nil, epoch: UInt16? = nil) {
        let last = box.sent.last
        c.unlockResultArrived(DarkoUnlockResult(requestID: id ?? last?.requestID ?? 0,
                                                epoch: epoch ?? last?.epoch ?? 0, result: code))
    }

    // MARK: Sending

    @Test func lockedSendsOnceAfterReleasingHeldInput() {
        let c = make()
        #expect(box.sent.isEmpty)
        c.lockStateArrived(locked(5))
        #expect(box.events == ["release", "send"])
        #expect(box.sent.count == 1 && box.sent[0].epoch == 5 && box.sent[0].password == Array(word.utf8))
        #expect(c.inFlight && c.notice == nil)
        #expect(clock.pending == [AutoUnlockRules.typedWait])
        c.lockStateArrived(locked(5, ready: true)) // readiness changes: still one
        #expect(box.sent.count == 1)
        result(c, .typed)
        #expect(clock.pending == [AutoUnlockRules.unlockWait])
        c.lockStateArrived(DarkoLockState(epoch: 5, state: .unlocked, canUnlock: true))
        #expect(!c.inFlight && c.notice == nil && clock.pending.isEmpty)
        #expect(!AutoUnlockFailures.isStopped(hostFP, in: defaults))
        // A new lock gets its own request with a new id.
        c.lockStateArrived(locked(6))
        #expect(box.sent.count == 2 && box.sent[1].epoch == 6 && box.sent[1].requestID != box.sent[0].requestID)
    }

    @Test func unlockedResultFinishes() {
        let c = make()
        c.lockStateArrived(locked(1))
        result(c, .typed)
        result(c, .unlocked)
        #expect(!c.inFlight && c.notice == nil && clock.pending.isEmpty)
    }

    @Test func oneWrongPasswordStopsUntilSavedAgain() async {
        let c = make()
        c.lockStateArrived(locked(1))
        result(c, .typed)
        result(c, .wrongPassword)
        #expect(c.notice == AutoUnlockRules.stoppedNotice)
        #expect(AutoUnlockFailures.isStopped(hostFP, in: defaults) && !c.inFlight)
        #expect(!c.autoUnlockExpected)
        c.lockStateArrived(locked(2)) // the next lock: nothing typed
        #expect(box.sent.count == 1 && vault.reads == 1)
        #expect(c.notice == AutoUnlockRules.notice(.stopped, method: .touchID))
        // Saving the password again clears it, and the waiting lock is tried.
        let auth = MockAuthenticator()
        auth.succeedNext()
        let saved = await AutoUnlockSetting.turnOn(password: word, fingerprint: hostFP, hostName: "Studio",
                                                   appLockOn: true, authenticator: auth, vault: vault,
                                                   defaults: defaults)
        #expect(saved == .saved && !AutoUnlockFailures.isStopped(hostFP, in: defaults))
        c.appLockPassed()
        #expect(box.sent.count == 2 && box.sent[1].epoch == 2)
    }

    @Test(arguments: [UnlockResultCode.rateLimited, .unavailable, .notReady, .busy, .notLocked, .staleEpoch,
                      .invalidPassword])
    func otherResultsAreNotMisses(code: UnlockResultCode) {
        let c = make()
        c.lockStateArrived(locked(1))
        result(c, code)
        #expect(!c.inFlight && !AutoUnlockFailures.isStopped(hostFP, in: defaults))
        #expect(c.notice == AutoUnlockRules.notice(for: code))
        c.lockStateArrived(locked(2)) // the next lock is tried
        #expect(box.sent.count == 2)
    }

    @Test func noAnswerIsNotAMiss() {
        let c = make()
        c.lockStateArrived(locked(1))
        clock.advance(AutoUnlockRules.typedWait) // no "typed": wait for the outcome anyway
        #expect(c.inFlight && clock.pending == [AutoUnlockRules.unlockWait])
        clock.advance(AutoUnlockRules.unlockWait)
        #expect(!c.inFlight && c.notice == AutoUnlockRules.unconfirmedNotice)
        #expect(!AutoUnlockFailures.isStopped(hostFP, in: defaults))
        c.lockStateArrived(locked(1, ready: true)) // the same lock is not tried again
        #expect(box.sent.count == 1)
        c.lockStateArrived(locked(2))
        #expect(box.sent.count == 2)
    }

    @Test func answersToOtherRequestsAreIgnored() {
        let c = make()
        c.lockStateArrived(locked(3))
        let r = box.sent[0]
        c.unlockResultArrived(DarkoUnlockResult(requestID: r.requestID &+ 1, epoch: 3, result: .wrongPassword))
        c.unlockResultArrived(DarkoUnlockResult(requestID: r.requestID, epoch: 2, result: .wrongPassword))
        #expect(c.inFlight && !AutoUnlockFailures.isStopped(hostFP, in: defaults))
        result(c, .unlocked)
        #expect(!c.inFlight)
        result(c, .wrongPassword) // late, after it finished
        #expect(!AutoUnlockFailures.isStopped(hostFP, in: defaults))
    }

    // MARK: Not sending

    @Test func relayedPathSendsNothingAndReadsNothing() {
        let c = make(path: .relayed)
        c.lockStateArrived(locked(1))
        #expect(box.sent.isEmpty && vault.reads == 0)
        #expect(c.notice == AutoUnlockRules.notice(.relayPath, method: .touchID))
        #expect(!c.autoUnlockExpected)
    }

    @Test(arguments: [(otherFP as String?, false), (nil, false), (hostFP, true)])
    func pinMismatchSendsNothing(observed: String?, tofu: Bool) {
        let c = make(observed: observed, tofu: tofu)
        c.lockStateArrived(locked(1))
        #expect(box.sent.isEmpty && vault.reads == 0)
        #expect(c.notice == AutoUnlockRules.notice(.pinMismatch, method: .touchID))
    }

    @Test func appLockNotPassedWaitsThenSends() {
        box.appUnlocked = false
        let c = make()
        c.lockStateArrived(locked(1))
        #expect(box.sent.isEmpty && vault.reads == 0 && c.notice == nil && !c.autoUnlockExpected)
        box.appUnlocked = true
        c.appLockPassed()
        #expect(box.sent.count == 1)
    }

    @Test func appLockOffSaysSo() {
        box.appLockOn = false
        let c = make()
        c.lockStateArrived(locked(1))
        #expect(box.sent.isEmpty && c.notice == AutoUnlockRules.notice(.appLockOff, method: .touchID))
    }

    @Test func hostThatCannotUnlock() {
        let c = make(features: [.fidelity, .audio])
        c.lockStateArrived(locked(1))
        #expect(box.sent.isEmpty && c.notice == AutoUnlockRules.notice(.hostCannotUnlock, method: .touchID))
        let refused = make()
        refused.lockStateArrived(DarkoLockState(epoch: 1, state: .locked, canUnlock: false, reason: .noAccessibility))
        #expect(refused.notice == AutoUnlockRules.notice(.hostRefused(.noAccessibility), method: .touchID))
        #expect(box.sent.isEmpty)
    }

    @Test func silentHostIsReportedAfterThreeSeconds() {
        let c = make(features: [.fidelity, .audio])
        c.screenLockNoticeArrived(locked: true) // upstream's HOST_NOTICE; no LOCK_STATE follows
        clock.advance(2.5)
        #expect(c.notice == nil)
        clock.advance(0.5)
        #expect(c.notice == AutoUnlockRules.notice(.hostCannotUnlock, method: .touchID))
        // A darko Host answers in time: no notice.
        let d = make()
        d.screenLockNoticeArrived(locked: true)
        clock.advance(1)
        d.lockStateArrived(locked(1))
        clock.advance(5)
        #expect(d.notice == nil && box.sent.count == 1)
    }

    @Test func missingItemTurnsTheSwitchOff() {
        let c = make(saved: false)
        c.lockStateArrived(locked(1))
        #expect(box.sent.isEmpty && !AutoUnlockRules.isOn(hostFP, in: defaults))
        #expect(c.notice == AutoUnlockRules.notice(.noSavedPassword, method: .touchID))
    }

    @Test func unreadableOrUntypableItem() {
        vault.readFails = true
        let c = make()
        c.lockStateArrived(locked(1))
        #expect(box.sent.isEmpty && c.notice == AutoUnlockRules.notice(.unreadable, method: .touchID))
        vault.readFails = false
        vault.items[hostFP] = Data("line\nbreak".utf8)
        c.lockStateArrived(locked(2))
        #expect(box.sent.isEmpty && c.notice == AutoUnlockRules.invalidPasswordNotice)
    }

    @Test func settingOffIsQuiet() {
        let c = make(settingOn: false)
        c.lockStateArrived(locked(1))
        c.screenLockNoticeArrived(locked: true)
        clock.advance(10)
        #expect(box.sent.isEmpty && c.notice == nil && vault.reads == 0)
    }

    @Test func sessionEndForgetsEverything() {
        let c = make()
        c.lockStateArrived(locked(1))
        c.sessionEnded()
        #expect(!c.inFlight && c.lock == nil && clock.pending.isEmpty)
        clock.advance(30)
        #expect(c.notice == nil)
    }

    @Test func expectedOnlyWhenEverythingLinesUp() {
        #expect(make().autoUnlockExpected)
        #expect(!make(settingOn: false).autoUnlockExpected)
        #expect(!make(features: [.fidelity]).autoUnlockExpected)
        #expect(!make(observed: otherFP).autoUnlockExpected)
    }

    // MARK: The setting

    @Test func turningOnNeedsAppLockAndAFreshCheck() async {
        let auth = MockAuthenticator()
        var r = await AutoUnlockSetting.turnOn(password: word, fingerprint: hostFP, hostName: "Studio", appLockOn: false,
                                               authenticator: auth, vault: vault, defaults: defaults)
        #expect(r == .appLockOff && auth.reasons.isEmpty && vault.items.isEmpty)
        r = await AutoUnlockSetting.turnOn(password: "tab\there", fingerprint: hostFP, hostName: "Studio",
                                           appLockOn: true, authenticator: auth, vault: vault, defaults: defaults)
        #expect(r == .invalidPassword && auth.reasons.isEmpty)
        r = await AutoUnlockSetting.turnOn(password: "", fingerprint: hostFP, hostName: "Studio", appLockOn: true,
                                           authenticator: auth, vault: vault, defaults: defaults)
        #expect(r == .invalidPassword)
        auth.failNext(.userCancel)
        r = await AutoUnlockSetting.turnOn(password: word, fingerprint: hostFP, hostName: "Studio", appLockOn: true,
                                           authenticator: auth, vault: vault, defaults: defaults)
        #expect(r == .notAuthenticated && vault.items.isEmpty && !AutoUnlockRules.isOn(hostFP, in: defaults))
        auth.succeedNext()
        vault.saveFails = true
        r = await AutoUnlockSetting.turnOn(password: word, fingerprint: hostFP, hostName: "Studio", appLockOn: true,
                                           authenticator: auth, vault: vault, defaults: defaults)
        #expect(r == .keychainRefused && !AutoUnlockRules.isOn(hostFP, in: defaults))
        vault.saveFails = false
        AutoUnlockFailures.record(.wrongPassword, fingerprint: hostFP, in: defaults)
        auth.succeedNext()
        r = await AutoUnlockSetting.turnOn(password: word, fingerprint: hostFP.uppercased(), hostName: "Studio",
                                           appLockOn: true, authenticator: auth, vault: vault, defaults: defaults)
        #expect(r == .saved)
        #expect(vault.items[hostFP] == Data(word.utf8))
        #expect(AutoUnlockRules.isOn(hostFP, in: defaults) && !AutoUnlockFailures.isStopped(hostFP, in: defaults))
        #expect(auth.reasons.last == "Save the password for “Studio”")
        #expect(auth.contexts.last?.invalidated == true) // the check's context isn't kept
        // The password is never in UserDefaults.
        let stored = defaults.dictionaryRepresentation().values.map { "\($0)" }.joined()
        #expect(!stored.contains(word))
    }

    @Test func turningOffAndAppLockOffDelete() {
        vault.items = [hostFP: Data(word.utf8), otherFP: Data(word.utf8)]
        AutoUnlockRules.setOn(true, fingerprint: hostFP, in: defaults)
        AutoUnlockRules.setOn(true, fingerprint: otherFP, in: defaults)
        AutoUnlockFailures.record(.wrongPassword, fingerprint: otherFP, in: defaults)
        defaults.set(true, forKey: "darko.appLock.required")
        AutoUnlockSetting.turnOff(fingerprint: hostFP, vault: vault, defaults: defaults)
        #expect(vault.items[hostFP] == nil && vault.items[otherFP] != nil)
        #expect(!AutoUnlockRules.isOn(hostFP, in: defaults) && AutoUnlockRules.isOn(otherFP, in: defaults))
        AutoUnlockSetting.appLockTurnedOff(vault: vault, defaults: defaults)
        #expect(vault.deleteAllCalls == 1 && vault.items.isEmpty)
        #expect(!AutoUnlockRules.isOn(otherFP, in: defaults) && !AutoUnlockFailures.isStopped(otherFP, in: defaults))
        #expect(defaults.dictionaryRepresentation().keys.allSatisfy { !$0.hasPrefix("darko.autoUnlock.") })
        #expect(defaults.bool(forKey: "darko.appLock.required")) // other settings untouched
    }
}
