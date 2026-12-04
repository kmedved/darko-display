// DarkoEngine — Mac Auto-Unlock, the Host's half (extras blueprint §2.3–§2.4).
// Adapted from Duo Desktop patches/glassact-auto-unlock.patch (`postUnlockPassword`, `checkLockSoon`, the lock screen
// reading) at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes: a dedicated `UNLOCK_REQUEST` in `DARKO_EXT` (fixed size, redacted); the lock screen reading
// gains `onConsole`; typing waits on DuoDerived's `UnlockTypingGate` and is rate limited by `UnlockRateLimiter`
// (one attempt per lock epoch per key, a 15-minute cooldown after a wrong password, a hard stop after 2 wrong in a
// row, at most 3 in 10 minutes); refused outright for agents and view-only keys, off the console, without
// Accessibility, or with the Host's setting off. Never logs the password or its length.

#if os(macOS)
public import Foundation
public import CoreGraphics
public import DarkoCore
public import DuoDerived
import ApplicationServices
import Carbon
import IOKit.pwr_mgt

// MARK: - Reading the lock screen

/// What the Host can see of the lock screen, with no permission beyond what it has.
public enum LockScreenProbe {
    /// The session dictionary (`CGSessionCopyCurrentDictionary`: locked, on console), the main display's sleep, and
    /// whether the password field holds the keyboard (secure keyboard entry on, or a `loginwindow` window at the
    /// shielding level on screen; owner name and layer only, never titles).
    public static func read() -> UnlockLockScreen {
        let dict = CGSessionCopyCurrentDictionary() as? [String: Any]
        // `kCGSessionOnConsoleKey`'s value (a CFSTR macro), read as `ScreenLockMonitor` reads it.
        let onConsole = (dict?["kCGSSessionOnConsoleKey"] as? NSNumber)?.boolValue
        let screenIsLocked: Bool? = dict?["CGSSessionScreenIsLocked"].map { ($0 as? NSNumber)?.boolValue ?? true }
        let locked = dict == nil || screenIsLocked == true
        let awake = CGDisplayIsAsleep(CGMainDisplayID()) == 0
        let field = IsSecureEventInputEnabled() || loginWindowShieldOnScreen()
        return UnlockLockScreen(locked: locked, onConsole: onConsole == true, displayAwake: awake, fieldReady: field)
    }

    /// A window of `loginwindow` at or above the shielding window level is on screen.
    static func loginWindowShieldOnScreen() -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        let shield = Int(CGShieldingWindowLevel())
        return list.contains { info in
            (info[kCGWindowOwnerName as String] as? String) == "loginwindow"
                && ((info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? Int.min) >= shield
        }
    }
}

// MARK: - Typing

/// Types a password into the lock screen and presses Return. The bytes are valid, typable UTF-8
/// (`UnlockPasswordRules.isTypable`); the typer zeroes every buffer of its own once done.
public protocol UnlockPasswordTyping: AnyObject {
    @MainActor func type(password: [UInt8])
}

/// Unicode-string key events (independent of the Mac's keyboard layout), as Duo's `postUnlockPassword`: key-ups for
/// every modifier first, then chunks of at most 20 UTF-16 units (a surrogate pair never split), then Return (key 36).
public final class CGEventPasswordTyper: UnlockPasswordTyping {
    /// ⌘ ⇧ ⌥ ⌃ (left and right): released first, so nothing held turns a character into a shortcut.
    public static let modifierKeyCodes: [CGKeyCode] = [0x37, 0x36, 0x38, 0x3C, 0x3A, 0x3D, 0x3B, 0x3E]
    public static let returnKeyCode: CGKeyCode = 36
    public static let maxUnitsPerEvent = 20

    public init() {}

