// Derived from Sill (github.com/Saffsanity/sill) Sources/SillHost/VirtualStage.swift at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display.
// SPDX-License-Identifier: Apache-2.0

#if os(macOS)
public import CoreGraphics
import Foundation

/// One extended display made for the stage by the app's glue (`StageDisplayProviding`).
@MainActor
public protocol StageDisplay: AnyObject {
    var displayID: CGDirectDisplayID { get }
    var widthPoints: Int { get }
    var heightPoints: Int { get }
}

/// Where the stage's display comes from: the app's glue over Glass Act's `VirtualDisplay`, so this package
/// never depends on GlassAct. The display must be an **extended** one, never mirrored.
@MainActor
public protocol StageDisplayProviding: AnyObject {
    /// The CGVirtualDisplay SPI is present (`VirtualDisplay.isAvailable`).
    var isAvailable: Bool { get }
    /// Glass Act's own virtual display exists (`HostCaptureTarget.virtualDisplayID != nil`): its
    /// `mirror(true)` mirrors every other online display, a stage included, so there is no stage then.
    var hostVirtualDisplayActive: Bool { get }
    /// Makes an extended display of `widthPoints`×`heightPoints` at `scale` (1 or 2); nil when it
    /// cannot.
    func makeStageDisplay(widthPoints: Int, heightPoints: Int, scale: Int) -> (any StageDisplay)?
    /// Waits (at most `timeout` seconds) for the display to be online in its mode; false when it never
    /// came up.
    func waitUntilOnline(_ display: any StageDisplay, timeout: Double) async -> Bool
    /// The display still exists (the window server can tear one down on sleep or display arbitration).
    func isAlive(_ display: any StageDisplay) -> Bool
    /// Removes it (the last reference to the `VirtualDisplay` goes).
    func removeStageDisplay(_ display: any StageDisplay)
}

/// The stage for per-window Aa: the one owner of the window moved onto an extended virtual display of
/// its own, and of that display.
///
/// Why: macOS stops repainting a window that is fully covered, so a streamed window buried on the Mac
/// froze on the device, and an in-place resize changes the Mac's own layout. A window alone on its own
/// display is never covered and leaves the Mac's layout alone. AX position and size writes do not raise or
/// focus anything, and Glass Act's single-window capture follows the window.
///
/// Geometry: the display is sized to an *envelope* (VirtualDisplaySize) and reused as long as the
/// wanted window fits, so a rotation or an Aa step only re-places the window.
///
/// Main actor throughout. The teardowns (`releaseWindow`, `release`) are synchronous, so Quit and the
/// signal handler can run them at any main-actor suspension point.
@MainActor
public final class WindowStage<S: WindowAaSystem> {
    /// Every way staging can fail. Each but `fullScreen` is a reason to fall back to in-place Aa.
    public enum Failure: Error, Equatable, CustomStringConvertible {
        case disabled(String)
        /// No CGVirtualDisplay SPI.
        case unavailable
        /// Glass Act's own (mirroring) virtual display exists.
        case hostVirtualDisplay
        case accessibilityOff
        /// The window is in a full-screen Space: it refuses moves and sizes.
        case fullScreen
        case displayCreate
        case neverOnline
        case moveRefused(WindowRestore.Write)
        case notOnDisplay(CGRect)
        case windowMissing
        /// This Mac read locked as the display was about to be made: no display is made while locked.
        case locked
        /// The window's way back could not be written to the ledger (WindowLedgerStore): nothing moved.
        case ledgerUnwritable

        public var description: String {
            switch self {
            case .disabled(let why): return "stage disabled: \(why)"
            case .unavailable: return "unavailable (no CGVirtualDisplay on this Mac)"
            case .hostVirtualDisplay: return "hostVirtualDisplay (the Host's own virtual display mirrors every display)"
            case .accessibilityOff: return "accessibilityOff (Accessibility permission is needed to move the window)"
            case .fullScreen: return "fullScreen (the window is in a full-screen Space)"
            case .displayCreate: return "displayCreate (the display could not be made)"
            case .neverOnline: return "neverOnline (the stage display never came up)"
            case .moveRefused(let w): return "moveRefused (\(w))"
            case .notOnDisplay(let r): return "notOnDisplay (the window stayed at \(WindowRestore.text(r)))"
            case .windowMissing: return "windowMissing (the window vanished while being staged)"
            case .locked: return "locked (this Mac is locked: no virtual display is made)"
            case .ledgerUnwritable: return "ledgerUnwritable (the window's way back couldn't be written to the window ledger)"
            }
        }
    }

