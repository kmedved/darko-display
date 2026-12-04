// Derived from Sill (github.com/Saffsanity/sill) Sources/SillHost/WindowRestore.swift at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display: wrapped in #if os(macOS); made WindowRestore and every member public; Record is Codable and Sendable; Reason, Decision, Write, FitResult and Stopped are Sendable; Ledger and its Entry are Sendable when their handle is and gain a public init; Ledger gains adopt(_:entry:) (an entry put back whole, for a restore that failed and a window fitted again); the doc comments name darko-display's callers (WindowAaResizer, WindowStage, WindowLedgerStore) where Sill's named its coordinator.
// SPDX-License-Identifier: Apache-2.0

#if os(macOS)
public import CoreGraphics
import Foundation

/// A window the Host sized for a device goes back when it stops streaming (Sill's issue #57). Pure:
/// frames in, decisions out, and the two sequences that read and move a window (`fit`, `stop`) over
/// `Access`, which `AXWindowAaSystem` implements with Accessibility and the tests with a stand-in Mac.
/// `WindowAaResizer` calls them; `WindowLedgerStore` persists what they record so a crash can be
/// undone at the next launch.
///
/// In regular (in-place) mode Aa resizes the real window to the device's panel at the text scale it
/// asks for. The first fit records where the window was; when the window stops streaming (another
/// window or the Desktop picked, the last device gone, a stream that ended, Quit, a signal) it goes
/// back there, unless the person at the Mac has made it their own since: moved, it keeps its new
/// place and gets its own size back; resized, it is left alone. A window put on the stage display
/// takes the frame it would have gone back to as its way home (`homeForStage`).
///
/// Frames are global CG points with a top-left origin, as Accessibility and the window server give
/// them.
public enum WindowRestore {
    /// How far apart two frames, sizes or points may be and still be the same: Accessibility and the
    /// window server round differently, and an app may land a point off what it was asked.
    public static let tolerance: CGFloat = 2

    /// One window the Host has sized.
    public struct Record: Equatable, Codable, Sendable {
        /// The frame before the Host first touched it (Accessibility's, read just before the first resize).
        public var original: CGRect
        /// The frame the Host last left it at, as the app took it (read back after the resize: an app
        /// enforces a minimum, snaps to a grid, keeps the window on screen).
        public var set: CGRect
        /// The size the Host last asked for: an app that applies a size after answering the write reads
        /// back its old one, and is at this size by the time it stops streaming.
        public var asked: CGSize
        /// The window was away from where the Host left it when it was fitted again (the person at the
        /// Mac moved it, or its app did; `movedSince`): from then on it keeps its place when it goes back.
        public var moved: Bool

        public init(original: CGRect, set: CGRect, asked: CGSize, moved: Bool) {
            self.original = original
            self.set = set
            self.asked = asked
            self.moved = moved
        }
    }

    /// A fit: the Host resized the window from `before` and the app took `after`, asked for `asked`.
    /// The first makes the record; a later one (a rotation, another Aa step, a restart that resized it)
    /// keeps the original frame and notes a move since the last (`movedSince`).
    public static func fitted(_ r: Record?, before: CGRect, after: CGRect, asked: CGSize) -> Record {
        guard var r else { return Record(original: before, set: after, asked: asked, moved: false) }
        if movedSince(r, before) { r.moved = true }
        r.set = after
        r.asked = asked
        return r
    }

    /// Whether the window `r` describes was moved since the Host last fitted it, by the time it is at
    /// `now`. At the Host's size (read back or asked), when its top-left corner is elsewhere. At another
    /// size, the person resized it, and a resize from any edge or corner keeps the opposite edge where
    /// it was (with Option held, it moves the two apart or together): it moves the top-left corner
    /// without being a move, and the next fit undoes it (keeping that corner), so the window still goes
    /// back whole. A move then is both its left and right edges, or both its top and bottom, gone the
    /// same way from where the Host left it, at either of the Host's sizes (an app that applies a size
    /// after answering reads back its old one).
    public static func movedSince(_ r: Record, _ now: CGRect) -> Bool {
        if same(now.size, r.set.size) || same(now.size, r.asked) { return !same(now.origin, r.set.origin) }
        return shifted(from: r.set, to: now) && shifted(from: CGRect(origin: r.set.origin, size: r.asked), to: now)
    }