    @MainActor
    public func type(password: [UInt8]) {
        var units = Self.utf16(password)
        defer { Self.wipe(&units) }
        for code in Self.modifierKeyCodes { post(key: code, down: false) }
        units.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            for range in Self.chunkRanges(buffer) {
                for down in [true, false] {
                    guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else { continue }
                    event.flags = []
                    event.keyboardSetUnicodeString(stringLength: range.count, unicodeString: base + range.lowerBound)
                    event.post(tap: .cghidEventTap)
                }
            }
        }
        post(key: Self.returnKeyCode, down: true)
        post(key: Self.returnKeyCode, down: false)
    }

    private func post(key: CGKeyCode, down: Bool) {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down) else { return }
        event.flags = []
        event.post(tap: .cghidEventTap)
    }

    /// UTF-8 to UTF-16 without a `String` (which could not be wiped). Invalid input gives nothing.
    public static func utf16(_ utf8: [UInt8]) -> [UInt16] {
        var out: [UInt16] = []
        out.reserveCapacity(utf8.count)
        var input = utf8.makeIterator()
        var decoder = Unicode.UTF8()
        while true {
            switch decoder.decode(&input) {
            case let .scalarValue(scalar):
                UTF16.encode(scalar) { out.append($0) }
            case .emptyInput:
                return out
            case .error:
                wipe(&out)
                return []
            }
        }
    }

    /// The UTF-16 ranges each key event carries: at most `maxUnits` units, never ending between a surrogate pair.
    /// Reads `units` in place (no copy of the password is made).
    public static func chunkRanges<C: RandomAccessCollection>(_ units: C, maxUnits: Int = maxUnitsPerEvent)
        -> [Range<Int>] where C.Element == UInt16, C.Index == Int {
        var out: [Range<Int>] = []
        var start = units.startIndex
        let count = units.endIndex
        while start < count {
            var end = min(start + max(maxUnits, 2), count)
            if end < count, UTF16.isLeadSurrogate(units[end - 1]) { end -= 1 }
            out.append(start ..< end)
            start = end
        }
        return out
    }

    static func wipe(_ units: inout [UInt16]) {
        units.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress { _ = memset_s(base, raw.count, 0, raw.count) }
        }
        units.removeAll()
    }
}

// MARK: - The service

/// The Host's Auto-Unlock, across sessions (the lock epoch and the rate limits outlive a connection). Main actor.
///
/// `lockState(for:)` is what the Host sends as `LOCK_STATE`; `handle(_:peer:report:)` answers one
/// `UNLOCK_REQUEST`: refused without typing (`staleEpoch`, `notLocked`, `invalidPassword`, `unavailable`,
/// `rateLimited`, `busy`, `notReady`), or typed once the typing gate says the lock screen is ready (`typed`), then
/// `unlocked` as soon as the Mac unlocks (checked at 1, 3 and 6 s, and on `lockChanged(false)`) or `wrongPassword`
/// at 6 s. The password is wiped as soon as it is typed or refused.
@MainActor
public final class HostUnlockService {
    /// Everything the service reads or does on the Mac, injectable for tests.
    public struct Environment {
        /// The lock screen now (`LockScreenProbe.read`).
        public var probe: @MainActor () -> UnlockLockScreen
        /// The Host's "Allow Darko Devices to Unlock This Mac" setting (default on).
        public var settingEnabled: @MainActor () -> Bool
        /// `AXIsProcessTrusted()`: posting key events needs Accessibility.
        public var accessibilityTrusted: @MainActor () -> Bool
        /// The Host's own view-only verdict for a peer (`agentAccess.admit(agentInput: false)`), besides
        /// `DarkoPeer.isViewOnly`.
        public var isViewOnly: @MainActor (DarkoPeer) -> Bool
        public var typer: any UnlockPasswordTyping
        /// Wakes a sleeping display (`IOPMAssertionDeclareUserActivity`).
        public var wakeDisplay: @MainActor () -> Void
        /// Monotonic seconds.
        public var clock: @MainActor () -> TimeInterval
        /// Waits this many seconds.
        public var sleep: @MainActor (Double) async -> Void
        /// Where the rate limiter keeps its one persisted counter.
        public var defaults: UserDefaults

        public init(probe: @escaping @MainActor () -> UnlockLockScreen,
                    settingEnabled: @escaping @MainActor () -> Bool,
                    accessibilityTrusted: @escaping @MainActor () -> Bool,
                    isViewOnly: @escaping @MainActor (DarkoPeer) -> Bool = { _ in false },
                    typer: any UnlockPasswordTyping,
                    wakeDisplay: @escaping @MainActor () -> Void,
                    clock: @escaping @MainActor () -> TimeInterval,
                    sleep: @escaping @MainActor (Double) async -> Void,
                    defaults: UserDefaults = .standard) {
            self.probe = probe
            self.settingEnabled = settingEnabled
            self.accessibilityTrusted = accessibilityTrusted
            self.isViewOnly = isViewOnly
            self.typer = typer
            self.wakeDisplay = wakeDisplay
            self.clock = clock
            self.sleep = sleep
            self.defaults = defaults
        }