    /// The window the stage sent home (`releaseWindow`): whether it went through, and enough to try
    /// again (`WindowAaResizer`'s pending restores).
    public struct Released {
        public let windowID: CGWindowID
        public let handle: S.W
        /// Its way home, and the stage's sizes (`WindowLedgerRecoveryRule.stagedDecision`).
        public let record: WindowRestore.Record
        public let done: Bool
    }

    struct Staged {
        let windowID: CGWindowID
        let handle: S.W
        var originalFrame: CGRect
        let name: String
    }

    // MARK: State

    public let system: S
    public let provider: any StageDisplayProviding
    public let store: WindowLedgerStore
    private let log: @MainActor (String) -> Void

    /// The stage's display while it exists.
    public private(set) var display: (any StageDisplay)?
    private var displayScale = 2
    private(set) var placement: Staged?
    /// The rectangle last asked of the window (global points, fitted into the display's usable area) and the
    /// size it took there. See `prepare` step (6).
    private var placed: (asked: CGRect, size: CGSize)?
    /// Height of the menu bar macOS draws on the stage display. A guess until measured after the first
    /// display comes up, then cached.
    private var menuInset: CGFloat = 24
    private var insetMeasured = false
    /// Set when staging must not be attempted again this run (repeated creation failures).
    private(set) var disabledReason: String?
    private var creationFailures = 0
    /// Where the Mac cursor was before the Host first drove it onto the stage display.
    private var cursorBefore: CGPoint?
    /// The window `releaseWindow` last sent home: the window list shows an AX move only once the app
    /// has committed it, so the eviction scan right after a switch asks this element instead.
    private var lastReleased: (windowID: CGWindowID, handle: S.W)?
    /// The window `releaseWindow` last sent home, and the display it left: `releaseHome` removes that
    /// display only once the window server shows the window off it (StageRelease).
    private var homeward: (placement: Staged, from: CGDirectDisplayID?)?
    private var afterLook: Task<Void, Never>?
    /// Windows `prepare` sent home itself (a failure undone, the display made again) whose put did not go
    /// through (a busy app's AX timeout): the orchestrator takes them (`takeUnsettled`) and tries again,
    /// so their way home is never lost.
    private var unsettled: [Released] = []

    /// Called just before the stage warps the cursor home (`releaseWindow`): that motion is the
    /// Host's, not the Mac's user taking over the pointer.
    public var onWarp: (() -> Void)?
    /// While locked or off the console no display is made and the cursor, the lock screen's or another
    /// user's then, is never warped.
    var isLocked: () -> Bool
    /// A window streaming again in place (fitted by the orchestrator) is not put back by the look after
    /// a removal.
    public var isWindowBusy: ((CGWindowID) -> Bool)?

    public init(system: S, provider: any StageDisplayProviding, store: WindowLedgerStore,
                log: @escaping @MainActor (String) -> Void = { _ in }) {
        self.system = system
        self.provider = provider
        self.store = store
        self.log = log
        isLocked = { system.isScreenLocked() }
    }

    public var stagedWindowID: CGWindowID? { placement?.windowID }
    public var displayID: CGDirectDisplayID? { display?.displayID }

    /// The windows `prepare` sent home whose put did not go through, handed over once (the orchestrator
    /// keeps them pending).
    func takeUnsettled() -> [Released] {
        defer { unsettled = [] }
        return unsettled
    }

    /// `releaseWindow` from inside `prepare`, whose caller cannot see the result: a put that did not go
    /// through is kept (`unsettled`).
    private func releaseKeepingUnsettled() {
        guard let released = releaseWindow(), !released.done else { return }
        unsettled.removeAll { $0.windowID == released.windowID }
        unsettled.append(released)
    }

    /// The staged window's handle when it is `windowID`.
    func handle(of windowID: CGWindowID) -> S.W? {
        placement?.windowID == windowID ? placement?.handle : nil
    }

