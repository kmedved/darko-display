// Derived from Sill (github.com/Saffsanity/sill) Sources/SillHost/DarkenPolicy.swift at 16a7d44 (rules 3, 4, 6–9 and 11–15, its constants, Words and the watchdog's decisions; with PrivacyPolicy.swift's lockConfirm and locksForReal). Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display: public and Sendable, compiled on every platform (pure: Foundation only); the curtain is asked for by the one Viewer session (`set`, with its cursor choice and whether the peer may curtain) instead of counted sessions and HostConfig scopes; the windows come up in two steps, prepared at alpha 0, then shown only after the capture exclusion is confirmed (`requestExclusion` / `exclusionResult`, tokened; a refusal lifts with status unsupported), and a display change prepares new screens' windows first, then drops the old ones once the exclusion holds; the session's end waits liftGrace (5 s) for the Viewer to ask again, then, with "Lock This Mac When the Curtain Lifts", locks and lifts only once the lock shows (a lock refused, or not shown within lockConfirm + holdSlack, keeps the curtain dark and is asked again 5 s later, the spacing doubling to 60 s, until one shows or someone at the Mac takes it back; no gate that changes meanwhile and no peer that may not curtain lifts it; a lock reading still unknown locks too); a local unlock lifts for the rest of the session (takenBack), a remote Auto-Unlock keeps it dark; Esc pressed three times within 1.5 s lifts only with its off-by-default setting, and the ⌃⌥⌘⎋ hotkey lifts at once; screens are every display that mirrors no other (the mirror master, Glass Act's virtual display among them, included) but the per-window Aa stage; the state reported is darko-display's CURTAIN_STATE (status, flags, epoch, screens); the `.left` hint, the pointer's look and its renewal causes, the scope switches and the test hooks are left out; CGDisplayRestoreColorSyncSettings is never called and gamma never touched.
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// The Privacy Curtain: this Mac's screens black while a Viewer uses it, the Viewer's picture
/// unchanged. The rule, events in and actions out, the clock the caller's (seconds, monotonic).
///
/// Mechanism (the glue's, WindowCurtain): one black, opaque, borderless window per covered screen at
/// `windowLevel`, above everything but the lock screen. The order prevents a black flash on the Viewer:
/// the windows are made at alpha 0 (`prepare`), every curtain window is left out of the capture
/// (`requestExclusion`), and only once that is confirmed (`exclusionResult(ok: true)`) do they show
/// (`show`). `active` is reported only then. A refused exclusion orders them out (`lift`) and reports
/// `unsupported`. Gamma is never touched, and `CGDisplayRestoreColorSyncSettings()` is never called
/// (Sill found it can leave every gamma table at 0, a black screen).
///
/// - **Asked for** (`set`): the Viewer's switch, its cursor choice, and whether the peer may curtain (a
///   view-only key or an agent may not: `notAllowed`). With the Host's "Allow Privacy Curtain" off:
///   `disabledOnHost`. Without Screen Recording (the exclusion can be neither set nor checked):
///   `noPermission`.
/// - **The session's end** (`sessionEnded`): `liftPending`; the curtain stays up `liftGrace` (5 s) for
///   the Viewer to come back and ask again (`set(enabled: true)`), then lifts. With "Lock This Mac When
///   the Curtain Lifts" (on by default) it locks first (`lock`) and lifts only once the lock shows
///   (`screenLock(.locked)`: the lock screen is above `windowLevel`): an unlocked Mac is never left
///   behind it. A lock macOS refuses (`lockCall(ok: false)`), or one not shown within `lockConfirm` +
///   `holdSlack`, keeps it dark and is asked again `lockRetryDelay` later (5 s, doubling to 60 s), until
///   one shows or someone at the Mac takes it back (the ⌃⌥⌘⎋ hotkey, ⌃⌘Q, Esc ×3 with its setting) or
///   the Host quits. While the end is pending no gate that changes (the Host's switch, a permission, a
///   refused exclusion) lifts it, and a peer that may not curtain neither keeps nor lifts it; the
///   Viewer back, with a key that may, settles it (on: up for it; off: down at once, its choice).
/// - **Someone at the Mac** (`local`, events not posted by the Host itself: `own`): while up on an
///   unlocked Mac, a key or a click shows the hint and asks `lock` with "A Key or Click Here Locks This
///   Mac" on (at most once per `lockConfirm`); a lock that does not show within `lockConfirm`, or that
///   macOS cannot make, switches the hint to its ⌃⌘Q wording (`pass`) and asks no more until a lock
///   shows. A pointer move only shows the hint (at most once a second). Esc counts toward "Esc ×3 Lifts
///   the Curtain" (off by default: a passer-by could reveal the Viewer's work) when that is on, and is a
///   key otherwise.
/// - **The lock screen** (`screenLock`): it draws above `windowLevel`, so the curtain stays up under it
///   (`locked`). An unlock by someone at the Mac lifts it for the rest of the session (`takenBack`); an
///   unlock with the Host's own input at the lock screen within `remoteUnlockWindow` before it
///   (Auto-Unlock, `remoteInputAtLockScreen`) keeps it dark.
/// - **Escape hatches**: ⌃⌘Q (macOS's own lock); the ⌃⌥⌘⎋ hotkey (`escapeHatch`), which lifts at once
///   (`takenBack`); Esc ×3 with its setting.
/// - **Displays** (`displaysChanged`, `wake`): new screens' windows go in first (prepared, excluded,
///   shown), then the windows of screens that went are dropped, so no screen that can be covered is
///   left uncovered while the displays change. A wake re-applies the exclusion and renews the pointer.
/// - **Quitting** (`quit`): lift at once, synchronously, nothing after.
/// - **The pointer**: hidden while up on an unlocked Mac with the Viewer's cursor choice on; shown for
///   the lock screen, and before every lift.
public enum CurtainPolicy {
    // MARK: The constants

