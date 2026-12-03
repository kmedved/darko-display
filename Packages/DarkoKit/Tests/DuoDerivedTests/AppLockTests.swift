import DuoDerived
import Foundation
import LocalAuthentication
import Testing

final class MockContext: AuthenticationContext {
    var invalidated = false
    func invalidate() { invalidated = true }
}

/// Answers each request from a queue; with `hold` set, waits until the test calls `finish`.
@MainActor
final class MockAuthenticator: DeviceAuthenticator {
    var answers: [Result<MockContext, LAError>] = []
    private(set) var reasons: [String] = []
    private(set) var refreshes = 0
    private(set) var contexts: [MockContext] = []
    var hold = false
    private var pending: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { pending != nil }

    func succeedNext() { answers.append(.success(MockContext())) }
    func failNext(_ code: LAError.Code) { answers.append(.failure(LAError(code))) }

    func authenticate(reason: String) async -> Result<any AuthenticationContext, any Error> {
        reasons.append(reason)
        if hold { await withCheckedContinuation { pending = $0 } }
        let answer = answers.isEmpty ? .failure(LAError(.authenticationFailed)) : answers.removeFirst()
        switch answer {
        case let .success(c):
            contexts.append(c)
            return .success(c)
        case let .failure(e):
            return .failure(e)
        }
    }

    func finish() {
        pending?.resume()
        pending = nil
    }

    func refreshDevice() { refreshes += 1 }
}

@MainActor
final class TestClock {
    var now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    func advance(_ s: TimeInterval) { now += s }
}

@Suite("AppLock state machine") @MainActor
struct AppLockTests {
    let defaults: UserDefaults
    let auth = MockAuthenticator()
    let clock = TestClock()

    init() {
        let suite = "darko.tests.applock.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        UnlockMethod.forced = .touchID // no LocalAuthentication reads in tests
    }

    func makeLock(bypass: Bool = false, passedForPicture: Bool = false) -> AppLock {
        let clock = clock
        return AppLock(defaults: defaults, authenticator: auth, now: { clock.now }, bypass: bypass,
                       passedForPicture: passedForPicture)
    }

    func unlocked() async -> AppLock {
        let lock = makeLock()
        auth.succeedNext()
        await lock.unlock()
        return lock
    }

    // MARK: Launch

    @Test func launchLocksAndAsksOnce() {
        let lock = makeLock()
        #expect(lock.required && lock.locked)
        #expect(lock.state == .locked(.launch))
        #expect(lock.access == .locked)
        #expect(auth.refreshes == 1) // the device read happens before any request
        #expect(!lock.takeAutoAsk(sceneActive: false))
        #expect(lock.takeAutoAsk(sceneActive: true))
        #expect(!lock.takeAutoAsk(sceneActive: true)) // spent
    }

    @Test func unlockSucceeds() async {
        let lock = makeLock()
        auth.succeedNext()
        await lock.autoUnlockIfDue(sceneActive: true)
        #expect(!lock.locked && lock.state == .unlocked)
        #expect(lock.access == .open)
        #expect(lock.authContext === auth.contexts.first)
        #expect(lock.autoUnlockContext != nil)
        #expect(auth.reasons == ["Unlock Darko to use your Macs."])
        #expect(lock.message == nil)
    }

    @Test func cancelledUnlockStaysLockedAndIsNotAskedAgain() async {
        let lock = makeLock()
        auth.failNext(.userCancel)
        await lock.autoUnlockIfDue(sceneActive: true)
        #expect(lock.state == .locked(.launch))
        #expect(lock.message == "Unlock was cancelled.")
        // The Face ID sheet made the app inactive and active again: not a return, no second request.
        lock.scenePhaseChanged(to: .inactive)
        lock.scenePhaseChanged(to: .active)
        #expect(!lock.takeAutoAsk(sceneActive: true))
        // The button still works.
        auth.succeedNext()
        await lock.unlock()
        #expect(lock.state == .unlocked)
    }

    @Test func unlockingStateWhileTheRequestIsUp() async {
        let lock = makeLock()
        auth.hold = true
        auth.succeedNext()
        let task = Task { await lock.unlock() }
        for _ in 0 ..< 1000 where !auth.isWaiting { await Task.yield() }
        #expect(auth.isWaiting)
        #expect(lock.state == .unlocking(.launch) && lock.busy)
        #expect(!lock.takeAutoAsk(sceneActive: true)) // none while one is pending
        await lock.unlock() // a second tap does nothing while busy
        auth.finish()
        await task.value
        #expect(lock.state == .unlocked && !lock.busy)
        #expect(auth.reasons.count == 1)
    }

