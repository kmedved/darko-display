// Copyright 2026 darko-display contributors. Licensed under the Apache License 2.0.
// SPDX-License-Identifier: Apache-2.0
//
// Per-window Aa's orchestrator on the Mac Host: one request from the device (WINDOW_AA_SET) in, one
// state out (WINDOW_AA_STATE), every window the Host moved put back when it stops being shared, Aa is
// turned off, the screen locks, Glass Act's own virtual display arrives, the Host quits or a signal
// lands; a crash is undone at the next launch from WindowLedgerStore. Two modes: in place (an
// Accessibility resize of the real window; built first, and the fallback) and stage (the window moved
// onto an extended virtual display of its own, WindowStage). Sill's rules (WindowRestore) decide every
// way back. System frameworks only: the app's glue (Apps/MacHost, MIT) maps the structs here onto
// DarkoKit's wire messages and supplies the stage's display from Glass Act's VirtualDisplay.
//
// Never a window moved without its way back on disk first (a `begin` or `willAsk` that fails refuses the
// request), never a window forgotten while it is full screen (kept pending, and in the ledger file, until it
// leaves full screen), and never a way home lost to a busy app (the stage's own failed puts come back here
// as pending).

#if os(macOS)
public import CoreGraphics
import Foundation

/// `WINDOW_AA_STATE.status`.
public enum WindowAaStatus: UInt8, Sendable, CaseIterable {
    /// Aa is off for the window, and it is back at its own frame.
    case off = 0
    case applied = 1
    /// The window cannot be resized (its app refused, its size is not settable, it is gone).
    case refused = 2
    case fullScreen = 3
    case noAccessibility = 4
    /// The window is not the one shared.
    case notShared = 5
    /// The screen is locked and the window did not answer.
    case locked = 6
    /// The app did not answer the size in time; it may still take it.
    case timedOut = 7
    /// Off, but the way back has not gone through yet (`restorePending`).
    case pending = 8
}

/// `WINDOW_AA_STATE.flags`.
public struct WindowAaFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    /// The window is larger than asked: its app's minimum, or the Host's 320×200 floor.
    public static let minClamped = WindowAaFlags(rawValue: 1 << 0)
    /// The window is smaller than asked: the display's visible area, or the app's maximum.
    public static let maxClamped = WindowAaFlags(rawValue: 1 << 1)
    /// The window is on the stage display.
    public static let staged = WindowAaFlags(rawValue: 1 << 2)
    /// A way back did not go through (a lock, a busy app): it is tried again on unlock.
    public static let restorePending = WindowAaFlags(rawValue: 1 << 3)
}

/// `WINDOW_AA_SET`, as the orchestrator takes it.
public struct WindowAaRequest: Equatable, Sendable {
    public var seq: UInt16
    public var windowID: CGWindowID
    public var enabled: Bool
    /// The text scale × 100 (50, 75, 100, 125, 150 on the wire; held to 25…400 here).
    public var aaX100: UInt16
    /// The device's pane in device points.
    public var paneWidth: UInt16
    public var paneHeight: UInt16

    public init(seq: UInt16 = 0, windowID: CGWindowID, enabled: Bool, aaX100: UInt16, paneWidth: UInt16, paneHeight: UInt16) {
        self.seq = seq
        self.windowID = windowID
        self.enabled = enabled
        self.aaX100 = aaX100
        self.paneWidth = paneWidth
        self.paneHeight = paneHeight
    }

    public var pane: CGSize { CGSize(width: CGFloat(paneWidth), height: CGFloat(paneHeight)) }
    public var scale: CGFloat { WindowAaGeometry.scale(aaX100: aaX100) }
}

/// `WINDOW_AA_STATE`, ready for the wire.
public struct WindowAaResult: Equatable, Sendable {
    public var seq: UInt16
    public var windowID: CGWindowID
    public var status: WindowAaStatus
    public var flags: WindowAaFlags
    /// The scale actually in effect, × 100: the pane over the window's real size (the smaller of the
    /// two sides' ratios, so a window that stopped at its minimum reports its real scale); 0 when off.
    public var appliedAaX100: UInt16
    /// The window's size in Mac points.
    public var actualWidth: UInt16
    public var actualHeight: UInt16
    /// The stage display while the window is on it; 0 otherwise.
    public var stageDisplayID: CGDirectDisplayID

