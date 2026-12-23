// Copyright 2026 darko-display contributors. Licensed under the Apache License 2.0.
// SPDX-License-Identifier: Apache-2.0
//
// Per-window Aa's orchestrator on the Mac Host: one WINDOW_AA_SET in, one WINDOW_AA_STATE out, every window the
// Host moved put back when it stops being shared, Aa is turned off, the screen locks, Glass Act's own virtual
// display arrives, the Host quits or a signal lands; a crash is undone at the next launch from
// WindowLedgerStore. Two modes: in place (an Accessibility resize of the real window, and the fallback) and stage
// (the window moved onto an extended virtual display of its own, WindowStage). WindowRestore's rules decide
// every way back.
//
// Never a window moved without its way back on disk first (a `begin` or `willAsk` that fails refuses the
// request), never a window forgotten while it is full screen (kept pending, and in the ledger file, until it
// leaves full screen), and never a way home lost to a busy app (the stage's own failed puts come back here
// as pending).

#if os(macOS)
public import CoreGraphics
public import DarkoCore
import Foundation

extension DarkoWindowAaSet {
    /// The device's pane in device points.
    var pane: CGSize { CGSize(width: CGFloat(paneWidth), height: CGFloat(paneHeight)) }
    /// The window that fills the pane at the scale asked, in Mac points.
    var windowSize: CGSize { CGSize(width: (pane.width / aa).rounded(), height: (pane.height / aa).rounded()) }
}

/// Per-window Aa's arithmetic. Pure.
public enum WindowAaGeometry {
    /// The least window in-place Aa asks for.
    private static let minWindow = CGSize(width: 320, height: 200)

    /// In place: `wanted` held to `minWindow`…`visible` (the display's visible area), and whether either
    /// hold bit.
    public static func inPlaceSize(_ wanted: CGSize, visible: CGSize?) -> (size: CGSize, clamps: WindowAaFlags) {
        var size = wanted
        var clamps: WindowAaFlags = []
        if size.width < minWindow.width { size.width = minWindow.width; clamps.insert(.minClamped) }
        if size.height < minWindow.height { size.height = minWindow.height; clamps.insert(.minClamped) }
        if let visible, visible.width > 0, visible.height > 0 {
            if size.width > visible.width { size.width = visible.width; clamps.insert(.maxClamped) }
            if size.height > visible.height { size.height = visible.height; clamps.insert(.maxClamped) }
        }
        return (size, clamps)
    }

    /// The scale in effect for a window of `actual` points shown in a pane of `pane` points, × 100:
    /// the pane over the window, the smaller side's ratio (the device fits the whole window).
    public static func appliedAaX100(pane: CGSize, actual: CGSize) -> UInt16 {
        guard actual.width > 0, actual.height > 0, pane.width > 0, pane.height > 0 else { return 0 }
        return points(100 * min(pane.width / actual.width, pane.height / actual.height))
    }

    /// Points as the wire's u16 (rounded, held to 0…65535).
    public static func points(_ v: CGFloat) -> UInt16 {
        guard v.isFinite else { return 0 }
        return UInt16(clamping: Int(v.rounded()))
    }

    /// How a fit's frame compares with the size asked.
    public static func clamps(asked: CGSize, took: CGSize) -> WindowAaFlags {
        let tolerance = WindowRestore.tolerance
        var flags: WindowAaFlags = []
        if took.width > asked.width + tolerance || took.height > asked.height + tolerance { flags.insert(.minClamped) }
        if took.width < asked.width - tolerance || took.height < asked.height - tolerance { flags.insert(.maxClamped) }
        return flags
    }
}

/// The orchestrator. Main actor (Accessibility's main-thread state, the stage, NSScreen). States
/// come back ready for the wire; changes the device did not ask for (a window
/// going back) come back from the event methods as the windows they touched.
@MainActor
public final class WindowAaResizer<S: WindowAaSystem> {
    /// A way back that did not go through: tried again on unlock, at the next capture change, at Quit.
    private struct Pending {
        let handle: S.W
        let record: WindowRestore.Record
        let staged: Bool
    }

