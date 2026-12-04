// Adapted from Duo Desktop app/DuoDesktop/SessionModel.swift (lines 131–300, "Unlock automatically") and
// app/DuoDesktop/AutoUnlock.swift (`AutoUnlockSetting`) at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes (extras blueprint §2.2): a controller of its own, one per session, instead of part of Duo's
// session model; driven by darko's `LOCK_STATE` / `UNLOCK_RESULT` (lock epochs and request ids, so a late answer to
// an old request is ignored) and sending a fixed-size `DarkoUnlockRequest`, zeroed right after sending; one request
// per lock epoch; held input released before sending; only a confirmed `wrongPassword` is a miss (a timeout is not);
// the relayed-path and key-pin checks; timers on an injected scheduler. `AutoUnlockSetting` saves only with the app
// lock on and after a fresh device-owner check, keyed by Host fingerprint, and App Lock off deletes every item.
import DarkoCore
import Foundation
import LocalAuthentication
import Observation

// MARK: - Timers

/// A scheduled piece of work that can be called off.
@MainActor
public protocol AutoUnlockTimer: AnyObject {
    func cancel()
}

/// Runs work later on the main actor: the real clock, or a manual one in tests.
@MainActor
public protocol AutoUnlockScheduling: AnyObject {
    func schedule(after seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> any AutoUnlockTimer
}

/// The real clock: a main-actor task that sleeps.
@MainActor
public final class MainActorScheduler: AutoUnlockScheduling {
    public init() {}

    public func schedule(after seconds: TimeInterval, _ action: @escaping @MainActor () -> Void)
        -> any AutoUnlockTimer {
        TaskTimer(Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            action()
        })
    }

    private final class TaskTimer: AutoUnlockTimer {
        let task: Task<Void, Never>
        init(_ task: Task<Void, Never>) { self.task = task }
        func cancel() { task.cancel() }
    }
}

// MARK: - Controller

/// Auto-Unlock for one session with one Host. Feed it the Host's `LOCK_STATE` and `UNLOCK_RESULT`, upstream's
/// "screen locked" notice, and the app lock passing; it decides (`AutoUnlockRules.decide`), reads the saved password
/// with the app lock's context (no second prompt), releases held input, sends one `UNLOCK_REQUEST` per lock and
/// zeroes its copies at once. The password and its length are never shown or logged.
@MainActor @Observable
public final class AutoUnlockController {
    /// The Host this session is for (canonical): the Keychain item's account.
    public let fingerprint: String
    /// The plain notice after something did not unlock, or why nothing was sent (nil: nothing to say).
    public private(set) var notice: String?
    /// A request is out and its outcome not known yet.
    public private(set) var inFlight = false
    /// The Host's last `LOCK_STATE` on this connection.
    public private(set) var lock: DarkoLockState?

    /// The features in force (both `EXT_HELLO`s).
    @ObservationIgnored public var hostFeatures: DarkoFeatures = []
    @ObservationIgnored public var path: AutoUnlockRules.Path = .direct
    /// The key this session's Host proved (`controller.observedHostFingerprint`).
    @ObservationIgnored public var observedFingerprint: String?
    /// The dial pinned the key on first use, or a "Key changed" alert is up: never send.
    @ObservationIgnored public var trustOnFirstUse = false

    /// Sends the request to the Host (`DarkoViewerSession.sendUnlock`). The controller zeroes its own copy once this
    /// returns.
    @ObservationIgnored public var send: ((DarkoUnlockRequest) -> Void)?
    /// Lifts held keys and buttons before the Host types (`controller.releaseHeldInput()`).
    @ObservationIgnored public var releaseHeldInput: (() -> Void)?
    /// Plain status lines for the session log (never the password, never its length).
    @ObservationIgnored public var log: ((String) -> Void)?

    @ObservationIgnored private let vault: any MacPasswordKeeping
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let context: () -> LAContext?
    @ObservationIgnored private let appLockOn: () -> Bool
    @ObservationIgnored private let scheduler: any AutoUnlockScheduling

