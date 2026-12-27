// DarkoEngine — Mac Auto-Unlock, the Host's half.
// Adapted from Duo Desktop patches/glassact-auto-unlock.patch (`postUnlockPassword`, `checkLockSoon`, the lock screen
// reading) at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes: a dedicated `UNLOCK_REQUEST` in `DARKO_EXT` (fixed size, redacted); the lock screen reading
// gains `onConsole`; typing waits on DuoDerived's `UnlockTypingGate` and is rate limited by `UnlockRateLimiter`
// (one attempt per lock epoch per key, a 15-minute cooldown after a wrong password, a hard stop after 2 wrong in a
// row, at most 3 in 10 minutes); refused outright for agents and view-only keys, off the console, without
// Accessibility, or with the Host's setting off. Never logs the password or its length.

#if os(macOS)
public import Foundation
import CoreGraphics
import DarkoCore
public import DuoDerived
import ApplicationServices
import Carbon
import IOKit.pwr_mgt

// MARK: - Reading the lock screen

/// What the Host can see of the lock screen, with no permission beyond what it has.
enum LockScreenProbe {
    /// The session dictionary (`CGSessionCopyCurrentDictionary`: locked, on console), the main display's sleep, and
    /// whether the password field holds the keyboard (secure keyboard entry on, or a `loginwindow` window at the
    /// shielding level on screen; owner name and layer only, never titles).
    static func read() -> UnlockLockScreen {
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

/// Unicode-string key events (independent of the Mac's keyboard layout), as Duo's `postUnlockPassword`: key-ups for
/// every modifier first, then chunks of at most 20 UTF-16 units (a surrogate pair never split), then Return (key 36).
enum CGEventPasswordTyper {
    /// ⌘ ⇧ ⌥ ⌃ (left and right): released first, so nothing held turns a character into a shortcut.
    static let modifierKeyCodes: [CGKeyCode] = [0x37, 0x36, 0x38, 0x3C, 0x3A, 0x3D, 0x3B, 0x3E]
    static let returnKeyCode: CGKeyCode = 36
    static let maxUnitsPerEvent = 20

    @MainActor
    static func type(password: [UInt8]) {
        var units = utf16(password)
        defer { wipe(&units) }
        for code in modifierKeyCodes { post(key: code, down: false) }
        units.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            for range in chunkRanges(buffer) {
                for down in [true, false] {
                    guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else { continue }
                    event.flags = []
                    event.keyboardSetUnicodeString(stringLength: range.count, unicodeString: base + range.lowerBound)
                    event.post(tap: .cghidEventTap)
                }
            }
        }
        post(key: returnKeyCode, down: true)
        post(key: returnKeyCode, down: false)
    }

    private static func post(key: CGKeyCode, down: Bool) {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down) else { return }
        event.flags = []
        event.post(tap: .cghidEventTap)
    }

