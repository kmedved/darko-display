// Adapted from Duo Desktop app/DuoDesktop/AppLock.swift at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes (UI blueprint §12): an injected clock and `DeviceAuthenticator` (so the whole state machine
// runs in unit tests); LocalAuthentication kept on the main actor for Swift 6 (the reply-handler form, so no
// `LAContext` crosses isolation); a relock-after setting (Immediately / 1 / 5 / 15 min, default 1) instead of Duo's
// fixed 5 min; lock reasons; the privacy cover over the app-switcher snapshot (which Duo lacks); a manual lock only
// while the requirement is on; `onDisabled` whenever the requirement goes off (M2: saved Mac passwords go with it).
// Fable review §2: the time away is measured on a monotonic clock that counts while the device sleeps, besides the
// wall clock, so setting the device's clock back no longer skips the relock (and a clock that went back fails closed).
import DarkoCore
import Foundation
import LocalAuthentication
import Observation

/// What a successful unlock leaves behind (`LAContext`): invalidated the moment the app locks again.
public protocol AuthenticationContext: AnyObject {
    func invalidate()
}

extension LAContext: AuthenticationContext {}

/// Asks the device owner to authenticate (Face ID / Touch ID / Optic ID with the passcode as the fallback).
@MainActor
public protocol DeviceAuthenticator: AnyObject {
    func authenticate(reason: String) async -> Result<any AuthenticationContext, any Error>
    /// The device's abilities may have changed (a request finished, the app came back): read them again.
    func refreshDevice()
    /// The device can authenticate its owner at all (`.deviceOwnerAuthentication`: a passcode is set), as of the last
    /// `refreshDevice`. False: there is nothing to unlock with, so the lock must never close.
    func canAuthenticate() -> Bool
}

extension DeviceAuthenticator {
    /// Fakes that don't model the device have a passcode (the real one reads it: `LocalDeviceAuthenticator`).
    public func canAuthenticate() -> Bool { true }
}

/// The real authenticator: `LAContext` with `.deviceOwnerAuthentication`, on the main actor.
@MainActor
public final class LocalDeviceAuthenticator: DeviceAuthenticator {
    public init() {}

    public func authenticate(reason: String) async -> Result<any AuthenticationContext, any Error> {
        let context = LAContext()
        context.localizedFallbackTitle = "Use Passcode"
        // The reply form: only a Bool and an Error come back from LocalAuthentication's queue, so the context never
        // leaves the main actor.
        let (ok, error): (Bool, (any Error)?) = await withCheckedContinuation { done in
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, error in
                done.resume(returning: (ok, error))
            }
        }
        if ok { return .success(context) }
        return .failure(error ?? LAError(.authenticationFailed))
    }

    public func refreshDevice() { UnlockMethod.Device.refresh() }

    /// `LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)`, from the kept device read
    /// (`UnlockMethod.Device`), so no synchronous LocalAuthentication call lands while a request is pending.
    public func canAuthenticate() -> Bool { Self.deviceCanAuthenticate() }

    /// The device can do the app lock at all (passcode set, so biometrics or the passcode).
    public static func deviceCanAuthenticate() -> Bool { UnlockMethod.Device.now.canAuthenticate }
}

/// How long the app may be in the background before it locks again.
public enum RelockInterval: Int, CaseIterable, Identifiable, Sendable, Codable {
    case immediately = 0
    case oneMinute = 60
    case fiveMinutes = 300
    case fifteenMinutes = 900

    public static let `default`: RelockInterval = .oneMinute

    public var id: Int { rawValue }
    public var seconds: TimeInterval { TimeInterval(rawValue) }
    public var title: String {
        switch self {
        case .immediately: "Immediately"
        case .oneMinute: "After 1 Minute"
        case .fiveMinutes: "After 5 Minutes"
        case .fifteenMinutes: "After 15 Minutes"
        }
    }
    var footerPhrase: String {
        switch self {
        case .immediately: "each time you come back to it"
        case .oneMinute: "after 1 minute away"
        case .fiveMinutes: "after 5 minutes away"
        case .fifteenMinutes: "after 15 minutes away"
        }
    }
}