    public init(seq: UInt16, windowID: CGWindowID, status: WindowAaStatus, flags: WindowAaFlags = [], appliedAaX100: UInt16 = 0,
                actualWidth: UInt16 = 0, actualHeight: UInt16 = 0, stageDisplayID: CGDirectDisplayID = 0) {
        self.seq = seq
        self.windowID = windowID
        self.status = status
        self.flags = flags
        self.appliedAaX100 = appliedAaX100
        self.actualWidth = actualWidth
        self.actualHeight = actualHeight
        self.stageDisplayID = stageDisplayID
    }

    public var minClamped: Bool { flags.contains(.minClamped) }
    public var maxClamped: Bool { flags.contains(.maxClamped) }
    public var staged: Bool { flags.contains(.staged) }
    public var restorePending: Bool { flags.contains(.restorePending) }
}

/// `WINDOW_AA_CAPS`.
public struct WindowAaCaps: Equatable, Sendable {
    public var accessibility: Bool
    /// A stage can be made now (the SPI is there, Glass Act's own virtual display is not).
    public var stageAvailable: Bool
    /// Aa uses the stage (the Host's setting is on and it is available).
    public var stageEnabled: Bool
    public var stageDisplayID: CGDirectDisplayID

    public init(accessibility: Bool, stageAvailable: Bool, stageEnabled: Bool, stageDisplayID: CGDirectDisplayID) {
        self.accessibility = accessibility
        self.stageAvailable = stageAvailable
        self.stageEnabled = stageEnabled
        self.stageDisplayID = stageDisplayID
    }

    /// b0 accessibility, b1 stageAvailable, b2 stageEnabled.
    public var flags: UInt8 { (accessibility ? 1 : 0) | (stageAvailable ? 2 : 0) | (stageEnabled ? 4 : 0) }
}

/// Which way Aa sizes a window.
public enum WindowAaMode: Sendable, Equatable {
    /// An Accessibility resize of the real window where it is.
    case inPlace
    /// The window moved onto the stage's extended virtual display.
    case stage
}

/// Per-window Aa's arithmetic. Pure.
public enum WindowAaGeometry {
    /// The least window in-place Aa asks for.
    public static let minWindow = CGSize(width: 320, height: 200)
    /// How far apart two sizes may be and still be the same (WindowRestore's tolerance).
    public static let tolerance: CGFloat = WindowRestore.tolerance

    /// `aaX100` as a scale, held to 0.25…4.
    public static func scale(aaX100: UInt16) -> CGFloat { CGFloat(min(max(aaX100, 25), 400)) / 100 }

    /// In place: the pane ÷ the scale, held to `minWindow`…`visible` (the display's visible area), and
    /// whether either hold bit.
    public static func inPlaceSize(pane: CGSize, aaX100: UInt16, visible: CGSize?) -> (size: CGSize, minClamped: Bool, maxClamped: Bool) {
        let s = scale(aaX100: aaX100)
        var size = CGSize(width: (pane.width / s).rounded(), height: (pane.height / s).rounded())
        var minClamped = false, maxClamped = false
        if size.width < minWindow.width { size.width = minWindow.width; minClamped = true }
        if size.height < minWindow.height { size.height = minWindow.height; minClamped = true }
        if let visible, visible.width > 0, visible.height > 0 {
            if size.width > visible.width { size.width = visible.width; maxClamped = true }
            if size.height > visible.height { size.height = visible.height; maxClamped = true }
        }
        return (size, minClamped, maxClamped)
    }

    /// The scale in effect for a window of `actual` points shown in a pane of `pane` points, × 100:
    /// the pane over the window, the smaller side's ratio (the device fits the whole window).
    public static func appliedAaX100(pane: CGSize, actual: CGSize) -> UInt16 {
        guard actual.width > 0, actual.height > 0, pane.width > 0, pane.height > 0 else { return 0 }
        let ratio = min(pane.width / actual.width, pane.height / actual.height)
        guard ratio.isFinite else { return 0 }
        return UInt16(clamping: Int((100 * ratio).rounded()))
    }

    /// Points as the wire's u16 (rounded, held to 0…65535).
    public static func points(_ v: CGFloat) -> UInt16 {
        guard v.isFinite else { return 0 }
        return UInt16(clamping: Int(v.rounded()))
    }