    /// Both edges of an axis gone the same way, more than `tolerance` each.
    public static func shifted(from a: CGRect, to b: CGRect) -> Bool {
        func went(_ near: CGFloat, _ far: CGFloat) -> Bool { abs(near) > tolerance && abs(far) > tolerance && (near > 0) == (far > 0) }
        return went(b.minX - a.minX, b.maxX - a.maxX) || went(b.minY - a.minY, b.maxY - a.maxY)
    }

    /// Why a window that stopped streaming is left as it is.
    public enum Reason: Equatable, Sendable {
        /// In a full-screen Space: it refuses moves and sizes, and leaving it is the person's call.
        case fullScreen
        /// Its size is no longer the Host's: resized on the Mac after the Host last fitted it.
        case resized
    }

    /// What becomes of a window when it stops streaming.
    public enum Decision: Equatable, Sendable {
        /// Closed, or its app quit: nothing left to restore.
        case gone
        /// Already where it would go: nothing to do.
        case home
        /// Where it was, as far as can be seen, but the Host's size may still be on its way: an app that
        /// applies a size after answering the write, stopped within that moment, would otherwise take it
        /// after this and keep it. The frame is written again, without a line.
        case settle(CGRect)
        case leave(Reason)
        /// Moved and sized to this frame: the original (`whole`), or its own size where it was moved.
        case restore(CGRect, whole: Bool)
    }

    /// The window `r` describes stops streaming, `current` its frame now (nil: gone), `area` the
    /// visible frame of the display it is on (for a moved window's nudge; nil: none).
    public static func decide(_ r: Record, current: CGRect?, fullScreen: Bool, area: CGRect?) -> Decision {
        guard let current else { return .gone }
        if fullScreen { return .leave(.fullScreen) }
        if same(current, r.original) {
            // The Host asked for another size and the app never showed it: on its way, or refused (an
            // app at its minimum). Writing the original again costs nothing in either case.
            if !same(r.asked, r.original.size), same(r.set.size, r.original.size) { return .settle(r.original) }
            return .home
        }
        // The Host's size is the one it read back or the one it asked for; anything else is the person's.
        guard same(current.size, r.set.size) || same(current.size, r.asked) else { return .leave(.resized) }
        if !r.moved, same(current.origin, r.set.origin) { return .restore(r.original, whole: true) }
        // Moved: its own size where it is, kept on its display as a fit keeps it.
        var target = CGRect(origin: current.origin, size: r.original.size)
        if let area { target.origin = keep(target, in: area) }
        return same(target, current) ? .home : .restore(target, whole: false)
    }

    /// The way home the stage keeps for a window the Host had fitted when it stages it
    /// (`WindowStage.prepare(…, home:)`): the frame it would have gone back to had it stopped streaming
    /// now. Nil: the stage takes the window's frame as it finds it (already home, left as it is, or gone).
    public static func homeForStage(_ d: Decision) -> CGRect? {
        switch d {
        case .restore(let frame, _), .settle(let frame): return frame
        case .gone, .home, .leave: return nil
        }
    }

    /// The origin that keeps `frame` inside `area`, moving it as little as possible. A frame bigger
    /// than the area keeps its top-left corner in it, so the title bar stays reachable. A fit's nudge
    /// and a moved window's way back.
    public static func keep(_ frame: CGRect, in area: CGRect) -> CGPoint {
        var origin = frame.origin
        if frame.maxX > area.maxX { origin.x = area.maxX - frame.width }
        if frame.maxY > area.maxY { origin.y = area.maxY - frame.height }
        origin.x = max(origin.x, area.minX)
        origin.y = max(origin.y, area.minY)
        return origin
    }

    public static func same(_ a: CGPoint, _ b: CGPoint) -> Bool { abs(a.x - b.x) <= tolerance && abs(a.y - b.y) <= tolerance }
    public static func same(_ a: CGSize, _ b: CGSize) -> Bool { abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance }
    public static func same(_ a: CGRect, _ b: CGRect) -> Bool { same(a.origin, b.origin) && same(a.size, b.size) }

    // MARK: Reading and moving a window

    /// What a write to a window's position or size came to.
    public enum Write: Equatable, Sendable {
        case done
        /// Accessibility's error: the app said no (a window that cannot be resized answers -25200), or
        /// the window is gone.
        case refused(Int32)
        /// No answer within the element's timeout (Accessibility's cannotComplete): a busy app may still
        /// apply it once it gets to it.
        case timedOut
    }