/// The app lock. Behind the "Require Face ID" (or Touch ID / Passcode) setting, ON by default. When on: locked at
/// launch and after `relockAfter` in the background; unlocked with biometrics, the device passcode as the fallback.
/// Turning it on or off asks first. Tests skip it only through `bypass`. A device with no passcode is never locked:
/// there would be nothing to unlock with, and a locked app can't turn its lock off, so the owner would be shut out.
/// The lock stays off for that run (the stored setting is kept for when a passcode is set), and turning it on says to
/// set a passcode first.
///
/// Scene phases (feed them in order with `scenePhaseChanged`):
/// - `.inactive`: the privacy cover goes up at once (the app-switcher snapshot is taken after).
/// - `.background`: the away time starts.
/// - `.active` after `.background` (a real return): lock again if away at least `relockAfter`; if locked, one
///   automatic request becomes due.
/// - `.active` after `.inactive` only (the Face ID sheet, Control Center, a system alert): nothing — no relock and
///   no second automatic request (Duo's first-launch Face ID fix).
@MainActor @Observable
public final class AppLock {
    public nonisolated static let settingKey = "darko.appLock.required"
    public nonisolated static let relockKey = "darko.appLock.relockAfter"
    public static let reason = "Unlock \(UnlockMethod.appName) to use your Macs."

    public enum LockReason: String, Sendable {
        case launch, timeout, manual
    }

    public enum State: Equatable, Sendable {
        case disabled
        case locked(LockReason)
        case unlocking(LockReason)
        case unlocked
    }

    public enum ScenePhase: Sendable {
        case active, inactive, background
    }

    /// Whether the lock is on. Stored in UserDefaults; no stored value means on. Off, whatever is stored, while the
    /// device has no passcode.
    public private(set) var required: Bool
    public private(set) var locked: Bool
    public private(set) var lockReason: LockReason?
    /// A request (unlock or a setting change) is up.
    public private(set) var busy = false
    /// The last request's answer in words (cleared when the next one starts).
    public var message: String?
    public private(set) var relockAfter: RelockInterval
    /// Cover the session while the scene isn't active, so the app-switcher snapshot shows no Mac screen.
    public private(set) var privacyCoverShown = false

    /// An automatic request is due: once at launch, and once after each real return from the background while
    /// locked. Spent when it is made. The system's own Face ID alerts make the app inactive and then active again;
    /// that is not a return, so it never starts another request.
    @ObservationIgnored public private(set) var autoAskDue: Bool
    @ObservationIgnored public private(set) var backgroundedAt: Date?
    /// When the app went to the background on the monotonic clock (`uptime`): what the relock is measured with.
    @ObservationIgnored public private(set) var backgroundedUptime: TimeInterval?
    @ObservationIgnored public private(set) var scenePhase: ScenePhase = .active
    /// The context the last successful unlock evaluated (saved secrets can be read with it, with no second prompt).
    /// Dropped (invalidated) the moment the app locks again.
    @ObservationIgnored public private(set) var authContext: (any AuthenticationContext)?
    /// Called with `access` whenever it changes.
    @ObservationIgnored public var onAccessChange: ((AppAccess.State) -> Void)?
    /// Called whenever `required` goes from true to false: `setRequired(false)` succeeded, or the device's passcode
    /// went (`openWithoutPasscode`). Secrets that may only be read with this lock's context (Unlock Automatically's
    /// saved Mac passwords) are deleted here. Never called for a lock that starts off.
    @ObservationIgnored public var onDisabled: (() -> Void)?
    @ObservationIgnored private var lastReportedAccess: AppAccess.State?

    private let defaults: UserDefaults
    private let authenticator: any DeviceAuthenticator
    private let now: () -> Date
    private let uptime: () -> TimeInterval

    /// Monotonic seconds that keep counting while the device sleeps (`CLOCK_MONOTONIC_RAW`): never set back.
    public nonisolated static func continuousUptime() -> TimeInterval {
        TimeInterval(ContinuousMonotonicClock.nowUS) / 1_000_000
    }

    /// `now`: the wall clock (`backgroundedAt`). `uptime`: monotonic seconds that count while the device sleeps
    /// (default `continuousUptime`), which the time away is measured on as well: a wall clock set back can't skip
    /// the relock. `bypass`: this run only, the lock is off and nothing is stored (UI tests). `passedForPicture`:
    /// this run only, the lock is on and already passed, with no context (screenshots).
    public init(defaults: UserDefaults = .standard, authenticator: any DeviceAuthenticator,
                now: @escaping () -> Date = { Date() }, uptime: (() -> TimeInterval)? = nil, bypass: Bool = false,
                passedForPicture: Bool = false) {
        self.defaults = defaults
        self.authenticator = authenticator
        self.now = now
        self.uptime = uptime ?? { AppLock.continuousUptime() }
        authenticator.refreshDevice() // before any request, and before the device's abilities are read
        // No passcode: never locked (nothing could unlock it, and a locked app can't turn the setting off).
        let on = passedForPicture || (!bypass && authenticator.canAuthenticate() && Self.isOn(in: defaults))
        required = on
        let startsLocked = passedForPicture ? false : on
        locked = startsLocked
        lockReason = startsLocked ? .launch : nil
        autoAskDue = startsLocked
        relockAfter = (defaults.object(forKey: Self.relockKey) as? Int).flatMap { RelockInterval(rawValue: $0) }
            ?? .default
    }