    /// UTF-8 to UTF-16 without a `String` (which could not be wiped). Invalid input gives nothing.
    static func utf16(_ utf8: [UInt8]) -> [UInt16] {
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
    static func chunkRanges<C: RandomAccessCollection>(_ units: C, maxUnits: Int = maxUnitsPerEvent)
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
/// `lockState(for:)` is what the Host sends as `LOCK_STATE`; `handle(_:peer:stillAllowed:report:)` answers one
/// `UNLOCK_REQUEST`: refused without typing (`staleEpoch`, `notLocked`, `invalidPassword`, `unavailable`,
/// `rateLimited`, `busy`, `notReady`), or typed once the typing gate says the lock screen is ready (`typed`), then
/// `unlocked` as soon as the Mac unlocks, or `wrongPassword` if it hasn't after `judgedWrongAfter`. A Mac that unlocks
/// within `lateUnlockGrace` of the typing all the same (a slow lock screen) takes the miss back
/// (`UnlockRateLimiter.retractWrong`): a slow but correct password never costs a cooldown. Everything is checked again
/// right before typing (the gate may wait up to 5 s), and the caller's own `stillAllowed` at every step of the wait: a
/// session that ended or no longer may unlock types nothing. The password is wiped as soon as it is typed or refused.
@MainActor
public final class HostUnlockService {
    /// Everything the service reads or does on the Mac, injectable for tests.
    public struct Environment {
        /// The lock screen now (`LockScreenProbe.read`).
        var probe: @MainActor () -> UnlockLockScreen
        /// The Host's "Allow Darko Devices to Unlock This Mac" setting (default on).
        var settingEnabled: @MainActor () -> Bool
        /// `AXIsProcessTrusted()`: posting key events needs Accessibility.
        var accessibilityTrusted: @MainActor () -> Bool
        /// The Host's own view-only verdict for a peer (`agentAccess.admit(agentInput: false)`), besides
        /// `DarkoPeer.isViewOnly`.
        var isViewOnly: @MainActor (DarkoPeer) -> Bool = { _ in false }
        /// Types a password into the lock screen and presses Return (`CGEventPasswordTyper`). The bytes are valid,
        /// typable UTF-8 (`UnlockPasswordRules.isTypable`); the typer zeroes every buffer of its own once done.
        public var typer: @MainActor ([UInt8]) -> Void
        /// Wakes a sleeping display (`IOPMAssertionDeclareUserActivity`).
        var wakeDisplay: @MainActor () -> Void
        /// Monotonic seconds.
        var clock: @MainActor () -> TimeInterval
        /// Waits this many seconds.
        var sleep: @MainActor (Double) async -> Void
        /// Where the rate limiter keeps its one persisted counter.
        var defaults: UserDefaults

        /// The real Mac: `LockScreenProbe`, `AXIsProcessTrusted`, `CGEventPasswordTyper`, an IOKit user-activity
        /// assertion, the system uptime and `Task.sleep`.
        public static func live(settingEnabled: @escaping @MainActor () -> Bool,
                                isViewOnly: @escaping @MainActor (DarkoPeer) -> Bool) -> Environment {
            Environment(probe: { LockScreenProbe.read() }, settingEnabled: settingEnabled,
                        accessibilityTrusted: { AXIsProcessTrusted() }, isViewOnly: isViewOnly,
                        typer: { CGEventPasswordTyper.type(password: $0) },
                        wakeDisplay: { HostUnlockService.declareUserActivity() },
                        clock: { ProcessInfo.processInfo.systemUptime },
                        sleep: { seconds in try? await Task.sleep(for: .seconds(seconds)) }, defaults: .standard)
        }
    }

    /// A typed password that hasn't unlocked the Mac after this long (seconds) is judged wrong. Not Duo's 6 s: a Mac
    /// waking its displays, or with FileVault's or an MDM's own checks, can take longer to drop the lock screen after a
    /// correct password, and a slow unlock judged wrong cost a 15-minute cooldown and a strike.
    nonisolated static let judgedWrongAfter: Double = 12
    /// A Mac that unlocks this long after the typing, past that verdict, still takes it back (`lockChanged`).
    nonisolated static let lateUnlockGrace: Double = 30
    /// The lock screen is looked at this often after the typing.
    private static let settlePoll: Double = 0.25

    private let env: Environment
    private let limiter: UnlockRateLimiter
    /// Bumped at each lock (unlocked → locked); 0 until the Mac is first seen locked.
    private(set) var epoch: UInt16 = 0
    private(set) var inFlight = false
    private var lastLocked = false
    /// The Mac reported itself unlocked since the last typing.
    private var unlockNotified = false
    /// The last attempt judged wrong: its key, its lock epoch and when it was typed (`env.clock`).
    private var lastWrong: (key: String, epoch: UInt16, typedAt: TimeInterval)?

    public init(environment: Environment) {
        env = environment
        limiter = UnlockRateLimiter(defaults: environment.defaults, clock: environment.clock)
        refresh()
    }

    /// Wrong passwords in a row since the last unlock (the persisted hard-stop counter).
    var consecutiveWrong: Int { limiter.consecutiveWrong }

    /// The screen locked or unlocked (`ScreenLockMonitor`). An unlock ends the global run of wrong passwords and
    /// settles a typed attempt at once.
    func lockChanged(locked: Bool) {
        if !locked {
            unlockNotified = true
            limiter.observedUnlock()
            retractLateUnlock()
        }
        note(locked: locked)
    }

    /// The Mac unlocked in the epoch of the last attempt judged wrong, within `lateUnlockGrace` of its typing: the
    /// password was right, only slow. Takes the miss back.
    private func retractLateUnlock() {
        guard let wrong = lastWrong else { return }
        lastWrong = nil
        let now = env.clock()
        guard wrong.epoch == epoch, now >= wrong.typedAt, now - wrong.typedAt <= Self.lateUnlockGrace else { return }
        limiter.retractWrong(key: wrong.key)
    }

    /// Reads the lock screen, bumping the epoch on a new lock. Returns the reading.
    @discardableResult
    public func refresh() -> UnlockLockScreen {
        let screen = env.probe()
        // An unlock seen here first (the lock monitor off, or not yet told).
        if lastLocked, !screen.locked, screen.onConsole { retractLateUnlock() }
        note(locked: screen.locked && screen.onConsole)
        return screen
    }

    private func note(locked: Bool) {
        if locked, !lastLocked { epoch = epoch == .max ? 1 : epoch + 1 }
        lastLocked = locked
    }

    /// `LOCK_STATE` for `peer` now.
    func lockState(for peer: DarkoPeer) -> DarkoLockState {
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
    /// outcome). `stillAllowed`: the caller's own verdict (its session is still the live one, on a direct path, for a
    /// peer that may unlock), asked at each step of the typing gate's wait and right before typing; false, or the
    /// task cancelled, and nothing is typed (`unavailable`). Once typed, the attempt is settled whatever happens to
    /// the task (a cancelled wait never counts as a wrong password). The request's password is wiped before this
    /// returns.
    func handle(_ box: UnlockRequestBox, peer: DarkoPeer, stillAllowed: @MainActor () -> Bool = { true },
                report: @MainActor (DarkoUnlockResult) -> Void) async {
        defer { box.wipe() }
        let id = box.request.requestID, requestEpoch = box.request.epoch
        func answer(_ result: UnlockResultCode, retryAfter: UInt16 = 0) {
            report(DarkoUnlockResult(requestID: id, epoch: requestEpoch, result: result, retryAfterSec: retryAfter))
        }
        /// Why the password can't be typed as things stand now, and when to try again; nil: it can.
        func refusal(requireReady: Bool = false) -> (UnlockResultCode, retryAfter: UInt16)? {
            let screen = refresh()
            guard requestEpoch == epoch else { return (.staleEpoch, 0) }
            guard screen.locked, screen.onConsole else { return (.notLocked, 0) }
            guard UnlockPasswordRules.isTypable(box.request.password) else { return (.invalidPassword, 0) }
            switch unavailability(for: peer, screen: screen) {
            case (.none, _):
                return requireReady && (!screen.displayAwake || !screen.fieldReady) ? (.notReady, 0) : nil
            case let (.rateLimited, retry): return (.rateLimited, retry)
            default: return (.unavailable, 0)
            }
        }
        guard !inFlight else { return answer(.busy) }
        if let (result, retry) = refusal() { return answer(result, retryAfter: retry) }

        inFlight = true
        defer { inFlight = false }
        var gate = UnlockTypingGate(now: env.clock())
        waiting: while true {
            // The session ended or was replaced, or may no longer unlock, while the lock screen got ready.
            guard !Task.isCancelled, stillAllowed() else { return answer(.unavailable) }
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
        // All of it again at the moment of typing: the caller's session and path, the epoch (the Mac unlocked and
        // locked again, or another request typed), the lock screen, the setting, the peer and the rate limiter, any of
        // which may have changed while the gate waited.
        guard !Task.isCancelled, stillAllowed() else { return answer(.unavailable) }
        if let (result, retry) = refusal(requireReady: true) { return answer(result, retryAfter: retry) }
        limiter.recordTyped(key: peer.fingerprint, epoch: epoch)
        unlockNotified = false
        lastWrong = nil
        let typedAt = env.clock(), typedEpoch = epoch
        env.typer(box.request.password)
        box.wipe()
        answer(.typed)

        // Settled in a task of its own: a cancelled caller (its session ended) waits it out, so a wait cut short
        // never counts as a wrong password.
        let settle = Task { @MainActor in await self.unlockedAfterTyping() }
        if await settle.value {
            limiter.recordResult(.unlocked, key: peer.fingerprint)
            return answer(.unlocked)
        }
        limiter.recordResult(.wrongPassword, key: peer.fingerprint)
        lastWrong = (peer.fingerprint, typedEpoch, typedAt)
        answer(.wrongPassword, retryAfter: UInt16(UnlockRateLimiter.cooldownAfterWrong))
    }

    /// Whether the Mac unlocked within `judgedWrongAfter` of the typing, as soon as it has.
    private func unlockedAfterTyping() async -> Bool {
        var elapsed = 0.0
        while elapsed < Self.judgedWrongAfter {
            await env.sleep(Self.settlePoll)
            elapsed += Self.settlePoll
            if unlockNotified || !refresh().locked { return true }
        }
        return false
    }

    /// Wakes the display as a person's keypress would.
    private static func declareUserActivity() {
        var id: IOPMAssertionID = 0
        _ = IOPMAssertionDeclareUserActivity("Darko unlock" as CFString, kIOPMUserActiveLocal, &id)
    }
}

/// One `UNLOCK_REQUEST`, held by reference so exactly one copy of the password exists while it waits for the main
/// actor, and `wipe()` zeroes that copy in place. Prints as `<redacted>`.
final class UnlockRequestBox: @unchecked Sendable, CustomStringConvertible {   // confined: engine queue, then main
    private(set) var request: DarkoUnlockRequest

    init(_ request: consuming DarkoUnlockRequest) {
        self.request = request
    }

    func wipe() {
        request.zeroize()
    }

    var description: String { "<redacted>" }
}
#endif