    /// The reads and writes a fit and a window's way back make: Accessibility on the Mac
    /// (`WindowSizer.AXWindows`, `AXWindowAaSystem`), a stand-in Mac in the tests. `W` is one window,
    /// as the ledger keeps it.
    public protocol Access {
        associatedtype W
        /// Accessibility's frame now; nil when it does not answer, or the window is gone.
        mutating func frame(_ w: W) -> CGRect?
        /// In a full-screen Space (AppKit's AXFullScreen).
        mutating func isFullScreen(_ w: W) -> Bool
        /// The window server still lists it (a closed window is not listed).
        mutating func isListed(_ w: W) -> Bool
        /// The visible frame of the display holding most of `r`; nil with no display.
        mutating func visibleArea(around r: CGRect) -> CGRect?
        mutating func setPosition(_ w: W, _ p: CGPoint) -> Write
        mutating func setSize(_ w: W, _ s: CGSize) -> Write
        /// Moves and sizes it to `frame` as the stage's restore does (position, size, position, one more
        /// try for a busy app, never left off every display): true when it went through, or there is
        /// nothing left to move.
        mutating func put(_ w: W, at frame: CGRect) -> Bool
        /// "Safari — Apple Developer" (`name(app:title:)`), for the lines.
        func name(_ w: W) -> String
    }

    /// What a fit (`fit`) came to.
    public enum FitResult: Equatable, Sendable {
        /// Not tried: the window is in a full-screen Space. It may refuse the writes or answer them and
        /// change nothing; recorded, the display's frame would be taken for the window's own.
        case fullScreen
        /// The app refused the size (Accessibility's error); a nudge made for it was put back.
        case refused(Int32)
        /// The Host resized it from `before` and it took `after`: Accessibility's frame, read back. When
        /// the size went through but its read-back did not, the frame it had where the Host put it, as a
        /// read-back that has not shown the size yet would be (the record's `asked` covers the size, as
        /// for an app that applies a size after answering). `timedOut`: the size went unanswered, the
        /// nudge was put back and `after` is `before`; a busy app may still take it.
        case fitted(before: CGRect, after: CGRect, timedOut: Bool)
    }

    /// One fit, once the window's element is matched: never of a window in full screen (nothing
    /// written); the frame before (`fallback`, the window server's, when Accessibility gives none), a
    /// nudge so the asked frame stays on its display (an app that clamps its frame to the screen would
    /// shrink the window instead of letting it move), the size, then the size the app took (a minimum,
    /// a grid) and a second nudge for that.
    public static func fit<A: Access>(_ w: A.W, to size: CGSize, fallback: CGRect, on a: inout A) -> FitResult {
        if a.isFullScreen(w) { return .fullScreen }
        let read = a.frame(w)
        let before = read ?? fallback
        let area = a.visibleArea(around: before)
        var nudgedFrom: CGPoint?
        var at = before.origin
        if let from = read?.origin, let area {
            let to = keep(CGRect(origin: from, size: size), in: area)
            // A window that will not move may still resize.
            if to != from, a.setPosition(w, to) == .done { nudgedFrom = from; at = to }
        }
        switch a.setSize(w, size) {
        case .done:
            break
        case .refused(let code):
            // The move was for the new size: without it, the window goes back where it was.
            if let nudgedFrom { _ = a.setPosition(w, nudgedFrom) }
            return .refused(code)
        case .timedOut:
            // A busy app may take the size once it gets to it: recorded as asked, from where it was.
            if let nudgedFrom { _ = a.setPosition(w, nudgedFrom) }
            return .fitted(before: before, after: before, timedOut: true)
        }
        // The write went through, the read-back did not: as if it had not shown the size yet.
        guard let took = a.frame(w) else { return .fitted(before: before, after: CGRect(origin: at, size: before.size), timedOut: false) }
        if let area {
            let to = keep(took, in: area)
            if to != took.origin, a.setPosition(w, to) == .done {
                return .fitted(before: before, after: a.frame(w) ?? CGRect(origin: to, size: took.size), timedOut: false)
            }
        }
        return .fitted(before: before, after: took, timedOut: false)
    }