    /// The black windows' level: one above kCGAssistiveTechHighWindowLevel (1500), above everything Sill's
    /// probe G0 saw (Force Quit 996, volume 101, notifications and Spotlight 23, Mission Control 2–20), and
    /// below the lock screen (2001, 2004), so a person at the Mac always sees it.
    public static let windowLevel = 1501
    /// The black windows are opaque (G0 found no cost).
    public static let windowOpaque = true
    /// After the session ends, the curtain waits this long for the Viewer to ask again.
    public static let liftGrace: Double = 5
    /// How long a lock asked has to show in the lock reading.
    public static let lockConfirm: Double = 3
    /// A lift's lock not shown within `lockConfirm` + this after it was asked has failed (the curtain
    /// stays up, and the lock is asked again).
    public static let holdSlack: Double = 1
    /// A lift's lock refused or not shown is asked again this long after, the spacing doubling with each
    /// one that fails in a row, to `lockRetryMax`; never given up while the curtain waits to lift.
    public static let lockRetryInterval: Double = 5
    public static let lockRetryMax: Double = 60

    /// How long after the `failures`-th lift's lock in a row failed the next is asked: 5, 10, 20, 40,
    /// then 60 s.
    public static func lockRetryDelay(failures: Int) -> Double {
        let doublings = min(max(failures - 1, 0), 8)
        return min(lockRetryMax, lockRetryInterval * Double(1 << doublings))
    }
    /// The Host's own input at the lock screen this long before an unlock makes the unlock a remote one.
    public static let remoteUnlockWindow: Double = 10
    /// How long the hint shows after the curtain shows, and after the Mac's own keys or mouse are used.
    public static let hintFor: Double = 10
    /// The main actor's heartbeat while the curtain is up (CurtainWatchdog's beat).
    public static let beat: Double = 1
    /// The main thread unanswered this long while up ends the Host (its windows go with it).
    public static let hangLimit: Double = 10
    /// The Host opens itself again after such an end at most once in this long, so it is never a loop.
    public static let relaunchSpacing: Double = 600
    /// Esc pressed `escTripleCount` times within this long lifts the curtain (with its setting on).
    public static let escTripleWindow: Double = 1.5
    public static let escTripleCount = 3
    /// The glue's tick while something here waits on the clock (`State.pending`).
    public static let tick: Double = 0.5
    /// A DEBUG build's curtain: dark but see-through, so a developer is never locked out by a black
    /// screen they cannot see through.
    public static let debugAlpha = 0.85
    /// How long after the watchdog's end a launch still counts as its reopening.
    public static let reopenedWithin: Double = 60
    /// The Escape key's virtual key code.
    public static let escapeKeyCode = 53

    // MARK: Who curtains for real

    /// Whether this Host curtains for real: only inside the `.app` bundle, never under XCTest or with
    /// `--synthetic`. Everything else runs a dry run that only logs (flags.dryRun).
    public static func actsForReal(bundled: Bool, synthetic: Bool, underXCTest: Bool) -> Bool {
        bundled && !synthetic && !underXCTest
    }

    /// Whether this process is an XCTest (or Swift Testing) host.
    public static func underXCTest(environment: [String: String]) -> Bool {
        environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil
    }

    // MARK: Screens

    /// A display as the glue lists it (the online displays).
    public struct Display: Equatable, Sendable {
        public var id: UInt32
        /// CGDisplayMirrorsDisplay: the display this one mirrors (a mirror slave); nil when it mirrors none
        /// (kCGNullDirectDisplay), a mirror master included.
        public var mirrors: UInt32?
        public var width: Double
        public var height: Double
        public init(id: UInt32, mirrors: UInt32? = nil, width: Double, height: Double) {
            self.id = id; self.mirrors = mirrors; self.width = width; self.height = height
        }
    }

    /// The screens the curtain covers, in the order given: every display of some size that mirrors no
    /// other (a mirror slave shows its master's windows already), the mirror master included (Glass Act's
    /// virtual display, which the physical panels mirror), but never the per-window Aa stage display
    /// (`stage`), whose picture nobody at the Mac sees.
    public static func screens(_ displays: [Display], stage: UInt32?) -> [UInt32] {
        displays.filter { $0.mirrors == nil && $0.id != stage && $0.width > 0 && $0.height > 0 }.map(\.id)
    }