    @ObservationIgnored private var triedEpoch: UInt16?
    @ObservationIgnored private var nextRequestID: UInt16 = 1
    @ObservationIgnored private var pending: (requestID: UInt16, epoch: UInt16)?
    /// Sent, and the Host has not said `typed` yet.
    @ObservationIgnored private var awaitingTyped = false
    @ObservationIgnored private var outcomeTimer: (any AutoUnlockTimer)?
    @ObservationIgnored private var hostAnswerTimer: (any AutoUnlockTimer)?
    /// The reason last said for this lock (each is said once).
    @ObservationIgnored private var saidNotSent: AutoUnlockRules.NotSent?

    /// - context: the app lock's evaluated context while it is passed (`AppLock.autoUnlockContext as? LAContext`).
    /// - appLockOn: whether the app lock is on (`AppLock.required`).
    public init(fingerprint: String, vault: any MacPasswordKeeping, defaults: UserDefaults = .standard,
                context: @escaping () -> LAContext?, appLockOn: @escaping () -> Bool,
                scheduler: (any AutoUnlockScheduling)? = nil) {
        self.fingerprint = HostFingerprint.canonical(fingerprint)
        self.vault = vault
        self.defaults = defaults
        self.context = context
        self.appLockOn = appLockOn
        self.scheduler = scheduler ?? MainActorScheduler()
    }

    // MARK: State

    public var settingOn: Bool { AutoUnlockRules.isOn(fingerprint, in: defaults) }
    public var stopped: Bool { AutoUnlockFailures.isStopped(fingerprint, in: defaults) }
    public var pinMatches: Bool {
        AutoUnlockRules.pinMatches(observed: observedFingerprint, saved: fingerprint, trustOnFirstUse: trustOnFirstUse)
    }

    /// The Mac is expected to unlock by itself: the cover screen then opens on the dialog spot with the keyboard down
    /// (`outerOpensOnPassword` in `CoverSessionView`).
    public var autoUnlockExpected: Bool {
        notice == nil && AutoUnlockRules.expected(settingOn: settingOn, stopped: stopped, appUnlocked: context() != nil,
                                                  hostFeature: hostFeatures.contains(.autoUnlock),
                                                  canUnlock: lock?.canUnlock, path: path, pinMatches: pinMatches)
    }

    // MARK: Inputs

    /// The session is up: what the Host offers, how it is reached, and which key it proved.
    public func sessionReady(features: DarkoFeatures, path: AutoUnlockRules.Path, observedFingerprint: String?,
                             trustOnFirstUse: Bool) {
        hostFeatures = features
        self.path = path
        self.observedFingerprint = observedFingerprint
        self.trustOnFirstUse = trustOnFirstUse
        tryAutoUnlock()
    }

    /// The Host's `LOCK_STATE`.
    public func lockStateArrived(_ state: DarkoLockState) {
        hostAnswerTimer?.cancel()
        hostAnswerTimer = nil
        let previous = lock
        lock = state
        if state.state == .unlocked {
            if inFlight {
                log?("unlock: the Mac unlocked")
                AutoUnlockFailures.record(.unlocked, fingerprint: fingerprint, in: defaults)
            }
            finish()
            notice = nil
            saidNotSent = nil
            return
        }
        if previous?.epoch != state.epoch { saidNotSent = nil } // a new lock: its reasons are said afresh
        tryAutoUnlock()
    }

    /// Upstream's `HOST_NOTICE` screen lock (every Host sends it, darko or not). A Host that does auto-unlock follows
    /// it with `LOCK_STATE`; if none comes in `hostAnswerWait`, the notice says this Host can't unlock.
    public func screenLockNoticeArrived(locked: Bool) {
        guard locked else {
            hostAnswerTimer?.cancel()
            hostAnswerTimer = nil
            return
        }
        guard lock == nil, hostAnswerTimer == nil, settingOn else { return }
        hostAnswerTimer = scheduler.schedule(after: AutoUnlockRules.hostAnswerWait) { [weak self] in
            self?.hostAnswerWaitEnded()
        }
    }