    /// How much of `rect` lies inside `area`, 0…1.
    private static func fraction(of rect: CGRect, inside area: CGRect) -> CGFloat {
        let i = rect.intersection(area)
        guard !i.isNull, rect.width > 0, rect.height > 0 else { return 0 }
        return (i.width * i.height) / (rect.width * rect.height)
    }

    private func ms(since t: Double) -> Int { Int((system.now() - t) * 1000) }

    // MARK: Staging

    /// Puts window `windowID` (its handle `handle`) on the stage display at `wanted` points (making or
    /// growing the display to `envelope` if needed). Fails fast before touching anything if
    /// Accessibility is off, the stage cannot exist, or the window is full screen; every later failure
    /// undoes what it did (window restored) so the orchestrator can fall back to in-place Aa. `home`:
    /// the way home for a window the orchestrator had sized in place (WindowRestore.stageHome), not the
    /// size the device gave it; nil takes the window's frame as it is found. Only a window not already
    /// staged takes it. Returns the window's frame on the stage display, as the window server lists it.
    public func prepare(windowID: CGWindowID, handle: S.W, wanted: CGSize, envelope: CGSize,
                        home: CGRect? = nil) async throws(Failure) -> CGRect {
        // (1) A run-level decision already made, and the stage's own preconditions.
        if let why = disabledReason { throw .disabled(why) }
        guard provider.isAvailable else { throw .unavailable }
        guard !provider.hostVirtualDisplayActive else { throw .hostVirtualDisplay }

        // (2) Nothing made yet: check the parts that need no display first.
        guard system.isTrusted() else { throw .accessibilityOff }
        if system.isFullScreen(self.handle(of: windowID) ?? handle) { throw .fullScreen }
        var p: Staged
        if let current = placement, current.windowID == windowID {
            p = current                                       // same window: keep its original frame
        } else {
            guard let listed = system.listedWindow(windowID) else { throw .windowMissing }
            let found = system.frame(handle) ?? listed.bounds
            // A way home the stage could not finish (a busy app timed out its put) is still in the ledger: that,
            // never the frame the window was left at (the stage's coordinates, or wherever macOS dumped it).
            let stored = store.entry(windowID).flatMap { $0.staged ? $0.original : nil }
            p = Staged(windowID: windowID, handle: handle, originalFrame: home ?? stored ?? found, name: system.name(handle))
        }

        // (3) A→B: A goes home first; the display stays for B.
        if let other = placement, other.windowID != windowID { releaseKeepingUnsettled() }

        // (4) The display, at the home display's backing scale.
        try await ensureDisplay(atLeast: envelope, scale: Self.scale(system.backingScale(around: p.originalFrame)))
        guard let d = display else { throw .neverOnline }

        // (4b) A home on the stage display is no home (a window left there by an earlier run would be
        // "restored" right back): give it one on the main display instead.
        if p.originalFrame.intersects(system.displayBounds(d.displayID)) {
            let home = WindowSizer.homeFrame(size: p.originalFrame.size, main: system.mainDisplayBounds())
            log("\(p.name) was found on the stage display; its home is now \(WindowRestore.text(home))")
            p.originalFrame = home
        }

        // (4c) Nothing else may sit on the display: a stranger there covers the staged window and
        // takes its clicks.
        evictForeignWindows(keeping: p.windowID)

        // (5) From here on the Host owns the window. Record that *before* the first move, on disk too
        // (write-ahead): the settle loop and the grow path below suspend, and a teardown that runs there
        // (Quit, a signal, the display lost) only restores what `placement` names; a crash leaves the
        // ledger entry for the next launch. Not on disk: not moved.
        guard record(p, wanted: wanted) else { throw .ledgerUnwritable }

        // (5c) A window between Spaces (leaving full screen) is off every list for up to a second:
        // wait for it rather than call it gone.
        if system.listedWindow(p.windowID) == nil {
            let deadline = system.now() + 1.5
            while system.now() < deadline, system.listedWindow(p.windowID) == nil { await system.sleep(seconds: 0.1) }
            guard system.listedWindow(p.windowID) != nil else { releaseKeepingUnsettled(); throw .windowMissing }
        }

        // (6) Place the window; grow the display once if the app enforces a larger minimum.
        var live = CGRect.zero
        var dest = CGRect.zero
        for attempt in 0..<2 {
            guard let d = display, provider.isAlive(d) else { releaseKeepingUnsettled(); throw .neverOnline }
            let displayBounds = system.displayBounds(d.displayID)
            let usable = system.usableArea(ofDisplay: d.displayID) ?? displayBounds.divided(atDistance: menuInset, from: .minYEdge).remainder
            dest = CGRect(origin: usable.origin,
                          size: CGSize(width: min(wanted.width, usable.width), height: min(wanted.height, usable.height)))
            let before = system.listedWindow(p.windowID)?.bounds
            // Where the last placement left the window, if it asked for this same rectangle: an app that
            // clamps (a fixed width, a minimum) never reaches `dest`, so a repeat finds it there with
            // nothing left to move or wait for. Only on the first try.
            var leftAt: CGRect?
            if attempt == 0, let placed, WindowRestore.same(placed.asked, dest) {
                leftAt = CGRect(origin: dest.origin, size: placed.size)
            }
            if let before, WindowRestore.same(before, dest) || leftAt.map({ WindowRestore.same(before, $0) }) == true,
               Self.fraction(of: before, inside: displayBounds) >= 0.9 {
                live = before                                 // already there: no flicker
            } else {
                if cursorBefore == nil { cursorBefore = system.cursorLocation() }
                let t0 = system.now()
                let moved = system.move(p.handle, to: dest)
                guard moved == .done else {
                    // A busy app (an AX timeout) may not take the way home either: kept, its original frame with it.
                    releaseKeepingUnsettled()
                    throw .moveRefused(moved)
                }
                // Wait for the window server to show the move, no blind sleep: until the frame is at
                // `dest` or has stopped changing (an app that clamps settles somewhere else). The window
                // list shows a resize only once the app commits it; an AppKit window's AX frame has the
                // new size as soon as the writes return. So when AX reports a new size, stillness counts
                // only once the listed size has changed too, the list showing AX's frame ends the wait,
                // and the deadline is 1 s. When AX reports the old size, the app refused it and
                // stillness counts at once.
                var taken: CGRect?
                if let before, let f = system.frame(p.handle), !WindowRestore.same(f.size, before.size) { taken = f }
                var stillnessCounts = taken == nil
                var settled = false
                var same = 0
                var last = before
                let deadline = t0 + (taken == nil ? 0.5 : 1.0)
                while system.now() < deadline {
                    let now = system.listedWindow(p.windowID)?.bounds
                    if let now, WindowRestore.same(now, dest) { last = now; settled = true; break }
                    if let now, let taken, WindowRestore.same(now, taken) { last = now; settled = true; break }
                    // Only the old size is suspect: a window the list no longer shows is not waited for.
                    if let before, now.map({ WindowRestore.same($0.size, before.size) }) != true { stillnessCounts = true }
                    same = (now == last) ? same + 1 : 0
                    last = now
                    if stillnessCounts, same >= 3 { settled = true; break }
                    await system.sleep(seconds: 0.02)
                }
                guard let shown = last ?? system.listedWindow(p.windowID)?.bounds else {
                    releaseKeepingUnsettled()
                    throw .windowMissing
                }
                live = shown
                log("Moved \(p.name) from \(before.map(WindowRestore.text) ?? "(unlisted)") to \(WindowRestore.text(live)) in \(ms(since: t0)) ms (asked \(WindowRestore.text(dest)))"
                    + (settled ? "" : "; not settled by the deadline"))
            }
            let oversized = live.width > usable.width + 2 || live.height > usable.height + 2
            if oversized, attempt == 0 {
                // The app took a bigger size than asked (its minimum). Grow the display to it once; the
                // window goes home for a moment while the display is made again.
                log("\(p.name) insists on \(Int(live.width))×\(Int(live.height)) pt (asked \(Int(wanted.width))×\(Int(wanted.height))); growing the stage display.")
                do {
                    try await ensureDisplay(atLeast: live.size, scale: displayScale)
                } catch {
                    releaseKeepingUnsettled()
                    throw error
                }
                // ensureDisplay sent the window home and forgot it while the display was replaced:
                // record it again before the second placement.
                guard record(p, wanted: wanted) else { throw .ledgerUnwritable }
                continue
            }
            let inside = Self.fraction(of: live, inside: displayBounds)
            guard inside >= (oversized ? 0.5 : 0.9) else {
                releaseKeepingUnsettled()
                throw .notOnDisplay(live)
            }
            break
        }

        // (7) Record the sizes and the rectangle asked.
        placed = (dest, live.size)
        store.fitted(p.windowID, record: WindowRestore.Record(original: p.originalFrame, set: live, asked: dest.size, moved: false))
        guard display.map(provider.isAlive) == true else {
            releaseKeepingUnsettled()
            throw .neverOnline
        }
        return live
    }