        /// The real Mac: `LockScreenProbe`, `AXIsProcessTrusted`, `CGEventPasswordTyper`, an IOKit user-activity
        /// assertion, the system uptime and `Task.sleep`.
        public static func live(settingEnabled: @escaping @MainActor () -> Bool,
                                isViewOnly: @escaping @MainActor (DarkoPeer) -> Bool = { _ in false },
                                defaults: UserDefaults = .standard) -> Environment {
            Environment(probe: { LockScreenProbe.read() }, settingEnabled: settingEnabled,
                        accessibilityTrusted: { AXIsProcessTrusted() }, isViewOnly: isViewOnly,
                        typer: CGEventPasswordTyper(), wakeDisplay: { HostUnlockService.declareUserActivity() },
                        clock: { ProcessInfo.processInfo.systemUptime },
                        sleep: { seconds in try? await Task.sleep(for: .seconds(seconds)) }, defaults: defaults)
        }
    }

    /// When the Host checks whether the typed password unlocked the Mac (seconds after typing).
    public static let checkMarks: [Double] = [1, 3, 6]
    /// The unlock notification is looked for this often between the checks.
    public static let notificationPoll: Double = 0.25

    public struct Counters: Equatable, Sendable {
        public var requests = 0
        public var typed = 0
        public var unlocked = 0
        public var wrong = 0
        public var refused = 0
    }

    private let env: Environment
    private let limiter: UnlockRateLimiter
    /// Bumped at each lock (unlocked → locked); 0 until the Mac is first seen locked.
    public private(set) var epoch: UInt16 = 0
    public private(set) var inFlight = false
    public private(set) var counters = Counters()
    private var lastLocked = false
    /// The Mac reported itself unlocked since the last typing.
    private var unlockNotified = false

    public init(environment: Environment) {
        env = environment
        limiter = UnlockRateLimiter(defaults: environment.defaults, clock: environment.clock)
        refresh()
    }

    /// Wrong passwords in a row since the last unlock (the persisted hard-stop counter).
    public var consecutiveWrong: Int { limiter.consecutiveWrong }

    /// The screen locked or unlocked (`ScreenLockMonitor`). An unlock ends the global run of wrong passwords and
    /// settles a typed attempt at once.
    public func lockChanged(locked: Bool) {
        if !locked {
            unlockNotified = true
            limiter.observedUnlock()
        }
        note(locked: locked)
    }

    /// Reads the lock screen, bumping the epoch on a new lock. Returns the reading.
    @discardableResult
    public func refresh() -> UnlockLockScreen {
        let screen = env.probe()
        note(locked: screen.locked && screen.onConsole)
        return screen
    }

    private func note(locked: Bool) {
        if locked, !lastLocked { epoch = epoch == .max ? 1 : epoch + 1 }
        lastLocked = locked
    }

    /// `LOCK_STATE` for `peer` now.
    public func lockState(for peer: DarkoPeer) -> DarkoLockState {
        let screen = refresh()
        let state: LockScreenState
        if !screen.onConsole {
            state = .offConsole
        } else if !screen.locked {
            state = .unlocked
        } else {
            state = screen.displayAwake && screen.fieldReady ? .lockedReady : .locked
        }
        let (reason, retry) = unavailability(for: peer, screen: screen)
        return DarkoLockState(epoch: epoch, state: state, canUnlock: reason == .none, reason: reason,
                              retryAfterSec: retry)
    }

    /// Why `peer` can't have the password typed now (`.none`: it can), and when to try again.
    private func unavailability(for peer: DarkoPeer,
                                screen: UnlockLockScreen) -> (UnlockUnavailableReason, UInt16) {
        if !env.settingEnabled() { return (.disabledOnHost, 0) }
        if !env.accessibilityTrusted() { return (.noAccessibility, 0) }
        if peer.isAgent { return (.agent, 0) }
        if peer.isViewOnly || env.isViewOnly(peer) { return (.viewOnly, 0) }
        if !screen.onConsole { return (.offConsole, 0) }
        let verdict = limiter.check(key: peer.fingerprint, epoch: epoch)
        if !verdict.isAllowed { return (.rateLimited, verdict.retryAfterSec) }
        return (.none, 0)
    }