    /// The Host's `UNLOCK_RESULT`. An answer to any request but the one in flight is ignored.
    public func unlockResultArrived(_ result: DarkoUnlockResult) {
        guard inFlight, let pending, result.requestID == pending.requestID, result.epoch == pending.epoch else {
            log?("unlock: an answer to an older request; ignored")
            return
        }
        switch result.result {
        case .typed:
            log?("unlock: the Host typed the saved password")
            awaitingTyped = false
            startOutcomeTimer(after: AutoUnlockRules.unlockWait)
        case .unlocked:
            log?("unlock: the Mac unlocked")
            AutoUnlockFailures.record(.unlocked, fingerprint: fingerprint, in: defaults)
            finish()
            notice = nil
        case .wrongPassword:
            log?("unlock: still locked after typing; stopped until the password is saved again")
            AutoUnlockFailures.record(.wrongPassword, fingerprint: fingerprint, in: defaults)
            finish()
            notice = AutoUnlockRules.stoppedNotice
        case .notLocked, .staleEpoch:
            log?("unlock: nothing typed (\(result.result))")
            finish()
        case .rateLimited, .unavailable, .notReady, .busy, .invalidPassword:
            log?("unlock: nothing typed (\(result.result))")
            finish()
            notice = AutoUnlockRules.notice(for: result.result)
        }
    }

    /// The app lock was passed (its context is now held), or the setting or saved password changed: try again.
    public func appLockPassed() { tryAutoUnlock() }

    public func dismissNotice() { notice = nil }

    /// The session ended: nothing waits for this Host any more.
    public func sessionEnded() {
        finish()
        hostAnswerTimer?.cancel()
        hostAnswerTimer = nil
        lock = nil
        triedEpoch = nil
        saidNotSent = nil
        notice = nil
    }

    // MARK: Trying

    /// At most one request per lock, never after a confirmed wrong password. When the setting is on and the Mac is
    /// locked but nothing is sent, the notice says why.
    public func tryAutoUnlock() {
        let appContext = context()
        let decision = AutoUnlockRules.decide(lock: lock, settingOn: settingOn, inFlight: inFlight, stopped: stopped,
                                              appLockOn: appLockOn(), appUnlocked: appContext != nil,
                                              hostFeature: hostFeatures.contains(.autoUnlock), path: path,
                                              pinMatches: pinMatches, triedEpoch: triedEpoch)
        switch decision {
        case .quiet, .wait:
            return
        case let .notSent(reason):
            return explainNotSent(reason)
        case .send:
            break
        }
        guard let lock, let appContext, let send else { return }
        guard vault.has(fingerprint: fingerprint) else {
            // The switch is on but this device has no item for this Host: turn it off so its settings ask once.
            AutoUnlockRules.setOn(false, fingerprint: fingerprint, in: defaults)
            return explainNotSent(.noSavedPassword)
        }
        guard var data = vault.read(fingerprint: fingerprint, context: appContext), !data.isEmpty else {
            return explainNotSent(.unreadable)
        }
        guard UnlockPasswordRules.isTypable(data),
              var request = DarkoUnlockRequest(requestID: nextRequestID, epoch: lock.epoch, password: [UInt8](data))
        else {
            DarkoSecret.wipe(&data)
            return explainNotSent(.invalidPassword)
        }
        DarkoSecret.wipe(&data)
        nextRequestID = nextRequestID == UInt16.max ? 1 : nextRequestID + 1
        releaseHeldInput?()
        inFlight = true
        awaitingTyped = true
        triedEpoch = lock.epoch
        pending = (request.requestID, lock.epoch)
        notice = nil
        log?("unlock: asking the Host to type the saved password")
        send(request)
        request.zeroize()
        startOutcomeTimer(after: AutoUnlockRules.typedWait)
    }

    // MARK: Timers

    private func startOutcomeTimer(after seconds: TimeInterval) {
        outcomeTimer?.cancel()
        outcomeTimer = scheduler.schedule(after: seconds) { [weak self] in self?.outcomeWaitEnded() }
    }