    /// The stage owns `p`: its placement, the exit-time snapshot and its write-ahead ledger entry (a
    /// new one for a window not staged before, else the size about to be asked). False when the entry
    /// could not be written: a new window is not taken (nothing moved yet), one already staged stays as
    /// it was, and the caller moves nothing.
    private func record(_ p: Staged, wanted: CGSize) -> Bool {
        let written: Bool
        if store.entry(p.windowID)?.staged != true {
            let r = WindowRestore.Record(original: p.originalFrame, set: p.originalFrame, asked: p.originalFrame.size, moved: false)
            written = store.begin(store.makeEntry(windowID: p.windowID, handle: p.handle, record: r, pendingAsked: wanted, staged: true, on: system))
        } else {
            written = store.willAsk(p.windowID, size: wanted)
        }
        guard written else {
            log("\(p.name) is not moved: its way back couldn't be written to the window ledger (\(store.lastWriteError ?? "unknown error")).")
            return false
        }
        placement = p
        system.armEmergencyRestore(p.handle, to: p.originalFrame)
        return true
    }

    private static func scale(_ backing: CGFloat) -> Int { backing >= 1.5 ? 2 : 1 }

    /// Reuses the current display if `env` fits below its menu bar at the same scale, else makes it
    /// again, waits for it to come online and measures the menu bar once. A remake never shrinks below
    /// the current display, so one grown to an app's minimum is not grown a second time. Throws with
    /// the display removed if it never came up.
    private func ensureDisplay(atLeast env: CGSize, scale: Int) async throws(Failure) {
        var env = VirtualDisplaySize.clamp(env)
        env.height = min(env.height, VirtualDisplaySize.maxSide - menuInset)   // the menu bar counts toward the ceiling
        if let d = display, provider.isAlive(d), displayScale == scale,
           CGFloat(d.widthPoints) >= env.width, CGFloat(d.heightPoints) - menuInset >= env.height {
            return
        }
        if let d = display {
            env = VirtualDisplaySize.clamp(CGSize(width: max(env.width, CGFloat(d.widthPoints)), height: max(env.height, CGFloat(d.heightPoints) - menuInset)))
        }
        // Making it again under a staged window would let the window server dump it anywhere on a real
        // display until the new one is up: send it home first. prepare records the placement again.
        if placement != nil { releaseKeepingUnsettled() }
        destroyDisplay()
        if isLocked() { throw .locked }
        let t0 = system.now()
        let size = VirtualDisplaySize.displaySize(envelope: env, menuBar: menuInset)
        guard let d = provider.makeStageDisplay(widthPoints: Int(size.width), heightPoints: Int(size.height), scale: scale) else {
            creationFailures += 1
            if creationFailures >= 2 { disabledReason = "making the display failed \(creationFailures) times" }
            throw .displayCreate
        }
        creationFailures = 0
        display = d
        displayScale = scale

        let online = await provider.waitUntilOnline(d, timeout: 3)
        if !online {
            if system.displayBounds(d.displayID).width == 0 {
                destroyDisplay()
                throw .neverOnline
            }
            // Up, but not at the requested mode: occlusion-free beats crisp.
            log("Stage display is online but not at \(d.widthPoints)×\(d.heightPoints) @\(scale)×.")
        }

        // The menu bar: AppKit learns the new screen through the run loop, usually within a frame.
        if !insetMeasured {
            let deadline = system.now() + 1
            while system.usableArea(ofDisplay: d.displayID) == nil, system.now() < deadline { await system.sleep(seconds: 0.05) }
            if let usable = system.usableArea(ofDisplay: d.displayID) {
                let measured = max(0, usable.minY - system.displayBounds(d.displayID).minY)
                let guessed = menuInset
                insetMeasured = true
                menuInset = measured
                if CGFloat(d.heightPoints) - measured < env.height {
                    // Guessed too small: once more with the measured bar, so the window fits.
                    log("Stage display menu bar is \(Int(measured)) pt, not \(Int(guessed)); making the display again to fit.")
                    return try await ensureDisplay(atLeast: env, scale: scale)
                }
            }
        }
        let b = system.displayBounds(d.displayID)
        log("Stage display \(Int(b.width))×\(Int(b.height)) pt @\(scale)× id \(d.displayID): online in \(ms(since: t0)) ms, menu bar \(Int(menuInset)) pt\(insetMeasured ? "" : " (assumed)")")
    }

