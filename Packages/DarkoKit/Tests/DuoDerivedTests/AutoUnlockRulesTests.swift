import DarkoCore
import DuoDerived
import Foundation
import LocalAuthentication
import Testing

/// Made-up key fingerprints and a made-up word; no real password appears in any test.
let hostFP = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90"
let otherFP = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"
let word = "pretend-word-42"

func freshDefaults(_ name: String) -> UserDefaults {
    let suite = "darko.tests.\(name).\(UUID().uuidString)"
    let d = UserDefaults(suiteName: suite)!
    d.removePersistentDomain(forName: suite)
    return d
}

/// The Keychain stand-in.
@MainActor
final class FakeVault: MacPasswordKeeping {
    var items: [String: Data] = [:]
    var reads = 0
    var readFails = false
    var saveFails = false
    var deleteAllCalls = 0

    func save(_ password: Data, fingerprint: String) -> Bool {
        guard !saveFails else { return false }
        items[HostFingerprint.canonical(fingerprint)] = password
        return true
    }
    func delete(fingerprint: String) { items[HostFingerprint.canonical(fingerprint)] = nil }
    func read(fingerprint: String, context: LAContext) -> Data? {
        reads += 1
        return readFails ? nil : items[HostFingerprint.canonical(fingerprint)]
    }
    func has(fingerprint: String) -> Bool { items[HostFingerprint.canonical(fingerprint)] != nil }
    func deleteAll() {
        deleteAllCalls += 1
        items = [:]
    }
}

@Suite("Auto-Unlock rules")
struct AutoUnlockRulesTests {
    static let locked = DarkoLockState(epoch: 4, state: .locked, canUnlock: true)

    func decide(lock: DarkoLockState? = locked, on: Bool = true, flight: Bool = false, stopped: Bool = false,
                appLockOn: Bool = true, app: Bool = true, feature: Bool = true,
                path: AutoUnlockRules.Path = .direct, pin: Bool = true, tried: UInt16? = nil,
                relay: Bool = AutoUnlockRules.allowOnRelay) -> AutoUnlockRules.Decision {
        AutoUnlockRules.decide(lock: lock, settingOn: on, inFlight: flight, stopped: stopped, appLockOn: appLockOn,
                               appUnlocked: app, hostFeature: feature, path: path, pinMatches: pin,
                               triedEpoch: tried, allowRelay: relay)
    }

    @Test func constants() {
        #expect(AutoUnlockFailures.stopAfter == 1)
        #expect(AutoUnlockRules.hostAnswerWait == 3 && AutoUnlockRules.typedWait == 12)
        #expect(AutoUnlockRules.unlockWait == 14 && AutoUnlockRules.unlockWait > 12) // longer than the Host's check
        #expect(!AutoUnlockRules.allowOnRelay)
    }

    @Test func decisionMatrix() {
        #expect(decide() == .send)
        #expect(decide(lock: DarkoLockState(epoch: 4, state: .lockedReady, canUnlock: true)) == .send)
        // Quiet: nothing to do or say.
        #expect(decide(lock: nil) == .quiet)
        #expect(decide(lock: DarkoLockState(epoch: 4, state: .unlocked, canUnlock: true)) == .quiet)
        #expect(decide(on: false) == .quiet)
        #expect(decide(flight: true) == .quiet)
        #expect(decide(tried: 4) == .quiet) // one request per lock
        #expect(decide(tried: 3) == .send)
        // Said, and why.
        #expect(decide(stopped: true) == .notSent(.stopped))
        #expect(decide(pin: false) == .notSent(.pinMismatch))
        #expect(decide(path: .relayed) == .notSent(.relayPath))
        #expect(decide(path: .relayed, relay: true) == .send)
        #expect(decide(appLockOn: false) == .notSent(.appLockOff))
        #expect(decide(feature: false) == .notSent(.hostCannotUnlock))
        let viewOnly = DarkoLockState(epoch: 4, state: .locked, canUnlock: false, reason: .viewOnly)
        #expect(decide(lock: viewOnly) == .notSent(.hostRefused(.viewOnly)))
        let limited = DarkoLockState(epoch: 4, state: .locked, canUnlock: false, reason: .rateLimited,
                                     retryAfterSec: 60)
        #expect(decide(lock: limited) == .notSent(.hostRefused(.rateLimited)))
        let away = DarkoLockState(epoch: 4, state: .offConsole, canUnlock: true)
        #expect(decide(lock: away) == .notSent(.hostRefused(.offConsole)))
        // Waiting: the app lock is up and tries when passed.
        #expect(decide(app: false) == .wait)
        // The security checks come before anything that would read the password.
        #expect(decide(stopped: true, app: false) == .notSent(.stopped))
        #expect(decide(app: false, pin: false) == .notSent(.pinMismatch))
        #expect(decide(app: false, path: .relayed) == .notSent(.relayPath))
        #expect(decide(feature: false, pin: false) == .notSent(.pinMismatch))
    }