    // MARK: Someone at the Mac: which events

    /// A person's input on this Mac as the observer tells it: only its kind, never a key code or a
    /// character (but Escape's, for Esc ×3).
    public enum Local: Equatable, Sendable { case key, click, move, escape }

    /// The kind of an event (NSEvent.EventType's and CGEventType's number), nil for one that is none of
    /// these: a key down (10; Escape with `keyCode` 53); a mouse button down, left (1), right (3) or other
    /// (25); a pointer move (5), a drag (6, 7, 27) or a scroll (22), which only show the hint. A modifier
    /// alone (12), a key or button up and anything else count for nothing.
    public static func localKind(eventType: Int, keyCode: Int? = nil) -> Local? {
        switch eventType {
        case 10: return keyCode == escapeKeyCode ? .escape : .key
        case 1, 3, 25: return .click
        case 5, 6, 7, 27, 22: return .move
        default: return nil
        }
    }

    /// The event types the glue's observer asks NSEvent for (each `localKind` takes).
    public static let watchedEventTypes = [10, 1, 3, 25, 5, 6, 7, 27, 22]

    /// An event the Host posted itself (Glass Act's injected input runs in the Host's process), which
    /// never counts as a person's: its source is this very process (`kCGEventSourceUnixProcessID`).
    public static func ownEvent(sourcePID: Int64, ownPID: Int64) -> Bool { sourcePID == ownPID }

    // MARK: Inputs and outputs

    /// This Mac's console as the lock monitor reads it.
    public enum Reading: Equatable, Sendable { case unknown, unlocked, locked, offConsole }

    /// What the hint says: a key locks this Mac, or the way to use it here (⌃⌘Q).
    public enum Hint: Equatable, Sendable { case lock, pass }

    /// The state's status on the wire: darko-display's DarkoCurtainStatus raw values.
    public enum Status: UInt8, Equatable, Sendable, CaseIterable {
        case off = 0, active, noPermission, locked, unsupported, virtualDisplay, takenBack, disabledOnHost, notAllowed,
             liftPending
    }