    /// Sends every window that is not `keep` off the stage display to the main display. Full-screen
    /// strangers cannot be moved and are only reported; the system's probe windows and anything too
    /// small to be a real window are ignored.
    private func evictForeignWindows(keeping keep: CGWindowID) {
        guard let d = display else { return }
        let bounds = system.displayBounds(d.displayID)
        for info in system.onScreenWindows() {
            guard info.layer == 0, info.alpha > 0, info.windowID != keep, info.pid != system.ownProcessID(),
                  info.bounds.width >= 100, info.bounds.height >= 100, info.bounds.intersects(bounds) else { continue }
            if (info.title ?? "").lowercased().contains("layerprobe") { continue }
            // The window just sent home may still be listed at its staged frame (see `lastReleased`):
            // judge it by its own element's live frame, not by matching the listed one.
            var known: (handle: S.W, frame: CGRect)?
            if let r = lastReleased, r.windowID == info.windowID, let f = system.frame(r.handle) {
                if !f.intersects(bounds) { continue }   // on its way home; the window list has not caught up
                known = (r.handle, f)                   // still overlaps (the app kept a larger size): evict it
            }
            guard let h = known?.handle ?? system.matchWindow(windowID: info.windowID, pid: info.pid, frame: info.bounds, titleHash: nil) else {
                log("A \(info.ownerName) window sits on the stage display and could not be matched to move it (window \(info.windowID) at \(WindowRestore.text(info.bounds)))")
                continue
            }
            if system.isFullScreen(h) {
                log("A \(info.ownerName) window is full screen on the stage display; it cannot be moved from here")
                continue
            }
            // Centre it by its live size: a stale listed rect would carry the staged size.
            let home = WindowSizer.homeFrame(size: (known?.frame ?? info.bounds).size, main: system.mainDisplayBounds())
            let result = system.setPosition(h, home.origin)
            log("Moved a \(info.ownerName) window off the stage display to \(WindowRestore.text(home)) (\(result))")
        }
    }