    /// What became of one window that stopped streaming (`stop`), for the orchestrator's line and state.
    public struct Stopped: Equatable, Sendable {
        public let id: CGWindowID
        /// Nil: its app did not answer, and it was left where it is.
        public let decision: Decision?
        /// Whether the move the decision called for went through.
        public let done: Bool
        public let line: String?

        public init(id: CGWindowID, decision: Decision?, done: Bool, line: String?) {
            self.id = id
            self.decision = decision
            self.done = done
            self.line = line
        }
    }

    /// One window the Host fitted stops streaming: its frame now, the rule (`decide`) and the move that
    /// calls for, through the element its first fit matched. No frame from a window the window server
    /// no longer lists: gone. None from one it lists: its app does not answer (a beach ball), and the
    /// window is left with a line rather than have each write wait out a second.
    public static func stop<A: Access>(_ id: CGWindowID, _ w: A.W, _ r: Record, on a: inout A) -> Stopped {
        let name = a.name(w)
        guard let current = a.frame(w) else {
            if a.isListed(w) { return Stopped(id: id, decision: nil, done: false, line: notAnsweringLine(name: name)) }
            return Stopped(id: id, decision: .gone, done: false, line: nil)
        }
        let d = decide(r, current: current, fullScreen: a.isFullScreen(w), area: a.visibleArea(around: current))
        var done = false
        switch d {
        case .restore(let frame, _), .settle(let frame): done = a.put(w, at: frame)
        case .gone, .home, .leave: break
        }
        return Stopped(id: id, decision: d, done: done, line: line(d, name: name, current: current, done: done))
    }

    /// Where a window the Host fitted would go back to now (`stop`'s decision; nothing is moved), for
    /// the stage to keep as its way home when it takes the window; nil: as the stage finds it.
    public static func stageHome<A: Access>(_ w: A.W, _ r: Record, on a: inout A) -> CGRect? {
        guard let current = a.frame(w) else { return nil }
        return homeForStage(decide(r, current: current, fullScreen: a.isFullScreen(w), area: a.visibleArea(around: current)))
    }

    // MARK: A window entering or leaving full screen

    /// How many looks a streamed window entering or leaving full screen may be off the on-screen list
    /// and still stream.
    public static let fullScreenGrace = 3

    /// The window streaming in regular mode is missing from the on-screen list. A window entering or
    /// leaving full screen is off every list for a second or two, and stopping it then would decide its
    /// way back mid-change (still full screen, or at the display's frame: left at the device's size for
    /// good). So it keeps streaming through `fullScreenGrace` such looks when it was full screen when
    /// last listed (`wasFullScreen`) or, when the Host fitted it (`w`, its element), Accessibility says
    /// it is full screen now; unless it is gone (no frame, and the window server no longer lists it).
    /// Anything else stops at once.
    public static func keepsStreaming<A: Access>(_ w: A.W?, looks: Int, wasFullScreen: Bool, on a: inout A) -> Bool {
        guard looks <= fullScreenGrace else { return false }
        guard let w else { return wasFullScreen }
        if a.frame(w) == nil, !a.isListed(w) { return false }
        return wasFullScreen || a.isFullScreen(w)
    }

    /// Whether a listed frame is a full-screen window's: it covers one of `displays` (CG global
    /// frames), its top at the display's top, 98 % of it or more (a window filling the area under the
    /// menu bar covers 98 % of a laptop's display and must not count).
    public static func coversDisplay(_ frame: CGRect, _ displays: [CGRect]) -> Bool {
        displays.contains { d in
            let i = d.intersection(frame)
            guard !i.isNull, d.width > 0, d.height > 0 else { return false }
            return frame.minY <= d.minY + 1 && i.width * i.height >= 0.98 * d.width * d.height
        }
    }

    // MARK: The windows the Host sized

    /// The records by window ID, each with what the orchestrator needs to move the window (`Handle`: a
    /// `WindowSizer.Placement` there, anything in the tests). In memory; `WindowLedgerStore` keeps the
    /// persistent copy, which is acted on at the next launch only when provably untouched.
    public struct Ledger<Handle> {
        public struct Entry {
            public var record: Record
            /// The first fit's: an Accessibility element stays valid as long as its window exists.
            public let handle: Handle

            public init(record: Record, handle: Handle) {
                self.record = record
                self.handle = handle
            }
        }
        public private(set) var entries: [CGWindowID: Entry] = [:]