    @Test func expectedToUnlockByItself() {
        func e(on: Bool = true, stopped: Bool = false, app: Bool = true, feature: Bool = true, can: Bool? = true,
               path: AutoUnlockRules.Path = .direct, pin: Bool = true) -> Bool {
            AutoUnlockRules.expected(settingOn: on, stopped: stopped, appUnlocked: app, hostFeature: feature,
                                     canUnlock: can, path: path, pinMatches: pin)
        }
        #expect(e())
        #expect(e(can: nil)) // no LOCK_STATE yet
        #expect(!e(on: false) && !e(stopped: true) && !e(app: false) && !e(feature: false) && !e(can: false))
        #expect(!e(path: .relayed) && !e(pin: false))
    }

    @Test func pinMatchesOnlyTheExactKey() {
        #expect(AutoUnlockRules.pinMatches(observed: " " + hostFP.uppercased(), saved: hostFP, trustOnFirstUse: false))
        #expect(!AutoUnlockRules.pinMatches(observed: otherFP, saved: hostFP, trustOnFirstUse: false))
        #expect(!AutoUnlockRules.pinMatches(observed: nil, saved: hostFP, trustOnFirstUse: false))
        #expect(!AutoUnlockRules.pinMatches(observed: hostFP, saved: hostFP, trustOnFirstUse: true))
        #expect(!AutoUnlockRules.pinMatches(observed: "", saved: "", trustOnFirstUse: false))
    }

    @Test func localKeys() {
        #expect(AutoUnlockRules.settingKey(" " + hostFP.uppercased()) == "darko.autoUnlock.on.\(hostFP)")
        #expect(AutoUnlockRules.stoppedKey(hostFP) == "darko.autoUnlock.stopped.\(hostFP)")
        let d = freshDefaults("keys")
        #expect(!AutoUnlockRules.isOn(hostFP, in: d))
        AutoUnlockRules.setOn(true, fingerprint: hostFP.uppercased(), in: d)
        #expect(AutoUnlockRules.isOn(hostFP, in: d))
        AutoUnlockRules.setOn(false, fingerprint: hostFP, in: d)
        #expect(d.object(forKey: AutoUnlockRules.settingKey(hostFP)) == nil)
    }

    @Test func onlyWrongPasswordCountsAndOneStops() {
        let d = freshDefaults("failures")
        for code in UnlockResultCode.allCases where code != .wrongPassword {
            #expect(!AutoUnlockFailures.record(code, fingerprint: hostFP, in: d), "\(code)")
            #expect(AutoUnlockFailures.misses(hostFP, in: d) == 0)
        }
        #expect(AutoUnlockFailures.record(.wrongPassword, fingerprint: hostFP, in: d)) // stopped after one
        #expect(AutoUnlockFailures.isStopped(hostFP, in: d) && !AutoUnlockFailures.isStopped(otherFP, in: d))
        #expect(d.integer(forKey: AutoUnlockRules.stoppedKey(hostFP)) == 1)
        // Results that are not an unlock don't clear it; an unlock does.
        AutoUnlockFailures.record(.notReady, fingerprint: hostFP, in: d)
        #expect(AutoUnlockFailures.isStopped(hostFP, in: d))
        AutoUnlockFailures.record(.unlocked, fingerprint: hostFP, in: d)
        #expect(!AutoUnlockFailures.isStopped(hostFP, in: d))
    }

    @Test @MainActor func everyReasonHasWords() {
        let reasons: [AutoUnlockRules.NotSent] = [.hostCannotUnlock, .stopped, .appLockOff, .noSavedPassword,
                                                  .unreadable, .invalidPassword, .relayPath, .pinMismatch]
            + UnlockUnavailableReason.allCases.map { .hostRefused($0) }
        let texts = reasons.map { AutoUnlockRules.notice($0, method: .faceID) }
        #expect(texts.allSatisfy { !$0.isEmpty && !$0.contains(word) })
        #expect(Set(texts).count == texts.count)
        #expect(AutoUnlockRules.notice(.appLockOff, method: .faceID).contains("Require Face ID"))
        #expect(AutoUnlockRules.notice(for: .wrongPassword) == AutoUnlockRules.stoppedNotice)
        for quiet in [UnlockResultCode.unlocked, .typed, .notLocked, .staleEpoch] {
            #expect(AutoUnlockRules.notice(for: quiet) == nil)
        }
        for said in [UnlockResultCode.rateLimited, .unavailable, .notReady, .busy, .invalidPassword] {
            #expect(AutoUnlockRules.notice(for: said) != nil)
        }
    }
}