    private let system: S
    public let store: WindowLedgerStore
    public let stage: WindowStage<S>?
    /// The Host's setting: use the stage when it can be used.
    public var preferStage: Bool
    /// The window Glass Act shares (single-window mode); nil for a whole display.
    public private(set) var sharedWindowID: CGWindowID?
    /// The screen lock as `screenLockChanged` last said.
    private var screenLocked = false
    private var ledger = WindowRestore.Ledger<S.W>()
    private var pending: [CGWindowID: Pending] = [:]
    /// The last request's `seq` for each window, echoed by its states.
    private var seqs: [CGWindowID: UInt16] = [:]
    /// The last state sent for each window.
    private var states: [CGWindowID: DarkoWindowAaState] = [:]
    /// Called just before the stage warps the Mac's cursor home (a staged window going back while the cursor
    /// is on the stage display): that motion is the Host's own, not someone at the Mac taking the pointer
    /// (the glue tells whatever watches for local input).
    public var onWarp: (() -> Void)?
    private let log: @MainActor (String) -> Void

    public init(system: S, store: WindowLedgerStore, stageProvider: (any StageDisplayProviding)? = nil, preferStage: Bool = false,
                log: @escaping @MainActor (String) -> Void = { _ in }) {
        self.system = system
        self.store = store
        self.preferStage = preferStage
        self.log = log
        stage = stageProvider.map { WindowStage(system: system, provider: $0, store: store, log: log) }
        stage?.isWindowBusy = { [weak self] id in self?.ledger.record(id) != nil }
        stage?.isLocked = { [weak self] in self?.isLocked ?? true }
        stage?.onWarp = { [weak self] in self?.onWarp?() }
    }

    private var isLocked: Bool { screenLocked || system.isScreenLocked() }
    /// Windows whose way back is still to go through.
    public var restorePending: Set<CGWindowID> { Set(pending.keys) }
    /// Windows fitted in place now.
    public var fittedInPlace: Set<CGWindowID> { Set(ledger.entries.keys) }
    public func state(of windowID: CGWindowID) -> DarkoWindowAaState? { states[windowID] }

    /// A stage can be made (the SPI is there, Glass Act's own virtual display is not).
    private var stageAvailable: Bool {
        stage.map { $0.provider.isAvailable && !$0.provider.hostVirtualDisplayActive && $0.disabledReason == nil } ?? false
    }

    /// `WINDOW_AA_CAPS` now.
    public var caps: DarkoWindowAaCaps {
        var flags: WindowAaCapsFlags = []
        if system.isTrusted() { flags.insert(.accessibility) }
        if stageAvailable { flags.formUnion(preferStage ? [.stageAvailable, .stageEnabled] : .stageAvailable) }
        return DarkoWindowAaCaps(flags: flags, stageDisplayID: stage?.displayID ?? 0)
    }

    // MARK: Requests

    /// One `WINDOW_AA_SET`: the stage when it can be used (falling back to in place when it cannot be
    /// made, is locked, or Glass Act's own virtual display exists), else in place; `enabled == false`
    /// puts the window back (it stays shared).
    public func apply(_ r: DarkoWindowAaSet) async -> DarkoWindowAaState {
        let id = r.windowID
        seqs[id] = r.seq
        guard system.isTrusted() else { return finish(id, .noAccessibility) }
        guard id != 0, id == sharedWindowID else { return finish(id, .notShared) }
        if !r.enabled { return await turnOff(id) }
        if preferStage, stageAvailable, !isLocked, let stage, let state = await applyStaged(r, on: stage) { return state }
        return fitInPlace(r)
    }

    private func finish(_ id: CGWindowID, _ status: WindowAaStatus, flags: WindowAaFlags = [], actual: CGSize? = nil,
                        applied: UInt16 = 0) -> DarkoWindowAaState {
        var flags = flags
        if pending[id] != nil { flags.insert(.restorePending) }
        let state = DarkoWindowAaState(seq: seqs[id] ?? 0, windowID: id, status: status, flags: flags, appliedAaX100: applied,
                                       actualWidth: WindowAaGeometry.points(actual?.width ?? 0),
                                       actualHeight: WindowAaGeometry.points(actual?.height ?? 0))
        states[id] = state
        return state
    }

    /// The state of a window that is not (or no longer) Aa'd: off, or pending its way back.
    private func offState(_ id: CGWindowID) -> DarkoWindowAaState {
        finish(id, pending[id] == nil ? .off : .pending, actual: system.listedWindow(id)?.bounds.size)
    }

    // MARK: In place