    // MARK: Teardown (synchronous, idempotent; Quit and the signal handler call these)

    /// Puts the staged window back where it was and forgets it. The display stays. Its ledger entry
    /// goes once it is back; a restore that did not go through keeps it and is returned (`done` false)
    /// for the orchestrator to try again.
    ///
    /// The exit-time snapshot is disarmed *before* the put: a put into a wedged app can outlast
    /// WindowAaShutdown's watchdog, and an `atexit` restore armed behind it would only write three more
    /// times to the same element. The ledger entry, kept until the put went through, is the way back
    /// for a window this put never reached (`WindowLedgerStore.recoverAtLaunch`).
    @discardableResult
    public func releaseWindow() -> Released? {
        system.disarmEmergencyRestore()
        var out: Released?
        if let p = placement {
            let ok = system.put(p.handle, at: p.originalFrame)
            log(ok ? "Restored \(p.name) to \(WindowRestore.text(p.originalFrame))"
                   : "Could not restore \(p.name) to \(WindowRestore.text(p.originalFrame)); it is not where it was")
            lastReleased = (p.windowID, p.handle)    // for the eviction scan that may follow at once
            homeward = (p, display?.displayID)       // for `releaseHome`: the display waits for it to leave
            let set = placed.map { CGRect(origin: $0.asked.origin, size: $0.size) } ?? p.originalFrame
            let record = WindowRestore.Record(original: p.originalFrame, set: set, asked: placed?.asked.size ?? set.size, moved: false)
            if ok { store.remove(p.windowID) }
            out = Released(windowID: p.windowID, handle: p.handle, record: record, done: ok)
        }
        // The Mac cursor followed the device onto the stage display: bring it back where it was (or to
        // the middle of the main display) so it is not stranded on a screen about to vanish.
        if !isLocked(), let d = display, provider.isAlive(d), let here = system.cursorLocation(),
           system.displayBounds(d.displayID).contains(here) {
            let main = system.mainDisplayBounds()
            onWarp?()
            system.warpCursor(to: cursorBefore ?? CGPoint(x: main.midX, y: main.midY))
        }
        cursorBefore = nil
        placement = nil
        placed = nil
        return out
    }