    // MARK: Scene phases

    @Test func inactiveOnlyNeverRelocksOrReasks() async {
        let lock = await unlocked()
        clock.advance(3600)
        lock.scenePhaseChanged(to: .inactive)
        #expect(lock.privacyCoverShown) // up at once, before the app-switcher snapshot
        clock.advance(3600)
        lock.scenePhaseChanged(to: .active)
        #expect(!lock.privacyCoverShown)
        #expect(lock.state == .unlocked && lock.access == .open)
        #expect(!lock.takeAutoAsk(sceneActive: true))
        #expect(lock.authContext != nil)
    }

    @Test func backgroundPastTimeoutRelocks() async {
        let lock = await unlocked()
        let context = auth.contexts[0]
        #expect(lock.relockAfter == .oneMinute) // the default
        lock.scenePhaseChanged(to: .inactive)
        lock.scenePhaseChanged(to: .background)
        #expect(lock.privacyCoverShown && lock.access == .away)
        clock.advance(60)
        lock.scenePhaseChanged(to: .inactive)
        lock.scenePhaseChanged(to: .active)
        #expect(lock.state == .locked(.timeout))
        #expect(context.invalidated && lock.authContext == nil)
        #expect(lock.access == .locked)
        #expect(lock.takeAutoAsk(sceneActive: true)) // one request after a real return
        #expect(!lock.takeAutoAsk(sceneActive: true))
    }

    @Test func backgroundUnderTimeoutResumes() async {
        let lock = await unlocked()
        lock.scenePhaseChanged(to: .background)
        clock.advance(59)
        lock.scenePhaseChanged(to: .active)
        #expect(lock.state == .unlocked && lock.access == .open)
        #expect(!lock.privacyCoverShown)
        #expect(!auth.contexts[0].invalidated)
        #expect(!lock.takeAutoAsk(sceneActive: true))
    }

    @Test func backgroundTimeCountsFromTheFirstBackgrounding() async {
        let lock = await unlocked()
        lock.didEnterBackground()
        clock.advance(40)
        lock.didEnterBackground() // a repeat doesn't restart the clock
        clock.advance(30)
        lock.willEnterForeground()
        #expect(lock.state == .locked(.timeout))
    }

    @Test func lockedReturnMakesARequestDueAgain() {
        let lock = makeLock()
        #expect(lock.takeAutoAsk(sceneActive: true))
        lock.scenePhaseChanged(to: .background)
        clock.advance(1)
        lock.scenePhaseChanged(to: .active)
        #expect(lock.state == .locked(.launch)) // still the launch lock
        #expect(lock.takeAutoAsk(sceneActive: true))
    }

    @Test func relockIntervals() async {
        let lock = await unlocked()
        lock.setRelockAfter(.immediately)
        lock.scenePhaseChanged(to: .background)
        lock.scenePhaseChanged(to: .active) // zero seconds away
        #expect(lock.state == .locked(.timeout))
        lock.setRelockAfter(.fifteenMinutes) // ignored while locked
        #expect(lock.relockAfter == .immediately)

        auth.succeedNext()
        await lock.unlock()
        lock.setRelockAfter(.fifteenMinutes)
        lock.scenePhaseChanged(to: .background)
        clock.advance(14 * 60 + 59)
        lock.scenePhaseChanged(to: .active)
        #expect(lock.state == .unlocked)
        lock.scenePhaseChanged(to: .background)
        clock.advance(15 * 60)
        lock.scenePhaseChanged(to: .active)
        #expect(lock.state == .locked(.timeout))

        // Stored: a new launch reads it.
        #expect(makeLock().relockAfter == .fifteenMinutes)
        #expect(RelockInterval.allCases.map(\.seconds) == [0, 60, 300, 900])
        #expect(RelockInterval.default == .oneMinute)
    }

    @Test func shouldLockRule() {
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        #expect(!AppLock.shouldLock(required: false, backgroundedAt: t0, now: t0 + 9999, relockAfter: .oneMinute))
        #expect(!AppLock.shouldLock(required: true, backgroundedAt: nil, now: t0, relockAfter: .immediately))
        #expect(AppLock.shouldLock(required: true, backgroundedAt: t0, now: t0, relockAfter: .immediately))
        #expect(!AppLock.shouldLock(required: true, backgroundedAt: t0, now: t0 + 299, relockAfter: .fiveMinutes))
        #expect(AppLock.shouldLock(required: true, backgroundedAt: t0, now: t0 + 300, relockAfter: .fiveMinutes))
    }