    /// One `UNLOCK_REQUEST` from `peer`. `report` gets each `UNLOCK_RESULT`, in order (an interim `typed`, then the
    /// outcome). The request's password is wiped before this returns.
    public func handle(_ box: UnlockRequestBox, peer: DarkoPeer, report: @MainActor (DarkoUnlockResult) -> Void) async {
        defer { box.wipe() }
        counters.requests += 1
        let id = box.request.requestID, requestEpoch = box.request.epoch
        func answer(_ result: UnlockResultCode, retryAfter: UInt16 = 0) {
            if !result.somethingWasTyped { counters.refused += 1 }
            report(DarkoUnlockResult(requestID: id, epoch: requestEpoch, result: result, retryAfterSec: retryAfter))
        }
        guard !inFlight else { return answer(.busy) }
        let screen = refresh()
        guard requestEpoch == epoch else { return answer(.staleEpoch) }
        guard screen.locked, screen.onConsole else { return answer(.notLocked) }
        guard UnlockPasswordRules.isTypable(box.request.password) else { return answer(.invalidPassword) }
        switch unavailability(for: peer, screen: screen) {
        case (.none, _): break
        case let (.rateLimited, retry): return answer(.rateLimited, retryAfter: retry)
        case (.offConsole, _): return answer(.notLocked)
        default: return answer(.unavailable)
        }

        inFlight = true
        defer { inFlight = false }
        var gate = UnlockTypingGate(now: env.clock())
        waiting: while true {
            switch gate.step(now: env.clock(), env.probe()) {
            case .wait:
                await env.sleep(UnlockTypingGate.interval)
            case .wakeDisplay:
                env.wakeDisplay()
                await env.sleep(UnlockTypingGate.interval)
            case .type:
                break waiting
            case .notLocked, .finished:
                return answer(.notLocked)
            case .notReady:
                return answer(.notReady)
            }
        }
        // Still allowed at the moment of typing (the epoch moved on, or another request typed, while waiting).
        guard epoch == requestEpoch else { return answer(.staleEpoch) }
        let verdict = limiter.check(key: peer.fingerprint, epoch: epoch)
        guard verdict.isAllowed else { return answer(.rateLimited, retryAfter: verdict.retryAfterSec) }
        limiter.recordTyped(key: peer.fingerprint, epoch: epoch)
        unlockNotified = false
        counters.typed += 1
        env.typer.type(password: box.request.password)
        box.wipe()
        answer(.typed)

        var elapsed = 0.0
        for mark in Self.checkMarks {
            while elapsed < mark {
                let step = min(Self.notificationPoll, mark - elapsed)
                await env.sleep(step)
                elapsed += step
                if unlockNotified { break }
            }
            if unlockNotified || !refresh().locked {
                limiter.recordResult(.unlocked, key: peer.fingerprint)
                counters.unlocked += 1
                return answer(.unlocked)
            }
        }
        limiter.recordResult(.wrongPassword, key: peer.fingerprint)
        counters.wrong += 1
        answer(.wrongPassword, retryAfter: UInt16(UnlockRateLimiter.cooldownAfterWrong))
    }

    /// Wakes the display as a person's keypress would.
    public static func declareUserActivity() {
        var id: IOPMAssertionID = 0
        _ = IOPMAssertionDeclareUserActivity("Darko unlock" as CFString, kIOPMUserActiveLocal, &id)
    }
}

/// One `UNLOCK_REQUEST`, held by reference so exactly one copy of the password exists while it waits for the main
/// actor, and `wipe()` zeroes that copy in place. Prints as `<redacted>`.
public final class UnlockRequestBox: @unchecked Sendable, CustomStringConvertible {   // confined: engine queue, then main
    public private(set) var request: DarkoUnlockRequest

    public init(_ request: consuming DarkoUnlockRequest) {
        self.request = request
    }

    public func wipe() {
        request.zeroize()
    }

    public var description: String { "<redacted>" }
}
#endif