    /// How a fit's frame compares with the size asked.
    public static func clamps(asked: CGSize, took: CGSize) -> WindowAaFlags {
        var flags: WindowAaFlags = []
        if took.width > asked.width + tolerance || took.height > asked.height + tolerance { flags.insert(.minClamped) }
        if took.width < asked.width - tolerance || took.height < asked.height - tolerance { flags.insert(.maxClamped) }
        return flags
    }
}

/// The orchestrator. Main actor (Accessibility's main-thread state, the stage, NSScreen). Results
/// come back as `WindowAaResult`s for the glue to send; changes the device did not ask for (a window
/// going back) come back from the event methods as the windows they touched.
@MainActor
public final class WindowAaResizer<S: WindowAaSystem> {
    /// A way back that did not go through: tried again on unlock, at the next capture change, at Quit.
    struct Pending {
        let handle: S.W
        let record: WindowRestore.Record
        let staged: Bool
    }

    public let system: S
    public let store: WindowLedgerStore
    public let stage: WindowStage<S>?
    /// The Host's setting: use the stage when it can be used.
    public var preferStage: Bool
    /// The window Glass Act shares (single-window mode); nil for a whole display.
    public private(set) var sharedWindowID: CGWindowID?
    /// The screen lock as `screenLockChanged` last said.
    public private(set) var screenLocked = false
    private var ledger = WindowRestore.Ledger<S.W>()
    private var pending: [CGWindowID: Pending] = [:]
    private var requests: [CGWindowID: WindowAaRequest] = [:]
    /// The last state sent for each window.
    public private(set) var states: [CGWindowID: WindowAaResult] = [:]
    /// Called just before the stage warps the Mac's cursor home (a staged window going back while the cursor
    /// is on the stage display): that motion is the Host's own, not someone at the Mac taking the pointer
    /// (the glue tells whatever watches for local input). Never called while locked or off the console: the
    /// cursor is not warped then (`isLocked`).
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
        stage?.mayMakeDisplay = { [weak self] in self.map { !$0.isLocked } ?? false }
        // Locked or off the console the cursor is the lock screen's or another user's: never warped then.
        stage?.mayWarp = { [weak self] in self.map { !$0.isLocked } ?? false }
        stage?.onWarp = { [weak self] in self?.onWarp?() }
    }

    public var isLocked: Bool { screenLocked || system.isScreenLocked() }
    /// Windows whose way back is still to go through.
    public var restorePending: Set<CGWindowID> { Set(pending.keys) }
    /// Windows fitted in place now.
    public var fittedInPlace: Set<CGWindowID> { Set(ledger.entries.keys) }
    public func state(of windowID: CGWindowID) -> WindowAaResult? { states[windowID] }

    /// `WINDOW_AA_CAPS` now.
    public var caps: WindowAaCaps {
        let available = stage.map { $0.provider.isAvailable && !$0.provider.hostVirtualDisplayActive && $0.disabledReason == nil } ?? false
        return WindowAaCaps(accessibility: system.isTrusted(), stageAvailable: available, stageEnabled: preferStage && available,
                            stageDisplayID: stage?.displayID ?? 0)
    }

    /// The mode the next request would use.
    public var mode: WindowAaMode {
        guard preferStage, let stage else { return .inPlace }
        guard stage.provider.isAvailable, !stage.provider.hostVirtualDisplayActive, !isLocked, stage.disabledReason == nil else { return .inPlace }
        return .stage
    }

    // MARK: Requests

    /// One `WINDOW_AA_SET`: the stage when it can be used (falling back to in place when it cannot be
    /// made, is locked, or Glass Act's own virtual display exists), else in place; `enabled == false`
    /// puts the window back (it stays shared).
    public func apply(_ r: WindowAaRequest) async -> WindowAaResult {
        if let early = admit(r) { return early }
        if !r.enabled { return await turnOff(r) }
        if mode == .stage {
            switch await applyStaged(r) {
            case .result(let result): return result
            case .fallback(let why): log("Per-window Aa: window \(r.windowID) is resized in place instead of staged: \(why).")
            }
        }
        return fitInPlace(r)
    }

    /// `apply` in place only, synchronously (no stage; a staged window is sent home first).
    public func applyInPlace(_ r: WindowAaRequest) -> WindowAaResult {
        if let early = admit(r) { return early }
        if !r.enabled { return turnOffNow(r) }
        return fitInPlace(r)
    }

    private func admit(_ r: WindowAaRequest) -> WindowAaResult? {
        requests[r.windowID] = r
        guard system.isTrusted() else { return finish(r, .noAccessibility) }
        guard r.windowID != 0, r.windowID == sharedWindowID else { return finish(r, .notShared) }
        return nil
    }

    private func finish(_ r: WindowAaRequest, _ status: WindowAaStatus, flags: WindowAaFlags = [], actual: CGSize? = nil,
                        applied: UInt16 = 0, stageDisplayID: CGDirectDisplayID = 0) -> WindowAaResult {
        var flags = flags
        if pending[r.windowID] != nil { flags.insert(.restorePending) }
        let result = WindowAaResult(seq: r.seq, windowID: r.windowID, status: status, flags: flags, appliedAaX100: applied,
                                    actualWidth: WindowAaGeometry.points(actual?.width ?? 0),
                                    actualHeight: WindowAaGeometry.points(actual?.height ?? 0), stageDisplayID: stageDisplayID)
        states[r.windowID] = result
        return result
    }

    /// The state of a window that is not (or no longer) Aa'd: off, or pending its way back.
    private func offState(_ id: CGWindowID) -> WindowAaResult {
        let r = requests[id] ?? WindowAaRequest(windowID: id, enabled: false, aaX100: 100, paneWidth: 0, paneHeight: 0)
        return finish(r, pending[id] == nil ? .off : .pending, actual: system.listedWindow(id)?.bounds.size)
    }

    // MARK: In place

    private func fitInPlace(_ r: WindowAaRequest) -> WindowAaResult {
        let id = r.windowID
        // The stage cannot be used any more (Glass Act's own display, a lock, the setting): home first.
        if stage?.stagedWindowID == id { takeBackFromStage() }
        guard r.paneWidth > 0, r.paneHeight > 0 else { return finish(r, .refused) }
        var a = system
        // A way back that did not go through: the window is fitted again from where it is, the frame
        // it goes back to kept.
        if ledger.entries[id] == nil, let p = pending[id] {
            var record = p.record
            if p.staged {
                // Where the stage's way home left it, read now: a busy app that does not answer keeps its
                // stage record (the in-place rule would take the stage's coordinates for the Host's frame).
                guard let now = a.frame(p.handle) else {
                    log(WindowRestore.notAnsweringLine(name: a.name(p.handle)))
                    return finish(r, isLocked ? .locked : .timedOut, actual: system.listedWindow(id)?.bounds.size)
                }
                record = WindowRestore.Record(original: p.record.original, set: now, asked: now.size, moved: false)
                // Off the stage now: the file's entry follows (recovery takes Sill's in-place rule for it).
                guard store.begin(store.makeEntry(windowID: id, handle: p.handle, record: record, pendingAsked: nil,
                                                  staged: false, on: system)) else {
                    return refusedUnrecorded(r, name: a.name(p.handle), actual: now.size)
                }
            }
            pending.removeValue(forKey: id)
            ledger.adopt(id, entry: .init(record: record, handle: p.handle))
        }
        let handle: S.W
        if let e = ledger.entries[id] {
            handle = e.handle
        } else if let h = system.handle(for: id) {
            handle = h
        } else {
            return finish(r, .refused)
        }
        if a.isFullScreen(handle) { return finish(r, .fullScreen, actual: a.frame(handle)?.size) }
        guard system.isSizeSettable(handle) else { return finish(r, .refused, actual: a.frame(handle)?.size) }
        guard let before = a.frame(handle) ?? system.listedWindow(id)?.bounds else { return finish(r, .refused) }
        let g = WindowAaGeometry.inPlaceSize(pane: r.pane, aaX100: r.aaX100, visible: a.visibleArea(around: before)?.size)
        let hadRecord = ledger.record(id) != nil

        // Write-ahead: on disk before the first Accessibility write. Not on disk: not moved (a crash now
        // would strand it with no way back).
        let written: Bool
        if hadRecord {
            written = store.willAsk(id, size: g.size)
        } else {
            let r0 = WindowRestore.Record(original: before, set: before, asked: before.size, moved: false)
            written = store.begin(store.makeEntry(windowID: id, handle: handle, record: r0, pendingAsked: g.size, staged: false, on: system))
        }
        guard written else { return refusedUnrecorded(r, name: a.name(handle), actual: before.size) }
        switch WindowRestore.fit(handle, to: g.size, fallback: before, on: &a) {
        case .fullScreen:
            store.abandon(id, hadRecord: hadRecord)
            return finish(r, .fullScreen, actual: before.size)
        case .refused(let code):
            store.abandon(id, hadRecord: hadRecord)
            log("Per-window Aa: \(a.name(handle)) refused the size (error \(code)).")
            return finish(r, isLocked ? .locked : .refused, actual: before.size)
        case .fitted(let b, let after, let timedOut):
            ledger.fitted(id, handle: handle, before: b, after: after, asked: g.size)
            if let record = ledger.record(id) { store.fitted(id, record: record) }
            var flags: WindowAaFlags = []
            if g.minClamped { flags.insert(.minClamped) }
            if g.maxClamped { flags.insert(.maxClamped) }
            if !timedOut { flags.formUnion(WindowAaGeometry.clamps(asked: g.size, took: after.size)) }
            let status: WindowAaStatus = timedOut ? (isLocked ? .locked : .timedOut) : .applied
            return finish(r, status, flags: flags, actual: after.size,
                          applied: WindowAaGeometry.appliedAaX100(pane: r.pane, actual: after.size))
        }
    }

    /// A request refused because the window's way back could not be written to the ledger file.
    private func refusedUnrecorded(_ r: WindowAaRequest, name: String, actual: CGSize) -> WindowAaResult {
        log("Per-window Aa: \(name) is left as it is: its way back couldn't be written to the window ledger"
            + " (\(store.lastWriteError ?? "unknown error")).")
        return finish(r, .refused, actual: actual)
    }

    // MARK: Stage

    private enum Staging {
        case result(WindowAaResult)
        case fallback(String)
    }

    private func applyStaged(_ r: WindowAaRequest) async -> Staging {
        guard let stage else { return .fallback("no stage") }
        let id = r.windowID
        guard r.paneWidth > 0, r.paneHeight > 0 else { return .result(finish(r, .refused)) }
        // A way back still to go through is tried first; the stage takes only a window that is home.
        if pending[id] != nil {
            retry(id)
            if pending[id] != nil { return .fallback("its way back is still pending") }
        }
        var a = system
        let handle: S.W
        if let h = stage.handle(of: id) {
            handle = h
        } else if let e = ledger.entries[id] {
            handle = e.handle
        } else if let h = system.handle(for: id) {
            handle = h
        } else {
            return .result(finish(r, .refused))
        }
        if a.isFullScreen(handle) { return .result(finish(r, .fullScreen, actual: a.frame(handle)?.size)) }
        let own = a.frame(handle)?.size ?? system.listedWindow(id)?.bounds.size ?? r.pane
        let wanted = VirtualDisplaySize.windowSize(panel: r.pane, scale: r.scale, own: own)
        let envelope = VirtualDisplaySize.envelope(panel: r.pane, windowSize: wanted)
        // A window fitted in place takes the frame it would have gone back to onto the stage.
        var taken: WindowRestore.Ledger<S.W>.Entry?
        var home: CGRect?
        if stage.stagedWindowID != id, let e = ledger.take(id) {
            taken = e
            home = WindowRestore.stageHome(e.handle, e.record, on: &a)
        }
        do {
            let placed = try await stage.prepare(windowID: id, handle: handle, wanted: wanted, envelope: envelope, home: home)
            adoptUnsettled(from: stage)
            var flags: WindowAaFlags = [.staged]
            flags.formUnion(WindowAaGeometry.clamps(asked: wanted, took: placed.frame.size))
            return .result(finish(r, .applied, flags: flags, actual: placed.frame.size,
                                  applied: WindowAaGeometry.appliedAaX100(pane: r.pane, actual: placed.frame.size),
                                  stageDisplayID: placed.displayID))
        } catch {
            // Sent home by the stage, the put not gone through (a busy app): pending, its original frame kept.
            adoptUnsettled(from: stage)
            // Untouched by the stage (it failed before moving it): the in-place fit stands.
            if pending[id] == nil, let taken, let now = a.frame(taken.handle),
               WindowRestore.same(now.size, taken.record.set.size) || WindowRestore.same(now.size, taken.record.asked) {
                ledger.adopt(id, entry: taken)
                if store.entry(id)?.staged != false {
                    store.begin(store.makeEntry(windowID: id, handle: taken.handle, record: taken.record, pendingAsked: nil, staged: false, on: system))
                }
            }
            switch error {
            case .fullScreen:
                return .result(finish(r, .fullScreen, actual: a.frame(handle)?.size))
            case .accessibilityOff:
                return .result(finish(r, .noAccessibility))
            default:
                if stage.stagedWindowID == nil, stage.display != nil { stage.destroyDisplay() }
                return .fallback(error.description)
            }
        }
    }

    /// The windows the stage sent home inside `prepare` whose put did not go through (a busy app timed it
    /// out): pending, so the next look (an unlock, a capture change, the next step, Quit) puts them back
    /// to their original frame, never to wherever they were left.
    private func adoptUnsettled(from stage: WindowStage<S>) {
        for released in stage.takeUnsettled() where released.windowID != stage.stagedWindowID {
            log("Per-window Aa: \(released.windowID)'s way home didn't go through; it is tried again.")
            pending[released.windowID] = Pending(handle: released.handle, record: released.record, staged: true)
        }
    }

    /// The staged window home and the stage display gone at once (the stage can no longer be used).
    private func takeBackFromStage() {
        guard let stage, let released = stage.release(), !released.done else { return }
        pending[released.windowID] = Pending(handle: released.handle, record: released.record, staged: true)
    }

    // MARK: Off

    private func turnOff(_ r: WindowAaRequest) async -> WindowAaResult {
        if let stage, stage.stagedWindowID == r.windowID, let released = await stage.releaseHome(), !released.done {
            pending[released.windowID] = Pending(handle: released.handle, record: released.record, staged: true)
        }
        return finishOff(r)
    }

    private func turnOffNow(_ r: WindowAaRequest) -> WindowAaResult {
        if stage?.stagedWindowID == r.windowID { takeBackFromStage() }
        return finishOff(r)
    }

    private func finishOff(_ r: WindowAaRequest) -> WindowAaResult {
        let id = r.windowID
        if let e = ledger.take(id) {
            var a = system
            settle(WindowRestore.stop(id, e.handle, e.record, on: &a), handle: e.handle, record: e.record, staged: false)
        } else if pending[id] != nil {
            retry(id)
        }
        return finish(r, pending[id] == nil ? .off : .pending, actual: system.listedWindow(id)?.bounds.size)
    }

    // MARK: Ways back

    /// What a way back came to: finished (back, gone, home, or resized by the person) drops the window
    /// from both ledgers; anything else keeps it pending. Full screen is not finished: macOS gives the
    /// window its windowed frame (the Host's size) back when it leaves full screen, so it stays pending,
    /// and in the ledger file, to go back then (the next unlock, capture change, Space change, Quit, or
    /// launch).
    @discardableResult
    private func settle(_ stopped: WindowRestore.Stopped, handle: S.W, record: WindowRestore.Record, staged: Bool) -> Bool {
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
        return finished
    }

    private func retry(_ id: CGWindowID) {
        guard let p = pending[id] else { return }
        var a = system
        if p.staged {
            let current = a.frame(p.handle)
            if current == nil, a.isListed(p.handle) {
                log(WindowRestore.notAnsweringLine(name: a.name(p.handle)))
                return
            }
            let decision = WindowLedgerRecoveryRule.stagedDecision(p.record, current: current,
                                                                   fullScreen: current != nil && a.isFullScreen(p.handle))
            var done = false
            if case .restore(let frame, _) = decision { done = a.put(p.handle, at: frame) }
            let line = WindowRestore.line(decision, name: a.name(p.handle), current: current, done: done)
            settle(WindowRestore.Stopped(id: id, decision: decision, done: done, line: line), handle: p.handle, record: p.record, staged: true)
        } else {
            settle(WindowRestore.stop(id, p.handle, p.record, on: &a), handle: p.handle, record: p.record, staged: false)
        }
    }

    /// Every pending way back tried again (an unlock); the windows' states.
    @discardableResult
    public func retryPendingRestores() -> [WindowAaResult] {
        let ids = pending.keys.sorted()
        for id in ids { retry(id) }
        return ids.map(offState)
    }

    // MARK: Events

    /// Glass Act shares another window (`windowID`), or a whole display (nil or 0): every other window
    /// goes back (`Ledger.restore(keeping:)`), the stage after StageRelease's wait. A reconnect within
    /// the Host's grace keeps the shared window as it is.
    @discardableResult
    public func captureTargetChanged(windowID: CGWindowID?) async -> [WindowAaResult] {
        let keep = windowID == 0 ? nil : windowID
        sharedWindowID = keep
        var touched: [CGWindowID] = []
        var a = system
        for (id, e) in ledger.stopping(keeping: keep) {
            settle(WindowRestore.stop(id, e.handle, e.record, on: &a), handle: e.handle, record: e.record, staged: false)
            touched.append(id)
        }
        if let stage {
            if let staged = stage.stagedWindowID, staged != keep {
                if let released = await stage.releaseHome(), !released.done {
                    pending[released.windowID] = Pending(handle: released.handle, record: released.record, staged: true)
                }
                touched.append(staged)
            } else if stage.stagedWindowID == nil, stage.display != nil {
                await stage.releaseHome()
            }
        }
        for id in pending.keys.sorted() {
            retry(id)
            touched.append(id)
        }
        var seen = Set<CGWindowID>()
        return touched.filter { seen.insert($0).inserted }.map(offState)
    }

    /// Glass Act's own virtual display came (`active`) or went: when it comes, the stage goes at once
    /// (its `mirror(true)` would mirror the stage too); Aa falls back to in place from then on.
    @discardableResult
    public func hostVirtualDisplayChanged(active: Bool) -> [WindowAaResult] {
        guard active, let stage, stage.display != nil || stage.stagedWindowID != nil else { return [] }
        let staged = stage.stagedWindowID
        if let released = stage.release(), !released.done {
            pending[released.windowID] = Pending(handle: released.handle, record: released.record, staged: true)
        }
        log("Per-window Aa: the Host's own virtual display arrived; the stage is gone.")
        return staged.map { [offState($0)] } ?? []
    }

    /// The screen locked or unlocked. A lock changes nothing here (the Host's revert to a whole display
    /// arrives as `captureTargetChanged(0)`); an unlock tries every pending way back again.
    @discardableResult
    public func screenLockChanged(locked: Bool) -> [WindowAaResult] {
        screenLocked = locked
        guard !locked else { return [] }
        return retryPendingRestores()
    }

    /// The window server tore the stage display down (sleep, display arbitration): the glue says so.
    @discardableResult
    public func stageDisplayLost() -> [WindowAaResult] {
        guard let stage else { return [] }
        let staged = stage.stagedWindowID
        if let released = stage.displayLost(), !released.done {
            pending[released.windowID] = Pending(handle: released.handle, record: released.record, staged: true)
        }
        return staged.map { [offState($0)] } ?? []
    }

    /// Quit and the signals: every window back, synchronously, the stage display removed at once
    /// (`WindowAaShutdown`'s restore). A way back that does not go through stays in the ledger file for
    /// the next launch.
    @discardableResult
    public func restoreAll() -> [WindowAaResult] {
        var touched: [CGWindowID] = []
        var a = system
        for (id, e) in ledger.stopping(keeping: nil) {
            settle(WindowRestore.stop(id, e.handle, e.record, on: &a), handle: e.handle, record: e.record, staged: false)
            touched.append(id)
        }
        if let stage {
            let staged = stage.stagedWindowID
            if let released = stage.release(), !released.done {
                pending[released.windowID] = Pending(handle: released.handle, record: released.record, staged: true)
            }
            if let staged { touched.append(staged) }
        }
        for id in pending.keys.sorted() {
            retry(id)
            touched.append(id)
        }
        var seen = Set<CGWindowID>()
        return touched.filter { seen.insert($0).inserted }.map(offState)
    }

    /// First thing at launch (`DarkoHostExtension.hostDidLaunch`): the ledger file's stranded windows
    /// put back (WindowLedgerStore.recoverAtLaunch).
    @discardableResult
    public func recoverAtLaunch() -> [WindowLedgerRecovery] {
        store.recoverAtLaunch(on: system)
    }
}

/// The resizer on the real Mac.
public typealias MacWindowAaResizer = WindowAaResizer<AXWindowAaSystem>

extension WindowAaResizer where S == AXWindowAaSystem {
    /// Accessibility through `WindowSizer`, the ledger at `WindowLedgerStore.defaultURL`, the stage's
    /// display from `stageProvider` (the app's glue over Glass Act's VirtualDisplay; nil: in place only).
    public convenience init(store: WindowLedgerStore, stageProvider: (any StageDisplayProviding)?, preferStage: Bool = false,
                            log: @escaping @MainActor (String) -> Void = { _ in }) {
        self.init(system: AXWindowAaSystem(sizer: WindowSizer(log: log)), store: store, stageProvider: stageProvider,
                  preferStage: preferStage, log: log)
    }
}
#endif