    /// The app's own lock with the device's LocalAuthentication.
    public convenience init(defaults: UserDefaults = .standard) {
        self.init(defaults: defaults, authenticator: LocalDeviceAuthenticator())
    }

    public var state: State {
        guard locked else { return required ? .unlocked : .disabled }
        let reason = lockReason ?? .manual
        return busy ? .unlocking(reason) : .locked(reason)
    }

    /// The stored setting, on when never set.
    public nonisolated static func isOn(in defaults: UserDefaults) -> Bool {
        (defaults.object(forKey: settingKey) as? Bool) ?? true
    }

    /// The rule: lock again only if the setting is on and the app was away at least `relockAfter`. A wall clock that
    /// went back while away (`now` before `backgroundedAt`) proves nothing about the time away: due (fail closed).
    public nonisolated static func shouldLock(required: Bool, backgroundedAt: Date?, now: Date,
                                              relockAfter: RelockInterval) -> Bool {
        guard required, let backgroundedAt else { return false }
        let away = now.timeIntervalSince(backgroundedAt)
        return away < 0 || away >= relockAfter.seconds
    }

    /// The rule with the monotonic clock too: due when the wall clock says so (`shouldLock(required:backgroundedAt:
    /// now:relockAfter:)`, a clock set back included) or the monotonic time away is at least `relockAfter`, which no
    /// change to the device's clock can shorten.
    public nonisolated static func shouldLock(required: Bool, backgroundedAt: Date?, now: Date,
                                              backgroundedUptime: TimeInterval?, uptime: TimeInterval,
                                              relockAfter: RelockInterval) -> Bool {
        guard required else { return false }
        if shouldLock(required: required, backgroundedAt: backgroundedAt, now: now, relockAfter: relockAfter) {
            return true
        }
        guard let backgroundedUptime else { return false }
        return uptime < backgroundedUptime || uptime - backgroundedUptime >= relockAfter.seconds
    }

    /// Whether the relock is due now (both clocks), for the time the app has been in the background.
    public var relockDue: Bool {
        Self.shouldLock(required: required, backgroundedAt: backgroundedAt, now: now(),
                        backgroundedUptime: backgroundedUptime, uptime: uptime(), relockAfter: relockAfter)
    }

    // MARK: Scene phases

    public func scenePhaseChanged(to phase: ScenePhase) {
        scenePhase = phase
        switch phase {
        case .inactive:
            privacyCoverShown = true
        case .background:
            privacyCoverShown = true
            didEnterBackground()
        case .active:
            willEnterForeground()
            privacyCoverShown = false
        }
    }

    public func didEnterBackground() {
        if backgroundedAt == nil {
            backgroundedAt = now()
            backgroundedUptime = uptime()
        }
        accessMayHaveChanged()
    }

    /// The scene is active again. Only a real return (after `didEnterBackground`) can lock or make a request due;
    /// active after inactive alone changes nothing.
    public func willEnterForeground() {
        guard backgroundedAt != nil else { return }
        if !busy {
            authenticator.refreshDevice() // Settings may have changed while away
            if !authenticator.canAuthenticate() { openWithoutPasscode() } // the passcode was turned off
        }
        if relockDue { lock(.timeout) }
        if locked { autoAskDue = true }
        backgroundedAt = nil
        backgroundedUptime = nil
        accessMayHaveChanged()
    }

    /// Whether to put up the system's request now, by itself: the scene is active, one is due, none is pending.
    /// Spends the due request, so a cancelled or failed one leaves the lock screen and its button, and is never
    /// asked again until the next launch or real return.
    public func takeAutoAsk(sceneActive: Bool) -> Bool {
        guard sceneActive, autoAskDue, locked, !busy else { return false }
        autoAskDue = false
        return true
    }

    /// Asks by itself when due (`takeAutoAsk`).
    public func autoUnlockIfDue(sceneActive: Bool) async {
        guard takeAutoAsk(sceneActive: sceneActive) else { return }
        await unlock()
    }

    // MARK: Locking