    private func fitInPlace(_ r: DarkoWindowAaSet) -> DarkoWindowAaState {
        let id = r.windowID
        // The stage cannot be used any more (Glass Act's own display, a lock, the setting): home first.
        if stage?.stagedWindowID == id { keep(stage?.release()) }
        guard r.paneWidth > 0, r.paneHeight > 0 else { return finish(id, .refused) }
        // A way back that did not go through: the window is fitted again from where it is, the frame
        // it goes back to kept.
        if ledger.entries[id] == nil, let p = pending[id] {
            var record = p.record
            if p.staged {
                // Where the stage's way home left it, read now: a busy app that does not answer keeps its
                // stage record (the in-place rule would take the stage's coordinates for the Host's frame).
                guard let now = system.frame(p.handle) else {
                    log(WindowRestore.notAnsweringLine(name: system.name(p.handle)))
                    return finish(id, isLocked ? .locked : .timedOut, actual: system.listedWindow(id)?.bounds.size)
                }
                record = WindowRestore.Record(original: p.record.original, set: now, asked: now.size, moved: false)
                // Off the stage now: the file's entry follows (recovery takes the in-place rule for it).
                guard store.begin(store.makeEntry(windowID: id, handle: p.handle, record: record, pendingAsked: nil,
                                                  staged: false, on: system)) else {
                    return refusedUnrecorded(id, name: system.name(p.handle), actual: now.size)
                }
            }
            pending.removeValue(forKey: id)
            ledger.adopt(id, entry: .init(record: record, handle: p.handle))
        }
        guard let handle = ledger.entries[id]?.handle ?? system.handle(for: id) else { return finish(id, .refused) }
        if system.isFullScreen(handle) { return finish(id, .fullScreen, actual: system.frame(handle)?.size) }
        guard system.isSizeSettable(handle) else { return finish(id, .refused, actual: system.frame(handle)?.size) }
        guard let before = system.frame(handle) ?? system.listedWindow(id)?.bounds else { return finish(id, .refused) }
        let ask = WindowAaGeometry.inPlaceSize(r.windowSize, visible: system.visibleArea(around: before)?.size)
        let hadRecord = ledger.record(id) != nil

        // Write-ahead: on disk before the first Accessibility write. Not on disk: not moved (a crash now
        // would strand it with no way back).
        let written: Bool
        if hadRecord {
            written = store.willAsk(id, size: ask.size)
        } else {
            let r0 = WindowRestore.Record(original: before, set: before, asked: before.size, moved: false)
            written = store.begin(store.makeEntry(windowID: id, handle: handle, record: r0, pendingAsked: ask.size, staged: false, on: system))
        }
        guard written else { return refusedUnrecorded(id, name: system.name(handle), actual: before.size) }
        switch WindowRestore.fit(handle, to: ask.size, fallback: before, on: system) {
        case .fullScreen:
            store.abandon(id, hadRecord: hadRecord)
            return finish(id, .fullScreen, actual: before.size)
        case .refused(let code):
            store.abandon(id, hadRecord: hadRecord)
            log("Per-window Aa: \(system.name(handle)) refused the size (error \(code)).")
            return finish(id, isLocked ? .locked : .refused, actual: before.size)
        case .fitted(let b, let after, let timedOut):
            ledger.fitted(id, handle: handle, before: b, after: after, asked: ask.size)
            if let record = ledger.record(id) { store.fitted(id, record: record) }
            let took = timedOut ? [] : WindowAaGeometry.clamps(asked: ask.size, took: after.size)
            return finish(id, timedOut ? (isLocked ? .locked : .timedOut) : .applied, flags: ask.clamps.union(took),
                          actual: after.size, applied: WindowAaGeometry.appliedAaX100(pane: r.pane, actual: after.size))
        }
    }

    /// A request refused because the window's way back could not be written to the ledger file.
    private func refusedUnrecorded(_ id: CGWindowID, name: String, actual: CGSize) -> DarkoWindowAaState {
        log("Per-window Aa: \(name) is left as it is: its way back couldn't be written to the window ledger"
            + " (\(store.lastWriteError ?? "unknown error")).")
        return finish(id, .refused, actual: actual)
    }

    // MARK: Stage