    // MARK: Lock now

    @Test func lockNow() async {
        let lock = await unlocked()
        var seen: [AppAccess.State] = []
        lock.onAccessChange = { seen.append($0) }
        lock.lockNow()
        #expect(lock.state == .locked(.manual))
        #expect(auth.contexts[0].invalidated && lock.authContext == nil && lock.autoUnlockContext == nil)
        #expect(seen == [.locked])
        lock.lockNow() // already locked: the reason stays
        #expect(lock.state == .locked(.manual))
    }

    // MARK: The requirement

    @Test func turningTheLockOffAsksFirst() async {
        let lock = await unlocked()
        auth.failNext(.userCancel)
        await lock.setRequired(false)
        #expect(lock.required && lock.message == "Unlock was cancelled.")
        #expect(auth.reasons.last == "Turn off Require Touch ID for Darko.")

        auth.succeedNext()
        await lock.setRequired(false)
        #expect(!lock.required && lock.state == .disabled)
        #expect(auth.contexts[0].invalidated && auth.contexts[1].invalidated)
        #expect(defaults.object(forKey: AppLock.settingKey) as? Bool == false)

        // Off: no relock after any time away, and lockNow does nothing.
        lock.scenePhaseChanged(to: .background)
        clock.advance(86_400)
        lock.scenePhaseChanged(to: .active)
        #expect(lock.state == .disabled)
        lock.lockNow()
        #expect(lock.state == .disabled)
        // A new launch starts unlocked.
        #expect(makeLock().state == .disabled)
    }

    @Test func turningTheLockOnAsksFirst() async {
        defaults.set(false, forKey: AppLock.settingKey)
        let lock = makeLock()
        #expect(lock.state == .disabled && !lock.takeAutoAsk(sceneActive: true))
        auth.failNext(.biometryLockout)
        await lock.setRequired(true)
        #expect(!lock.required)
        #expect(lock.message == "Touch ID is locked. Use the passcode.")
        auth.succeedNext()
        await lock.setRequired(true)
        #expect(auth.reasons.last == "Turn on Require Touch ID for Darko.")
        #expect(lock.required && lock.state == .unlocked)
        #expect(lock.authContext === auth.contexts.last)
        #expect(defaults.object(forKey: AppLock.settingKey) as? Bool == true)
        await lock.setRequired(true) // no change, no request
        #expect(auth.reasons.count == 2)
    }

    @Test func settingIsOnWhenNeverStored() {
        #expect(AppLock.isOn(in: defaults))
        defaults.set(false, forKey: AppLock.settingKey)
        #expect(!AppLock.isOn(in: defaults))
    }

    @Test func bypassAndPicture() {
        let bypass = makeLock(bypass: true)
        #expect(bypass.state == .disabled && !bypass.takeAutoAsk(sceneActive: true))
        let picture = makeLock(passedForPicture: true)
        #expect(picture.state == .unlocked && picture.authContext == nil)
    }

    @Test func accessFollowsTheLock() async {
        let lock = await unlocked()
        var seen: [AppAccess.State] = []
        lock.onAccessChange = { seen.append($0) }
        lock.scenePhaseChanged(to: .inactive) // not away
        lock.scenePhaseChanged(to: .background)
        clock.advance(5)
        lock.scenePhaseChanged(to: .active)
        lock.scenePhaseChanged(to: .background)
        clock.advance(120)
        lock.scenePhaseChanged(to: .active)
        #expect(seen == [.away, .open, .away, .locked])
    }

    @Test func errorWords() {
        #expect(AppLock.describe(LAError(.passcodeNotSet), hardware: .faceID)
                == "Set up a passcode and Face ID in Settings to use the lock.")
        #expect(AppLock.describe(LAError(.biometryNotEnrolled), hardware: nil) == "Use the passcode.")
        #expect(AppLock.describe(LAError(.appCancel), hardware: nil) == "Unlock was cancelled.")
        #expect(UnlockMethod.refused(code: .biometryNotAvailable, type: .faceID) == .faceID)
        #expect(UnlockMethod.refused(code: .userCancel, type: .faceID) == nil)
        #expect(UnlockMethod.touchID.settingName == "Require Touch ID")
        #expect(UnlockMethod.passcode.inSentence == "your passcode")
        #expect(UnlockMethod.faceID.securityFooter(relockAfter: .oneMinute)
                == "Asks for Face ID when Darko opens and after 1 minute away.")
    }
}