    private func outcomeWaitEnded() {
        outcomeTimer = nil
        guard inFlight else { return }
        if awaitingTyped {
            // An older Host, or a slow lock screen: wait for the outcome anyway.
            awaitingTyped = false
            startOutcomeTimer(after: AutoUnlockRules.unlockWait)
            return
        }
        // No outcome: not a miss (nothing proves the password wrong), but this lock is not tried again.
        finish()
        if lock?.state.isLocked == true {
            log?("unlock: no answer from the Host in time")
            notice = AutoUnlockRules.unconfirmedNotice
        }
    }

    private func hostAnswerWaitEnded() {
        hostAnswerTimer = nil
        guard lock == nil, settingOn else { return }
        explainNotSent(.hostCannotUnlock)
    }

    private func explainNotSent(_ reason: AutoUnlockRules.NotSent) {
        guard saidNotSent != reason else { return }
        saidNotSent = reason
        notice = AutoUnlockRules.notice(reason, method: UnlockMethod.current)
        log?("unlock: not sent (\(reason))")
    }

    private func finish() {
        inFlight = false
        awaitingTyped = false
        pending = nil
        outcomeTimer?.cancel()
        outcomeTimer = nil
    }
}

// MARK: - Setting

/// The per-Host setting's actions, shared by the settings screen, Remove Host and the app lock.
@MainActor
public enum AutoUnlockSetting {
    public enum TurnOnResult: Equatable, Sendable {
        case saved
        /// The app lock is off: the password could never be read, so it is not saved.
        case appLockOff
        /// Not typable (`UnlockPasswordRules`), or empty.
        case invalidPassword
        /// The fresh device-owner check failed or was cancelled.
        case notAuthenticated
        case keychainRefused
    }

    /// The system prompt's reason when saving.
    public static func saveReason(hostName: String) -> String { "Save the password for “\(hostName)”" }

    /// Saves the password for this Host: only with the app lock on, and after a fresh `.deviceOwnerAuthentication`
    /// check. Clears the miss count and turns the switch on. Our copy of the bytes is zeroed; the caller clears its
    /// own text field.
    public static func turnOn(password: String, fingerprint: String, hostName: String, appLockOn: Bool,
                              authenticator: any DeviceAuthenticator, vault: any MacPasswordKeeping,
                              defaults: UserDefaults = .standard) async -> TurnOnResult {
        guard appLockOn else { return .appLockOff }
        guard UnlockPasswordRules.isTypable(password) else { return .invalidPassword }
        switch await authenticator.authenticate(reason: saveReason(hostName: hostName)) {
        case let .success(context): context.invalidate()
        case .failure: return .notAuthenticated
        }
        var data = Data(password.utf8)
        defer { DarkoSecret.wipe(&data) }
        guard vault.save(data, fingerprint: fingerprint) else { return .keychainRefused }
        AutoUnlockFailures.clear(fingerprint, in: defaults)
        AutoUnlockRules.setOn(true, fingerprint: fingerprint, in: defaults)
        return .saved
    }

    /// Off: the password deleted at once, asking nothing (deleting only lowers exposure). Also for Remove Host and
    /// for accepting a changed key.
    public static func turnOff(fingerprint: String, vault: any MacPasswordKeeping,
                               defaults: UserDefaults = .standard) {
        vault.delete(fingerprint: fingerprint)
        AutoUnlockFailures.clear(fingerprint, in: defaults)
        AutoUnlockRules.setOn(false, fingerprint: fingerprint, in: defaults)
    }

    /// The app lock went off (`AppLock.onDisabled`: `setRequired(false)` succeeded, or the passcode went): passwords
    /// are only ever read with its context, so every saved Mac password is deleted and every switch and miss count
    /// cleared. Idempotent.
    public static func appLockTurnedOff(vault: any MacPasswordKeeping, defaults: UserDefaults = .standard) {
        vault.deleteAll()
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(AutoUnlockRules.keyPrefix) {
            defaults.removeObject(forKey: key)
        }
    }
}