    /// Nil: the window could not be staged, and is resized in place instead.
    private func applyStaged(_ r: DarkoWindowAaSet, on stage: WindowStage<S>) async -> DarkoWindowAaState? {
        let id = r.windowID
        func fallBack(_ why: String) -> DarkoWindowAaState? {
            log("Per-window Aa: window \(id) is resized in place instead of staged: \(why).")
            return nil
        }
        guard r.paneWidth > 0, r.paneHeight > 0 else { return finish(id, .refused) }
        // A way back still to go through is tried first; the stage takes only a window that is home.
        retry(id)
        if pending[id] != nil { return fallBack("its way back is still pending") }
        guard let handle = stage.handle(of: id) ?? ledger.entries[id]?.handle ?? system.handle(for: id) else { return finish(id, .refused) }
        if system.isFullScreen(handle) { return finish(id, .fullScreen, actual: system.frame(handle)?.size) }
        // A window fitted in place takes the frame it would have gone back to onto the stage.
        let taken = stage.stagedWindowID == id ? nil : ledger.take(id)
        let home = taken.flatMap { WindowRestore.stageHome($0.handle, $0.record, on: system) }
        do {
            let frame = try await stage.prepare(windowID: id, handle: handle, wanted: r.windowSize,
                                                envelope: VirtualDisplaySize.envelope(pane: r.pane), home: home)
            adoptUnsettled(from: stage)
            return finish(id, .applied, flags: WindowAaGeometry.clamps(asked: r.windowSize, took: frame.size).union(.staged),
                          actual: frame.size, applied: WindowAaGeometry.appliedAaX100(pane: r.pane, actual: frame.size))
        } catch {
            adoptUnsettled(from: stage)
            // Untouched by the stage (it failed before moving it): the in-place fit stands.
            if pending[id] == nil, let taken, let now = system.frame(taken.handle),
               WindowRestore.same(now.size, taken.record.set.size) || WindowRestore.same(now.size, taken.record.asked) {
                ledger.adopt(id, entry: taken)
                if store.entry(id)?.staged != false {
                    store.begin(store.makeEntry(windowID: id, handle: taken.handle, record: taken.record, pendingAsked: nil, staged: false, on: system))
                }
            }
            switch error {
            case .fullScreen:
                return finish(id, .fullScreen, actual: system.frame(handle)?.size)
            case .accessibilityOff:
                return finish(id, .noAccessibility)
            default:
                // The window may have been on its way to the stage: the display waits for it to leave.
                if stage.stagedWindowID == nil, stage.display != nil { await stage.releaseHome() }
                return fallBack(error.description)
            }
        }
    }

    /// The windows the stage sent home inside `prepare` whose put did not go through (a busy app timed it
    /// out): pending, so the next look (an unlock, a capture change, the next step, Quit) puts them back
    /// to their original frame, never to wherever they were left.
    private func adoptUnsettled(from stage: WindowStage<S>) {
        for released in stage.takeUnsettled() where released.windowID != stage.stagedWindowID {
            log("Per-window Aa: \(released.windowID)'s way home didn't go through; it is tried again.")
            keep(released)
        }
    }

    /// A window the stage sent home: pending when its put did not go through.
    private func keep(_ released: WindowStage<S>.Released?) {
        guard let released, !released.done else { return }
        pending[released.windowID] = Pending(handle: released.handle, record: released.record, staged: true)
    }

    // MARK: Ways back

    private func turnOff(_ id: CGWindowID) async -> DarkoWindowAaState {
        if let stage, stage.stagedWindowID == id { keep(await stage.releaseHome()) }
        if let e = ledger.take(id) {
            settle(WindowRestore.stop(id, e.handle, e.record, on: system), handle: e.handle, record: e.record, staged: false)
        } else {
            retry(id)
        }
        return offState(id)
    }

    /// What a way back came to: finished (back, gone, home, or resized by the person) drops the window
    /// from both ledgers; anything else keeps it pending. Full screen is not finished: macOS gives the
    /// window its windowed frame (the Host's size) back when it leaves full screen, so it stays pending,
    /// and in the ledger file, to go back then (the next unlock, capture change, Space change, Quit, or
    /// launch).
    private func settle(_ stopped: WindowRestore.Stopped, handle: S.W, record: WindowRestore.Record, staged: Bool) {
        if let line = stopped.line { log(line) }
        let finished: Bool
        switch stopped.decision {
        case nil: finished = false
        case .leave(.fullScreen)?:
            finished = false
            log("Per-window Aa: window \(stopped.id) goes back once it leaves full screen.")
        case .gone?, .home?, .leave?: finished = true
        case .restore?, .settle?: finished = stopped.done
        }
        if finished {
            pending[stopped.id] = nil
            store.remove(stopped.id)
        } else {
            pending[stopped.id] = Pending(handle: handle, record: record, staged: staged)
        }
    }

    /// The pending way back of window `id`, if it has one, tried again.
    private func retry(_ id: CGWindowID) {
        guard let p = pending[id] else { return }
        let stopped: WindowRestore.Stopped
        if p.staged {
            let current = system.frame(p.handle)
            if current == nil, system.isListed(p.handle) {
                log(WindowRestore.notAnsweringLine(name: system.name(p.handle)))
                return
            }
            let decision = WindowLedgerRecoveryRule.stagedDecision(p.record, current: current,
                                                                   fullScreen: current != nil && system.isFullScreen(p.handle))
            var done = false
            if case .restore(let frame, _) = decision { done = system.put(p.handle, at: frame) }
            stopped = WindowRestore.Stopped(id: id, decision: decision, done: done,
                                            line: WindowRestore.line(decision, name: system.name(p.handle), current: current, done: done))
        } else {
            stopped = WindowRestore.stop(id, p.handle, p.record, on: system)
        }
        settle(stopped, handle: p.handle, record: p.record, staged: p.staged)
    }