    /// Lock now (a "Lock" button), dropping the unlock's context. Only while the requirement is on: with it off
    /// there would be nothing to unlock with in the user's own settings.
    public func lockNow() {
        guard required else { return }
        lock(.manual)
    }

    /// The device has no passcode: the lock goes off for this run and opens, as at a launch without one. The stored
    /// setting is kept, so the lock is back once a passcode is set and the app relaunches (or it is turned on).
    private func openWithoutPasscode() {
        let wasRequired = required
        required = false
        authContext?.invalidate()
        authContext = nil
        if locked {
            locked = false
            lockReason = nil
            autoAskDue = false
            accessMayHaveChanged()
        }
        if wasRequired { onDisabled?() }
    }

    private func lock(_ reason: LockReason) {
        if !locked { lockReason = reason }
        locked = true
        authContext?.invalidate()
        authContext = nil
        accessMayHaveChanged()
    }

    /// What other work may do (`AppAccess`). Away (backgrounded, or back before `willEnterForeground` decided)
    /// counts as not open, so a view's own return-to-front handler cannot start a session before the lock has had
    /// its say.
    public var access: AppAccess.State {
        if locked { return .locked }
        return backgroundedAt == nil ? .open : .away
    }

    /// Reports `access` when it differs from the last report (read `access` for the current value).
    private func accessMayHaveChanged() {
        let current = access
        guard current != lastReportedAccess else { return }
        lastReportedAccess = current
        onAccessChange?(current)
    }

    /// The context saved secrets may be read with: the lock is on and passed this time.
    public var autoUnlockContext: (any AuthenticationContext)? { required && !locked ? authContext : nil }

    public func unlock() async {
        guard locked, !busy else { return }
        busy = true
        defer { busy = false }
        message = nil
        let answer = await authenticator.authenticate(reason: Self.reason)
        authenticator.refreshDevice() // the first-time answer may have changed what is allowed
        switch answer {
        case let .success(context):
            authContext = context
            locked = false
            lockReason = nil
            message = nil
            accessMayHaveChanged()
        case let .failure(error):
            message = Self.describe(error, hardware: UnlockMethod.hardware)
            // The passcode went while the app was open (a failed unlock is the first to know): nothing could ever
            // unlock it, so it opens rather than shutting the owner out.
            if !authenticator.canAuthenticate() { openWithoutPasscode() }
        }
    }

    // MARK: Settings

    /// Turning the lock on asks first, so it is known to work before it can lock the owner out; on a device with no
    /// passcode it is refused at once, with a message saying to set one. Turning it off asks too: the setting is part
    /// of what the lock protects.
    public func setRequired(_ on: Bool) async {
        guard on != required, !busy, !locked else { return }
        if on {
            authenticator.refreshDevice() // a passcode may have been set since the last read (Settings in Split View)
            guard authenticator.canAuthenticate() else {
                message = UnlockMethod.noPasscodeText(hardware: UnlockMethod.hardware)
                return
            }
        }
        busy = true
        defer { busy = false }
        let answer = await authenticator.authenticate(reason: UnlockMethod.current.setRequiredReason(on))
        authenticator.refreshDevice()
        switch answer {
        case let .success(context):
            if on {
                authContext = context
            } else {
                authContext?.invalidate()
                authContext = nil
                context.invalidate()
            }
            required = on
            defaults.set(on, forKey: Self.settingKey)
            message = nil
            accessMayHaveChanged()
            if !on { onDisabled?() }
        case let .failure(error):
            message = Self.describe(error, hardware: UnlockMethod.hardware)
        }
    }

    /// How long away before the lock comes back. Changed only while unlocked.
    public func setRelockAfter(_ interval: RelockInterval) {
        guard !locked else { return }
        relockAfter = interval
        defaults.set(interval.rawValue, forKey: Self.relockKey)
    }

    /// `hardware`: the device's Face ID / Touch ID / Optic ID, set up or not (`UnlockMethod.hardware`).
    public nonisolated static func describe(_ error: any Error, hardware: UnlockMethod?) -> String {
        switch (error as? LAError)?.code {
        case .userCancel?, .systemCancel?, .appCancel?: "Unlock was cancelled."
        case .passcodeNotSet?: "\(UnlockMethod.noPasscodeSetup(hardware: hardware)) to use the lock."
        case .biometryNotEnrolled?: UnlockMethod.notEnrolledText(hardware: hardware)
        case .biometryLockout?: UnlockMethod.lockoutText(hardware: hardware)
        default: "Couldn’t unlock: \(error.localizedDescription)"
        }
    }
}