    /// Removes the display. Call `releaseWindow()` first while both displays exist, so the window goes
    /// exactly where it was instead of wherever the window server dumps it; `releaseHome` also waits
    /// for the window to have left.
    private func destroyDisplay(note: String? = nil) {
        guard let d = display else { return }
        display = nil
        provider.removeStageDisplay(d)
        log("Removed stage display \(d.displayID)" + (note.map { " (\($0))" } ?? ""))
    }

    /// Window home, then display gone, in one go: the teardowns (Quit, the signals, Glass Act's own
    /// virtual display arriving), which cannot wait. The ways out that go on running take `releaseHome`.
    @discardableResult
    public func release() -> Released? {
        let released = releaseWindow()
        destroyDisplay()
        homeward = nil
        return released
    }

    /// Window home, then the display gone once the window server shows the window off it
    /// (StageRelease): the ways out that go on running (Aa Off, the Desktop or nothing picked, a
    /// staging that failed, a lock). The display waits at most `StageRelease.commitDeadline`; once it has
    /// gone the window is watched for `StageRelease.afterLook` and put back once if macOS moved it
    /// (`waitForAfterLook`). A teardown during the wait removes the display itself, and this ends there.
    @discardableResult
    public func releaseHome() async -> Released? {
        let released = releaseWindow()
        guard let d = display, provider.isAlive(d), let w = homeward, w.from == d.displayID else {
            destroyDisplay()
            return released
        }
        let stageBounds = system.displayBounds(d.displayID)
        let t0 = system.now()
        var settled: CGRect?
        var left = false
        while true {
            let listed = system.listedWindow(w.placement.windowID)?.bounds
            let decision = StageRelease.decide(elapsed: system.now() - t0, listed: listed,
                                               home: w.placement.originalFrame, stage: stageBounds)
            if case .remove(let off) = decision {
                left = off
                if off { settled = listed }
                break
            }
            await system.sleep(seconds: StageRelease.pollInterval)
            // A teardown removed the display meanwhile, or a staging holds it again.
            guard display === d, provider.isAlive(d), placement == nil else { return released }
        }
        destroyDisplay(note: left ? "\(w.placement.name) home after \(ms(since: t0)) ms"
                                  : "\(w.placement.name) was still on it after \(ms(since: t0)) ms")
        homeward = nil
        let p = w.placement
        afterLook?.cancel()
        afterLook = Task { @MainActor [weak self] in await self?.lookAfterRemoval(p, settled: settled) }
        return released
    }

    /// Waits for the look after a removal (`releaseHome`) to end. Tests, and a caller that must know.
    public func waitForAfterLook() async {
        await afterLook?.value
    }

    /// After its display was removed, the window that left it is watched for `StageRelease.afterLook`
    /// and put back once if macOS moved it (or it never left in time). Not once it streams again
    /// (staged, or fitted in place) or is closed.
    private func lookAfterRemoval(_ p: Staged, settled: CGRect?) async {
        let t0 = system.now()
        while system.now() - t0 < StageRelease.afterLook {
            await system.sleep(seconds: StageRelease.afterPoll)
            if Task.isCancelled { return }
            if placement?.windowID == p.windowID || isWindowBusy?(p.windowID) == true { return }
            let listed = system.listedWindow(p.windowID)?.bounds
            switch StageRelease.afterRemoval(listed: listed, settled: settled, home: p.originalFrame) {
            case .stay: continue
            case .gone: return
            case .putBack:
                let ok = system.put(p.handle, at: p.originalFrame)
                log((ok ? "Put \(p.name) back at \(WindowRestore.text(p.originalFrame))"
                        : "Could not put \(p.name) back at \(WindowRestore.text(p.originalFrame))")
                    + ": macOS had moved it to \(listed.map(WindowRestore.text) ?? "?") as the stage display went.")
                return
            }
        }
    }
}
#endif