    /// Every pending way back tried again (an unlock); the windows' states.
    @discardableResult
    public func retryPendingRestores() -> [DarkoWindowAaState] { retryPending(after: []) }

    /// Every pending way back tried again; the states of those windows and the ones already `touched`.
    private func retryPending(after touched: [CGWindowID]) -> [DarkoWindowAaState] {
        let ids = pending.keys.sorted()
        for id in ids { retry(id) }
        var seen = Set<CGWindowID>()
        return (touched + ids).filter { seen.insert($0).inserted }.map(offState)
    }

    /// The windows fitted in place put back, but `keep`; which they were.
    private func stopInPlace(keeping keep: CGWindowID?) -> [CGWindowID] {
        ledger.stopping(keeping: keep).map { id, e in
            settle(WindowRestore.stop(id, e.handle, e.record, on: system), handle: e.handle, record: e.record, staged: false)
            return id
        }
    }

    // MARK: Events

    /// Glass Act shares another window (`windowID`), or a whole display (nil or 0): every other window
    /// goes back, the stage after StageRelease's wait. A reconnect within
    /// the Host's grace keeps the shared window as it is.
    @discardableResult
    public func captureTargetChanged(windowID: CGWindowID?) async -> [DarkoWindowAaState] {
        let shared = windowID == 0 ? nil : windowID
        sharedWindowID = shared
        var touched = stopInPlace(keeping: shared)
        if let stage, stage.display != nil, shared == nil || stage.stagedWindowID != shared {
            if let staged = stage.stagedWindowID { touched.append(staged) }
            keep(await stage.releaseHome())
        }
        return retryPending(after: touched)
    }

    /// Glass Act's own virtual display came (`active`) or went: when it comes, the stage goes at once
    /// (its `mirror(true)` would mirror the stage too); Aa falls back to in place from then on.
    @discardableResult
    public func hostVirtualDisplayChanged(active: Bool) -> [DarkoWindowAaState] {
        guard active, stage?.display != nil else { return [] }
        log("Per-window Aa: the Host's own virtual display arrived; the stage goes.")
        return releaseStage().map(offState)
    }

    /// The screen locked or unlocked. A lock changes nothing here (the Host's revert to a whole display
    /// arrives as `captureTargetChanged(0)`); an unlock tries every pending way back again.
    @discardableResult
    public func screenLockChanged(locked: Bool) -> [DarkoWindowAaState] {
        screenLocked = locked
        return locked ? [] : retryPendingRestores()
    }

    /// The window server tore the stage display down (sleep, display arbitration): the window is already on some
    /// real display, so it goes where it belongs.
    @discardableResult
    public func stageDisplayLost() -> [DarkoWindowAaState] { releaseStage().map(offState) }

    /// The staged window home and the stage display gone at once; which window it was.
    private func releaseStage() -> [CGWindowID] {
        let staged = stage?.stagedWindowID
        keep(stage?.release())
        return staged.map { [$0] } ?? []
    }

    /// Quit and the signals: every window back, synchronously, the stage display removed at once
    /// (`WindowAaShutdown`'s restore). A way back that does not go through stays in the ledger file for
    /// the next launch.
    @discardableResult
    public func restoreAll() -> [DarkoWindowAaState] {
        let inPlace = stopInPlace(keeping: nil)
        return retryPending(after: inPlace + releaseStage())
    }

    /// First thing at launch: the ledger file's stranded windows put back (WindowLedgerStore.recoverAtLaunch).
    @discardableResult
    public func recoverAtLaunch() -> [WindowLedgerRecovery] {
        store.recoverAtLaunch(on: system)
    }
}

/// The resizer on the real Mac.
public typealias MacWindowAaResizer = WindowAaResizer<AXWindowAaSystem>

extension WindowAaResizer where S == AXWindowAaSystem {
    public convenience init(store: WindowLedgerStore, stageProvider: (any StageDisplayProviding)?, preferStage: Bool = false,
                            log: @escaping @MainActor (String) -> Void = { _ in }) {
        self.init(system: AXWindowAaSystem(sizer: WindowSizer(log: log)), store: store, stageProvider: stageProvider,
                  preferStage: preferStage, log: log)
    }
}
#endif