    /// The state's flags on the wire: darko-display's DarkoCurtainFlags bits.
    public struct Flags: OptionSet, Equatable, Hashable, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        public static let cursorHidden = Flags(rawValue: 1 << 0)
        public static let cursorHideUnavailable = Flags(rawValue: 1 << 1)
        public static let localKeysUnobserved = Flags(rawValue: 1 << 2)
        public static let locksOnLocalInput = Flags(rawValue: 1 << 3)
        public static let locksOnLift = Flags(rawValue: 1 << 4)
        public static let dryRun = Flags(rawValue: 1 << 5)
        public static let recoveredByWatchdog = Flags(rawValue: 1 << 6)
    }

    /// CURTAIN_STATE without its seq (the session's).
    public struct Report: Equatable, Sendable {
        /// The black windows show (only once the exclusion is confirmed).
        public var active: Bool
        public var status: Status
        public var flags: Flags
        /// Counts raises.
        public var epoch: UInt16
        /// The screens covered while active.
        public var screens: UInt8
        public init(active: Bool, status: Status, flags: Flags, epoch: UInt16, screens: UInt8) {
            self.active = active; self.status = status; self.flags = flags; self.epoch = epoch; self.screens = screens
        }
    }

    /// The Host's own settings (its status menu).
    public struct Settings: Equatable, Sendable {
        /// "Allow Privacy Curtain".
        public var allowed: Bool
        /// "A Key or Click Here Locks This Mac".
        public var keysLock: Bool
        /// "Lock This Mac When the Curtain Lifts" (on by default).
        public var lockOnLift: Bool
        /// "Esc ×3 Lifts the Curtain" (off by default).
        public var escTriple: Bool
        public init(allowed: Bool = true, keysLock: Bool = true, lockOnLift: Bool = true, escTriple: Bool = false) {
            self.allowed = allowed; self.keysLock = keysLock; self.lockOnLift = lockOnLift; self.escTriple = escTriple
        }
    }

    /// What the Host can do here.
    public struct Environment: Equatable, Sendable {
        /// `actsForReal`: false is a dry run (flags.dryRun).
        public var actsForReal: Bool
        /// Screen Recording granted: without it the exclusion can be neither set nor checked.
        public var screenRecording: Bool
        /// Accessibility granted: without it local keys go unobserved (clicks still count).
        public var keysObservable: Bool
        /// The pointer-hiding private calls were found.
        public var cursorHideAvailable: Bool
        /// This launch follows a watchdog's end.
        public var recoveredByWatchdog: Bool
        /// A DEBUG build being traced by a debugger: a stopped process's black cannot be lifted, so no curtain.
        public var refusedUnderDebugger: Bool
        public init(actsForReal: Bool, screenRecording: Bool = true, keysObservable: Bool = true,
                    cursorHideAvailable: Bool = true, recoveredByWatchdog: Bool = false, refusedUnderDebugger: Bool = false) {
            self.actsForReal = actsForReal; self.screenRecording = screenRecording; self.keysObservable = keysObservable
            self.cursorHideAvailable = cursorHideAvailable; self.recoveredByWatchdog = recoveredByWatchdog
            self.refusedUnderDebugger = refusedUnderDebugger
        }
    }

    public enum Action: Equatable, Sendable {
        /// New black windows at alpha 0, ordered in on these screens (so the capture lists them).
        case prepare([UInt32])
        /// Leave every curtain window out of the capture, then answer `exclusionResult` with this token.
        case requestExclusion(token: UInt32)
        /// Every prepared window to full black (DEBUG: `debugAlpha`), now that the exclusion holds.
        case show
        /// The windows of screens that went, ordered out (after the new ones show).
        case drop([UInt32])
        /// Every window ordered out.
        case lift
        /// The pointer hidden (only once the black shows), or shown (before every lift, at the lock screen).
        case pointer(hidden: Bool)
        /// The hidden pointer hidden again now (a show and a hide in one turn), after a display change or a wake.
        case renewPointer
        /// Lock this Mac now (Glass Act's lock; a dry run only says it would). Answer with `lockCall`.
        case lock
        /// The hint's two lines on each black screen for this long.
        case hint(Hint, seconds: Double)
        /// The state to send the Viewer (CURTAIN_STATE): only when it changed.
        case state(Report)
        /// One log line.
        case line(String)
    }

    public enum Phase: Equatable, Sendable {
        /// No windows.
        case off
        /// Windows at alpha 0, the exclusion asked.
        case preparing
        /// The black shows.
        case up
    }

    // MARK: The state

    /// The rule's state, which the main actor owns (the glue). Every mutating call returns what to do,
    /// in order.
    public struct State: Equatable, Sendable {
        public private(set) var settings: Settings
        public private(set) var environment: Environment

        /// The Viewer asked for the curtain, its cursor choice, and whether the peer may.
        public private(set) var wanted = false
        public private(set) var hideCursor = true
        public private(set) var peerAllowed = true
        /// A session is connected.
        public private(set) var connected = false

        public private(set) var phase: Phase = .off
        /// The screens to cover now.
        public private(set) var screens: [UInt32] = []
        /// Glass Act's virtual display, when it is one of them (status virtualDisplay).
        public private(set) var virtualDisplay: UInt32?
        /// The screens with a window now (prepared or showing).
        public private(set) var covered: [UInt32] = []
        /// Windows to drop once the new ones show.
        public private(set) var pendingDrop: [UInt32] = []
        /// The exclusion asked last, and whether its answer is awaited.
        public private(set) var exclusionToken: UInt32 = 0
        public private(set) var awaitingExclusion = false
        /// The exclusion was refused: no curtain until the Viewer asks again or the session ends.
        public private(set) var unsupported = false

        /// The session ended while up: the lift waits `liftGrace` from then.
        public private(set) var waitingSince: Double?
        /// The grace ended with a lock asked: the lift waits for a lock to show, however long that takes.
        public private(set) var lockingSince: Double?
        /// The lift's lock asked last, its showing awaited (`lockConfirm` + `holdSlack` at most); nil while
        /// the next one waits its turn.
        public private(set) var liftLockAskedAt: Double?
        /// When the lift's lock is asked again, after one that was refused or did not show.
        public private(set) var liftLockRetryAt: Double?
        /// The lift's locks refused or not shown in a row: the retries' spacing.
        public private(set) var liftLockFailures = 0
        /// Someone at the Mac took it back (a local unlock, a hatch): down for the rest of the session.
        public private(set) var takenBack = false
        public private(set) var quitting = false
        public private(set) var mac: Reading = .unknown
        /// The Host's own input at the lock screen (Auto-Unlock).
        public private(set) var remoteInputAt: Double?
        /// A lock asked at a key, while its confirmation runs; and the last one asked.
        public private(set) var askedAt: Double?
        public private(set) var lastAsk: Double?
        /// The last lock asked at a key did not happen: the hint says ⌃⌘Q, and keys ask no more.
        public private(set) var keysPass = false
        public private(set) var hintUntil: Double?
        /// The Escapes within `escTripleWindow`.
        public private(set) var escapes: [Double] = []
        public private(set) var pointerHidden = false
        /// Counts raises (each first show).
        public private(set) var epoch: UInt16 = 0
        public private(set) var lastReport: Report?

        public init(settings: Settings = Settings(), environment: Environment) {
            self.settings = settings
            self.environment = environment
        }

        // MARK: Derived

        /// The curtain is to be up (or on its way up). While the session's end is pending it lifts only by
        /// that rule (the grace, then the lock) or when someone at the Mac takes it back: no other gate
        /// that changes meanwhile lifts it.
        public var wants: Bool {
            guard !takenBack, !quitting, !screens.isEmpty else { return false }
            if sessionEnding { return true }
            return settings.allowed && !environment.refusedUnderDebugger && environment.screenRecording && wanted && peerAllowed
                && !unsupported
        }

        /// The session's end is pending: its grace, or the lift's lock.
        public var sessionEnding: Bool { waitingSince != nil || lockingSince != nil }

        /// This Mac's lock screen shows (or its console is another user's): above the curtain's level.
        private var macLocked: Bool { mac == .locked || mac == .offConsole }

        /// The pointer hidden now: the black up on an unlocked Mac, with the Viewer's cursor choice on.
        public var shouldHidePointer: Bool {
            phase == .up && hideCursor && mac == .unlocked && environment.cursorHideAvailable
        }

        /// Something here waits on the clock: the glue ticks (`CurtainPolicy.tick`).
        public var pending: Bool { waitingSince != nil || lockingSince != nil || askedAt != nil }

        /// The hint's wording now.
        public var hint: Hint { settings.keysLock && !keysPass ? .lock : .pass }

        public var status: Status {
            if phase == .up {
                if sessionEnding { return .liftPending }
                if macLocked { return .locked }
                if let v = virtualDisplay, covered.contains(v) { return .virtualDisplay }
                return .active
            }
            if takenBack { return .takenBack }
            if !settings.allowed || environment.refusedUnderDebugger { return .disabledOnHost }
            if !peerAllowed { return .notAllowed }
            if wanted, !environment.screenRecording { return .noPermission }
            if wanted, unsupported { return .unsupported }
            return .off
        }

        public var flags: Flags {
            var f: Flags = []
            if pointerHidden { f.insert(.cursorHidden) }
            if !environment.cursorHideAvailable { f.insert(.cursorHideUnavailable) }
            if !environment.keysObservable { f.insert(.localKeysUnobserved) }
            if settings.keysLock, !keysPass { f.insert(.locksOnLocalInput) }
            if settings.lockOnLift { f.insert(.locksOnLift) }
            if !environment.actsForReal { f.insert(.dryRun) }
            if environment.recoveredByWatchdog { f.insert(.recoveredByWatchdog) }
            return f
        }

        public var report: Report {
            Report(active: phase == .up, status: status, flags: flags, epoch: epoch,
                   screens: phase == .up ? UInt8(min(255, covered.count)) : 0)
        }

        // MARK: Events

        /// The Viewer's CURTAIN_SET: its switch, its cursor choice, and whether this peer may curtain (the
        /// session's gate: a view-only key or an agent may not). On: the session's end waiting is over, and
        /// a refused exclusion is tried again. Off: down at once (the Viewer chose). A peer that may not
        /// curtain settles no session's end: that curtain lifts by its rule (the grace, then the lock).
        public mutating func set(enabled: Bool, hideCursor: Bool, peerAllowed: Bool, at now: Double) -> [Action] {
            guard !quitting else { return [] }
            self.peerAllowed = peerAllowed
            if peerAllowed || !sessionEnding {
                self.hideCursor = hideCursor
                wanted = enabled
                waitingSince = nil
                endLiftLock()
                if enabled { unsupported = false }
            }
            var out: [Action] = []
            if phase != .off, !wants { out.append(.line(Words.lifted)) }
            return out + settle(at: now)
        }

        /// A session began. The curtain it may find up (in its predecessor's grace) stays until it asks.
        public mutating func sessionBegan(at now: Double) -> [Action] {
            guard !quitting else { return [] }
            connected = true
            return settle(at: now)
        }

        /// The session ended: up, the curtain waits `liftGrace` for the Viewer to ask again (`liftPending`);
        /// otherwise nothing of the session is kept.
        public mutating func sessionEnded(at now: Double) -> [Action] {
            guard !quitting else { return [] }
            connected = false
            var out: [Action] = []
            if phase == .up, wants {
                if waitingSince == nil, lockingSince == nil {
                    waitingSince = now
                    out.append(.line(Words.sessionEnded))
                }
            } else {
                wanted = false
            }
            takenBack = false
            if phase != .up { unsupported = false }
            return out + settle(at: now)
        }

        /// The answer to `requestExclusion`: confirmed, the prepared windows show (and the old ones of a
        /// display change go); refused, every window goes and the status says `unsupported`. An answer to
        /// an older request is ignored.
        public mutating func exclusionResult(ok: Bool, token: UInt32, at now: Double) -> [Action] {
            guard !quitting, awaitingExclusion, token == exclusionToken, phase != .off else { return [] }
            awaitingExclusion = false
            guard ok else {
                unsupported = true
                // While the session's end is pending the curtain stays up (no Viewer's picture to spare).
                return [.line(sessionEnding ? Words.unsupportedHolding : Words.unsupported)] + settle(at: now)
            }
            var out: [Action] = [.show]
            if phase == .preparing {
                phase = .up
                epoch &+= 1
                out.append(.line(Words.dark(covered.count)))
                out += showHint(at: now)
            }
            if !pendingDrop.isEmpty {
                out.append(.drop(pendingDrop))
                covered.removeAll { pendingDrop.contains($0) }
                pendingDrop = []
            }
            if pointerHidden { out.append(.renewPointer) }
            return out + settle(at: now)
        }

        /// The screens to cover changed (a display added, removed, re-numbered, resized; Glass Act's
        /// virtual display made or gone). New screens' windows go in first (prepared, excluded, shown),
        /// then those of the screens that went are dropped.
        public mutating func displaysChanged(_ screens: [UInt32], virtualDisplay: UInt32? = nil, at now: Double) -> [Action] {
            resync(screens, virtualDisplay: virtualDisplay, reapply: false, at: now)
        }

        /// The Mac woke: the screens again (their IDs can renumber), the exclusion re-applied, the
        /// pointer's hide renewed; a session that ended during the sleep is past its grace at the tick.
        public mutating func wake(_ screens: [UInt32], virtualDisplay: UInt32? = nil, at now: Double) -> [Action] {
            resync(screens, virtualDisplay: virtualDisplay, reapply: true, at: now) + tick(at: now)
        }

        private mutating func resync(_ new: [UInt32], virtualDisplay: UInt32?, reapply: Bool, at now: Double) -> [Action] {
            screens = new
            self.virtualDisplay = virtualDisplay
            guard !quitting else { return [] }
            guard phase != .off, wants else { return settle(at: now) }
            var out: [Action] = []
            let added = new.filter { !covered.contains($0) }
            let removed = covered.filter { !new.contains($0) && !pendingDrop.contains($0) }
            if !added.isEmpty || reapply || phase == .preparing {
                if !added.isEmpty {
                    out.append(.prepare(added))
                    covered += added
                }
                pendingDrop += removed
                exclusionToken &+= 1
                awaitingExclusion = true
                out.append(.requestExclusion(token: exclusionToken))
            } else if !removed.isEmpty {
                out.append(.drop(removed))
                covered.removeAll { removed.contains($0) }
            }
            if pointerHidden { out.append(.renewPointer) }
            return out + settle(at: now)
        }

        /// The lock reading changed.
        public mutating func screenLock(_ reading: Reading, at now: Double) -> [Action] {
            let was = mac
            mac = reading
            guard !quitting, reading != was else { return [] }
            var out: [Action] = []
            if reading == .locked || reading == .offConsole {
                // A lock shows: one asked at a key is confirmed, and keys may lock again.
                askedAt = nil
                keysPass = false
                if lockingSince != nil {
                    // The lift's lock shows: the curtain lifts under the lock screen.
                    endLiftLock()
                    wanted = false
                    out.append(.line(Words.lockedThenLifted))
                }
            }
            if reading == .unlocked, was == .locked || was == .offConsole, phase != .off || wanted {
                if was == .locked, let at = remoteInputAt, now - at <= CurtainPolicy.remoteUnlockWindow {
                    out.append(.line(Words.remoteUnlock))
                } else if phase != .off {
                    takenBack = true
                    waitingSince = nil
                    endLiftLock()
                    out.append(.line(Words.takenBack))
                }
            }
            if reading == .unlocked { remoteInputAt = nil }
            return out + settle(at: now)
        }

        /// The Host posted input at the locked screen (Auto-Unlock typing the password): the unlock that
        /// follows within `remoteUnlockWindow` is the Viewer's, not someone's at the Mac.
        public mutating func remoteInputAtLockScreen(at now: Double) {
            guard mac == .locked else { return }
            remoteInputAt = now
        }

        /// A person's input on this Mac (the observer: its kind, and whether the Host posted it).
        public mutating func local(_ kind: Local, own: Bool, at now: Double) -> [Action] {
            guard !own, !quitting, phase == .up, mac == .unlocked else { return [] }
            if kind == .escape, settings.escTriple {
                escapes.removeAll { now - $0 >= CurtainPolicy.escTripleWindow }
                escapes.append(now)
                if escapes.count >= CurtainPolicy.escTripleCount {
                    escapes = []
                    takenBack = true
                    waitingSince = nil
                    endLiftLock()
                    return [.line(Words.escLifted)] + settle(at: now)
                }
                return showHint(at: now)
            }
            if kind != .move, settings.keysLock, !keysPass, lastAsk.map({ now - $0 >= CurtainPolicy.lockConfirm }) ?? true {
                lastAsk = now
                askedAt = now
                return [.line(Words.locking), .lock] + showHint(at: now) + reported()
            }
            // At most one hint a second while the pointer moves.
            if kind == .move, let until = hintUntil, until - now > CurtainPolicy.hintFor - 1 { return [] }
            return showHint(at: now)
        }

        /// The lock's answer (Glass Act's lock: whether macOS took it). Not taken: a lock asked at a key
        /// switches the hint to ⌃⌘Q; the lift's lock keeps the curtain dark and is asked again
        /// `lockRetryDelay` later (never a lift on an unlocked Mac). Taken: the reading decides.
        public mutating func lockCall(ok: Bool, at now: Double) -> [Action] {
            guard !ok, !quitting else { return [] }
            var out: [Action] = []
            if askedAt != nil {
                askedAt = nil
                keysPass = true
                out.append(.line(Words.couldNotLock))
                if phase == .up { out += showHint(at: now) }
            }
            if lockingSince != nil, liftLockAskedAt != nil {
                out += liftLockFailed(at: now, Words.couldNotLockHolding)
            }
            return out + settle(at: now)
        }

        /// The ⌃⌥⌘⎋ hotkey: lift at once, for the rest of the session.
        public mutating func escapeHatch(at now: Double) -> [Action] {
            guard !quitting, phase != .off || wanted else { return [] }
            takenBack = true
            waitingSince = nil
            endLiftLock()
            return [.line(Words.hatch)] + settle(at: now)
        }

        /// The Host's own settings changed (its status menu). Any change clears `takenBack` and `keysPass`.
        public mutating func configure(_ new: Settings, at now: Double) -> [Action] {
            guard new != settings else { return [] }
            settings = new
            takenBack = false
            keysPass = false
            if !new.escTriple { escapes = [] }
            guard !quitting else { return [] }
            return settle(at: now)
        }

        /// What the Host can do changed (a permission granted or revoked).
        public mutating func update(_ new: Environment, at now: Double) -> [Action] {
            guard new != environment else { return [] }
            environment = new
            guard !quitting else { return [] }
            return settle(at: now)
        }

        /// The glue's tick, while `pending`.
        public mutating func tick(at now: Double) -> [Action] {
            guard !quitting else { return [] }
            var out: [Action] = []
            if let asked = askedAt, now - asked >= CurtainPolicy.lockConfirm {
                askedAt = nil
                keysPass = true
                out.append(.line(Words.stillUnlocked))
                if phase == .up { out += showHint(at: now) }
            }
            if let since = waitingSince, now - since >= CurtainPolicy.liftGrace {
                waitingSince = nil
                // A reading still unknown is no lock shown: lock first all the same.
                if settings.lockOnLift, !macLocked {
                    lockingSince = now
                    out.append(.line(Words.lockingToLift))
                    out += askLiftLock(at: now)
                } else {
                    wanted = false
                    out.append(.line(Words.graceOver))
                }
            }
            if lockingSince != nil {
                if let asked = liftLockAskedAt, now - asked >= CurtainPolicy.lockConfirm + CurtainPolicy.holdSlack {
                    out += liftLockFailed(at: now, Words.lockNotShownHolding)
                } else if let retry = liftLockRetryAt, now >= retry {
                    out.append(.line(Words.lockingAgain(liftLockFailures + 1)))
                    out += askLiftLock(at: now)
                }
            }
            return out + settle(at: now)
        }

        /// The Host is quitting (Quit, a logout, a signal): lift at once, synchronously, nothing after.
        public mutating func quit(at now: Double) -> [Action] {
            guard !quitting else { return [] }
            quitting = true
            waitingSince = nil
            endLiftLock()
            askedAt = nil
            guard phase != .off else { return reported() }
            phase = .off
            covered = []
            pendingDrop = []
            awaitingExclusion = false
            hintUntil = nil
            return pointer() + [.lift, .line(Words.quitting)] + reported()
        }

        // MARK: Helpers

        /// The windows follow `wants`: on their way up (prepared, the exclusion asked), or the pointer
        /// shown, then down. The pointer follows the reading and the Viewer's choice; the state is
        /// reported when it changed.
        private mutating func settle(at now: Double) -> [Action] {
            var out: [Action] = []
            if wants {
                if phase == .off {
                    phase = .preparing
                    covered = screens
                    pendingDrop = []
                    exclusionToken &+= 1
                    awaitingExclusion = true
                    out += [.prepare(screens), .requestExclusion(token: exclusionToken)]
                }
            } else if phase != .off {
                let wasUp = phase == .up
                phase = .off
                covered = []
                pendingDrop = []
                awaitingExclusion = false
                hintUntil = nil
                escapes = []
                out += pointer()
                out.append(.lift)
                if wasUp { out.append(.line(Words.lit)) }
            }
            out += pointer()
            return out + reported()
        }

        /// The pointer follows `shouldHidePointer`.
        private mutating func pointer() -> [Action] {
            let want = shouldHidePointer
            guard want != pointerHidden else { return [] }
            pointerHidden = want
            return [.pointer(hidden: want)]
        }

        /// The lift's lock asked (again): its showing awaited.
        private mutating func askLiftLock(at now: Double) -> [Action] {
            liftLockAskedAt = now
            liftLockRetryAt = nil
            return [.lock]
        }

        /// The lift's lock was refused or did not show in time: the curtain stays up, and the lock is
        /// asked again `lockRetryDelay` later. `line` says so, with that delay.
        private mutating func liftLockFailed(at now: Double, _ line: (Double) -> String) -> [Action] {
            liftLockAskedAt = nil
            liftLockFailures += 1
            let delay = CurtainPolicy.lockRetryDelay(failures: liftLockFailures)
            liftLockRetryAt = now + delay
            return [.line(line(delay))]
        }

        /// The lift's lock is over: it showed, the Viewer came back, or someone at the Mac took it back.
        private mutating func endLiftLock() {
            lockingSince = nil
            liftLockAskedAt = nil
            liftLockRetryAt = nil
            liftLockFailures = 0
        }

        private mutating func showHint(at now: Double) -> [Action] {
            hintUntil = now + CurtainPolicy.hintFor
            return [.hint(hint, seconds: CurtainPolicy.hintFor)]
        }

        private mutating func reported() -> [Action] {
            let r = report
            guard r != lastReport else { return [] }
            lastReport = r
            return [.state(r)]
        }
    }

    // MARK: The watchdog's decisions

    /// The watchdog ends the Host only while armed (the curtain up), once the main thread has gone
    /// `hangLimit` without a beat.
    public static func watchdogFires(lastBeat: Double, now: Double, armed: Bool) -> Bool {
        armed && now - lastBeat >= hangLimit
    }

    /// The Host opens itself again after such an end unless it did less than `relaunchSpacing` ago.
    public static func reopens(lastReopen: Double?, now: Double) -> Bool {
        guard let lastReopen else { return true }
        return now - lastReopen >= relaunchSpacing || now < lastReopen
    }

    /// A launch that follows the watchdog's end (its record, written just before, at most
    /// `reopenedWithin` old): flags.recoveredByWatchdog, and a log line.
    public static func followsWatchdog(record: Double?, now: Double) -> Bool {
        guard let record else { return false }
        return now >= record && now - record <= reopenedWithin
    }

    /// How the watchdog opens the Host again: a new instance (`-n`, the stuck one is ending), in the
    /// background (`-g`), from its own bundle, never a bare binary; nil for anything that is not an app
    /// bundle.
    public static func reopenCommand(bundlePath: String) -> [String]? {
        guard bundlePath.hasSuffix(".app") else { return nil }
        return ["/usr/bin/open", "-n", "-g", bundlePath]
    }

    // MARK: Every word

    public enum Words {
        // The hint on each black screen (two lines). A click as well as a key: a secure text field and
        // Terminal's Secure Keyboard Entry withhold keys from every observer, never a click.
        public static func hintFirst(_ hint: Hint) -> String { "This Mac is in use from another device." }
        public static func hintSecond(_ hint: Hint) -> String {
            switch hint {
            case .lock: return "Press any key or click to lock it."
            case .pass: return "To use it here, press Control-Command-Q, then unlock it."
            }
        }

        // The log.
        public static func dark(_ screens: Int) -> String {
            "Curtain: this Mac’s screen is black while a Viewer is connected (\(screens) display\(screens == 1 ? "" : "s"))."
        }
        public static let lit = "Curtain: this Mac’s screen is lit again."
        public static let lifted = "Curtain: the Viewer lifted the curtain."
        public static let unsupported = "Curtain: the capture couldn’t leave the curtain out, so it stays down (the Viewer would see black)."
        public static let unsupportedHolding = "Curtain: the capture couldn’t leave the curtain out; it stays up all the same until this Mac locks (the session has ended)."
        public static let sessionEnded = "Curtain: the session ended; the curtain stays up 5 s in case the Viewer comes back."
        public static let graceOver = "Curtain: the Viewer didn’t come back."
        public static let lockingToLift = "Curtain: the Viewer didn’t come back; locking this Mac before the curtain lifts."
        public static let lockedThenLifted = "Curtain: this Mac is locked; the curtain lifts under the lock screen."
        public static func lockNotShownHolding(_ retryIn: Double) -> String {
            "Curtain: the lock didn’t show in time; the curtain stays up until this Mac locks (asked again in \(Int(retryIn)) s), or until someone here presses Control-Option-Command-Escape."
        }
        public static func couldNotLockHolding(_ retryIn: Double) -> String {
            "Curtain: couldn’t lock this Mac; the curtain stays up until it locks (asked again in \(Int(retryIn)) s), or until someone here presses Control-Option-Command-Escape."
        }
        public static func lockingAgain(_ attempt: Int) -> String {
            "Curtain: locking this Mac again before the curtain lifts (attempt \(attempt))."
        }
        public static let locking = "Curtain: locking this Mac: someone pressed a key or clicked on it."
        public static let couldNotLock = "Curtain: couldn’t lock this Mac; its screen now says to press Control-Command-Q."
        public static let stillUnlocked = "Curtain: this Mac still read unlocked 3 s after the lock; its screen now says to press Control-Command-Q."
        public static let takenBack = "Curtain: unlocked on this Mac itself; its screen stays lit for the rest of the session."
        public static let remoteUnlock = "Curtain: unlocked from the Viewer; this Mac’s screen stays black."
        public static let escLifted = "Curtain: Esc pressed three times on this Mac; the curtain lifts for the rest of the session."
        public static let hatch = "Curtain: Control-Option-Command-Escape on this Mac; the curtain lifts for the rest of the session."
        public static let quitting = "Curtain: Darko Host is quitting; this Mac’s screen is lit again."
        public static let watchdog = "Curtain: Darko Host’s main thread hasn’t answered for 10 s while this Mac’s screen was black; Darko Host quits so the screen isn’t left black, and opens again."
        public static let watchdogNoReopen = "Curtain: Darko Host’s main thread hasn’t answered for 10 s while this Mac’s screen was black; Darko Host quits so the screen isn’t left black, and doesn’t open again (it did less than 10 minutes ago)."
        public static let dryWatchdog = "Curtain (dry run): Darko Host’s main thread hasn’t answered for 10 s while the curtain was up; would quit and open again; nothing quits."
        public static let reopened = "Curtain: Darko Host opened again after it quit with this Mac’s screen black (its main thread had stopped answering)."
    }
}