        public init() {}

        public var isEmpty: Bool { entries.isEmpty }

        public func record(_ id: CGWindowID) -> Record? { entries[id]?.record }

        /// A fit of window `id` (see `WindowRestore.fitted`).
        public mutating func fitted(_ id: CGWindowID, handle: Handle, before: CGRect, after: CGRect, asked: CGSize) {
            let old = entries[id]
            entries[id] = Entry(record: WindowRestore.fitted(old?.record, before: before, after: after, asked: asked),
                                handle: old?.handle ?? handle)
        }

        /// The windows that stop streaming when `keep` streams next (nil: none streams), taken out in
        /// window ID order, for the orchestrator to put back.
        public mutating func stopping(keeping keep: CGWindowID?) -> [(id: CGWindowID, entry: Entry)] {
            let ids = entries.keys.filter { $0 != keep }.sorted()
            var out: [(id: CGWindowID, entry: Entry)] = []
            for id in ids { if let e = entries.removeValue(forKey: id) { out.append((id, e)) } }
            return out
        }

        /// Window `id` went onto the stage, which now keeps its way home.
        public mutating func take(_ id: CGWindowID) -> Entry? { entries.removeValue(forKey: id) }

        /// Window `id`'s entry put back as it was (darko-display: a restore that did not go through, or
        /// a stage that gave the window back, before the window is fitted again).
        public mutating func adopt(_ id: CGWindowID, entry: Entry) { entries[id] = entry }

        /// Window `oldID` was replaced in place by another tab of the same window (`newID`, Sill's issue
        /// #366): the new tab inherits the fit record (the window's original frame before the Host sized
        /// it) with its own Accessibility handle.
        public mutating func transfer(from oldID: CGWindowID, to newID: CGWindowID, handle: Handle) {
            guard oldID != newID, let old = entries.removeValue(forKey: oldID) else { return }
            entries[newID] = Entry(record: old.record, handle: handle)
        }

        /// Every window that stops streaming when `keep` streams next (`stopping`) put back
        /// (`WindowRestore.stop`), but the one the stage holds (`staged`: only when Quit or a signal
        /// lands while the stage takes it), which goes home with the stage.
        public mutating func restore<A: Access>(keeping keep: CGWindowID?, staged: CGWindowID?, on a: inout A) -> [Stopped] where A.W == Handle {
            var out: [Stopped] = []
            for (id, entry) in stopping(keeping: keep) where id != staged {
                out.append(WindowRestore.stop(id, entry.handle, entry.record, on: &a))
            }
            return out
        }
    }

    // MARK: The log

    /// "Safari — Apple Developer", or the app alone for an untitled window.
    public static func name(app: String, title: String) -> String { title.isEmpty ? app : "\(app) — \(title)" }

    /// "(212,95,1280×800)", as the stage's lines give a frame.
    public static func text(_ r: CGRect) -> String {
        String(format: "(%.0f,%.0f,%.0f×%.0f)", r.minX, r.minY, r.width, r.height)
    }

    /// The orchestrator's one line about a window that stopped streaming: what it did, or why not. Nil
    /// when nothing happened as far as can be seen (gone, already home, or settled where it was).
    /// `done`: whether the restore went through.
    public static func line(_ d: Decision, name: String, current: CGRect?, done: Bool) -> String? {
        switch d {
        case .gone, .home, .settle:
            return nil
        case .leave(.fullScreen):
            return "Left \(name) as it is: it is full screen"
        case .leave(.resized):
            return "Left \(name) at \(current.map(text) ?? "its frame"): it was resized on the Mac"
        case .restore(let frame, let whole):
            guard done else { return "Could not restore \(name) to \(text(frame))" }
            return whole ? "Restored \(name) to \(text(frame))" : "Restored \(name) to \(text(frame)), its own size where it was moved"
        }
    }

    /// The line for a window whose app does not answer Accessibility at the stop (a beach ball): it is
    /// left where it is rather than have each write wait out its timeout.
    public static func notAnsweringLine(name: String) -> String {
        "Could not restore \(name): it is not answering Accessibility"
    }
}

extension WindowRestore.Ledger: Sendable where Handle: Sendable {}
extension WindowRestore.Ledger.Entry: Sendable where Handle: Sendable {}
#endif
