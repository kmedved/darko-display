// Derived from Sill (github.com/Saffsanity/sill) Tests/checks/window-restore/main.swift at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display.
// SPDX-License-Identifier: Apache-2.0

#if os(macOS)
import CoreGraphics
import Foundation
import SillWindowResize
import Testing

// WindowRestore: a window the Host sized for a device goes back when it stops streaming. The rule at its edges
// (`keep`, `fitted`, `decide` for every outcome, `homeForStage`, the ledger, the lines), then the two sequences
// that read and move a window, `fit` and `stop`, with `stageHome`, against a stand-in window that logs every call.

private func P(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
private func S(_ w: CGFloat, _ h: CGFloat) -> CGSize { CGSize(width: w, height: h) }

private let area = R(0, 25, 1512, 920)        // a laptop's display below its menu bar, above its Dock
private let O = R(100, 100, 1200, 800)        // the window as the person had it
private let Sz = S(800, 500)                  // what the device's panel asks for
private let Sf = R(100, 100, 800, 500)        // where Sill left it
private let first = WindowRestore.fitted(nil, before: O, after: Sf, asked: Sz)
private let lagging = WindowRestore.fitted(nil, before: O, after: O, asked: Sz)

private func decide(_ r: WindowRestore.Record, _ current: CGRect?, fullScreen: Bool = false, area a: CGRect? = area) -> WindowRestore.Decision {
    WindowRestore.decide(r, current: current, fullScreen: fullScreen, area: a)
}

// MARK: The sequences' stand-in

/// A stand-in window for the sequences' cases: its frame and answers, every call logged in order.
private final class One: WindowRestore.Access {
    var at: CGRect?                       // Accessibility's frame; nil: no answer, or gone
    let full: Bool
    let listed: Bool
    let screen: CGRect?
    let positionAnswer: WindowRestore.Write
    let sizeAnswer: WindowRestore.Write
    let minimum: CGSize                   // the app's minimum: what it takes for a smaller size
    let putAnswer: Bool
    let readBackFails: Bool               // the read right after a size write that went through gets no answer
    private var failNext = false
    var calls: [String] = []

    init(at: CGRect?, full: Bool = false, listed: Bool = true, screen: CGRect? = area,
         positionAnswer: WindowRestore.Write = .done, sizeAnswer: WindowRestore.Write = .done, minimum: CGSize = .zero,
         putAnswer: Bool = true, readBackFails: Bool = false) {
        self.at = at
        self.full = full
        self.listed = listed
        self.screen = screen
        self.positionAnswer = positionAnswer
        self.sizeAnswer = sizeAnswer
        self.minimum = minimum
        self.putAnswer = putAnswer
        self.readBackFails = readBackFails
    }

    func frame(_ w: Int) -> CGRect? {
        calls.append("frame")
        if failNext { failNext = false; return nil }
        return at
    }
    func isFullScreen(_ w: Int) -> Bool { calls.append("fullScreen"); return full }
    func isListed(_ w: Int) -> Bool { calls.append("listed"); return listed }
    func visibleArea(around r: CGRect) -> CGRect? { screen }
    func setPosition(_ w: Int, _ p: CGPoint) -> WindowRestore.Write {
        calls.append("position \(Int(p.x)),\(Int(p.y))")
        if positionAnswer == .done { at?.origin = p }
        return positionAnswer
    }
    func setSize(_ w: Int, _ s: CGSize) -> WindowRestore.Write {
        calls.append("size \(Int(s.width))×\(Int(s.height))")
        if sizeAnswer == .done {
            at?.size = CGSize(width: max(s.width, minimum.width), height: max(s.height, minimum.height))
            failNext = readBackFails
        }
        return sizeAnswer
    }
    func put(_ w: Int, at f: CGRect) -> Bool {
        calls.append("put \(WindowRestore.text(f))")
        if putAnswer { at = f }
        return putAnswer
    }
    func name(_ w: Int) -> String { "App — Doc" }
}

@Suite("WindowRestore: the rule and the sequences (Sill's window-restore check)")
struct WindowRestoreRuleTests {
    @Test("keep at every edge")
    func keep() {
        #expect(WindowRestore.keep(R(100, 100, 800, 500), in: area) == P(100, 100), "keep: inside stays")
        #expect(WindowRestore.keep(R(900, 100, 800, 500), in: area) == P(712, 100), "keep: off the right edge comes left")
        #expect(WindowRestore.keep(R(100, 600, 800, 500), in: area) == P(100, 445), "keep: off the bottom comes up")
        #expect(WindowRestore.keep(R(-50, 100, 800, 500), in: area) == P(0, 100), "keep: off the left edge comes right")
        #expect(WindowRestore.keep(R(100, 10, 800, 500), in: area) == P(100, 25), "keep: under the menu bar comes down")
        #expect(WindowRestore.keep(R(300, 100, 2000, 500), in: area) == P(0, 100), "keep: wider than the area keeps its left edge in it")
        #expect(WindowRestore.keep(R(100, 300, 800, 1200), in: area) == P(100, 25), "keep: taller than the area keeps its top in it")
        #expect(WindowRestore.keep(R(712, 445, 800, 500), in: area) == P(712, 445), "keep: exactly at the right and bottom edges stays")
        #expect(WindowRestore.keep(R(1400, 900, 800, 500), in: area) == P(712, 445), "keep: off two edges comes in on both")
        #expect(WindowRestore.keep(R(2000, 100, 300, 200), in: R(1512, 0, 1920, 1080)) == P(2000, 100), "keep: a second display's area")
    }

    @Test("fitted, movedSince and shifted")
    func fitted() {
        #expect(first == WindowRestore.Record(original: O, set: Sf, asked: Sz, moved: false), "fitted: the first records where it was")
        let refit = WindowRestore.fitted(first, before: Sf, after: R(100, 100, 500, 800), asked: S(500, 800))
        #expect(refit == WindowRestore.Record(original: O, set: R(100, 100, 500, 800), asked: S(500, 800), moved: false),
                "fitted: a rotation keeps the original, takes the new frame and size asked")
        #expect(WindowRestore.fitted(first, before: R(102, 98, 800, 500), after: R(102, 98, 640, 400), asked: S(640, 400)).moved == false,
                "fitted: 2 pt from where Sill left it is not a move")
        #expect(WindowRestore.fitted(first, before: R(102.5, 100, 800, 500), after: R(102.5, 100, 640, 400), asked: S(640, 400)).moved == true,
                "fitted: 2.5 pt across is a move")
        #expect(WindowRestore.fitted(first, before: R(100, 103, 800, 500), after: R(100, 103, 640, 400), asked: S(640, 400)).moved == true,
                "fitted: 3 pt down is a move")
        let movedOnce = WindowRestore.fitted(first, before: R(300, 200, 800, 500), after: R(300, 200, 640, 400), asked: S(640, 400))
        let afterMove = WindowRestore.fitted(movedOnce, before: R(300, 200, 640, 400), after: R(300, 200, 800, 500), asked: Sz)
        #expect(afterMove.moved == true, "fitted: a move stays noted through a later fit in place")
        #expect(afterMove.original == O, "fitted: the original survives every later fit")
        #expect(WindowRestore.fitted(first, before: R(100, 100, 1000, 700), after: Sf, asked: Sz) == WindowRestore.Record(original: O, set: Sf, asked: Sz, moved: false),
                "fitted: a resize on the Mac that a re-fit undid is forgotten (no move)")
        // A resize from another edge or corner moves the top-left corner and keeps the opposite edges: no move.
        // Sill left it at (100,100,800×500): right edge 900, bottom 600.
        for (what, before) in [("the left edge", R(-20, 100, 920, 500)), ("the top edge", R(100, 40, 800, 560)),
                               ("the top-left corner", R(-20, 40, 920, 560)), ("the top-right corner", R(100, 40, 1000, 560)),
                               ("the bottom-left corner", R(-20, 100, 920, 700)), ("the left edge inwards", R(400, 100, 500, 500))] {
            let r = WindowRestore.fitted(first, before: before, after: CGRect(origin: before.origin, size: Sz), asked: Sz)
            #expect(r.moved == false, "fitted: a resize from \(what) that a re-fit undid is not a move")
            #expect(decide(r, CGRect(origin: before.origin, size: Sz)) == .restore(O, whole: true),
                    "decide: after a resize from \(what) undone: back whole")
        }
        #expect(WindowRestore.fitted(first, before: R(100, 100, 802, 500), after: Sf, asked: Sz).moved == false,
                "fitted: the right edge 2 pt out is no move")
        #expect(WindowRestore.fitted(first, before: R(97, 100, 806, 500), after: Sf, asked: Sz).moved == false,
                "fitted: both side edges 3 pt out (Option held) is a resize, no move")
        #expect(WindowRestore.fitted(first, before: R(60, 60, 880, 580), after: Sf, asked: Sz).moved == false,
                "fitted: every edge 40 pt out (Option, a corner) is a resize, no move")
        #expect(WindowRestore.fitted(first, before: R(97, 100, 803, 500), after: Sf, asked: Sz).moved == false,
                "fitted: the left edge 3 pt out, the right kept: no move")
        #expect(WindowRestore.fitted(first, before: R(97, 100, 804, 500), after: Sf, asked: Sz).moved == false,
                "fitted: the left edge 3 pt out and the right 1 pt out: a resize")
        #expect(WindowRestore.fitted(first, before: R(97, 100, 801.5, 500), after: Sf, asked: Sz).moved == true,
                "fitted: 3 pt left at Sill's size (within 2 pt): a move")
        #expect(WindowRestore.fitted(first, before: R(97, 100, 800, 500), after: Sf, asked: Sz).moved == true,
                "fitted: 3 pt left, its size kept: a move")
        #expect(WindowRestore.fitted(first, before: R(97, 100, 799, 500), after: Sf, asked: Sz).moved == true,
                "fitted: 3 pt left and 1 pt narrower: a move")
        #expect(WindowRestore.fitted(first, before: R(150, 100, 900, 500), after: Sf, asked: Sz).moved == true,
                "fitted: moved right and widened: a move")
        #expect(WindowRestore.fitted(first, before: R(100, 160, 800, 700), after: Sf, asked: Sz).moved == true,
                "fitted: moved down and made taller: a move")
        #expect(WindowRestore.fitted(first, before: R(160, 100, 740, 640), after: Sf, asked: Sz).moved == false,
                "fitted: the left edge in and the bottom out (the right and the top kept): a resize")
        #expect(WindowRestore.movedSince(first, R(103, 103, 800, 500)) == true, "movedSince: 3 pt each way")
        #expect(WindowRestore.movedSince(first, R(100, 103, 800, 500)) == true, "movedSince: 3 pt down")
        #expect(WindowRestore.movedSince(first, R(100, 103, 800, 497)) == false, "movedSince: the top edge 3 pt in")
        #expect(WindowRestore.shifted(from: Sf, to: R(103, 100, 800, 500)) == true, "shifted: 3 pt across")
        #expect(WindowRestore.shifted(from: Sf, to: R(102, 102, 800, 500)) == false, "shifted: 2 pt each way is none")
        #expect(WindowRestore.shifted(from: Sf, to: R(90, 100, 830, 500)) == false, "shifted: the edges apart is none")
        #expect(WindowRestore.shifted(from: Sf, to: R(110, 110, 780, 480)) == false, "shifted: the edges together is none")
        // An app that applies a size after answering read back its old size (1200×800) for Sill's 800×500: it
        // is moved at either of Sill's sizes, and a resize from an edge is judged from where Sill really left it.
        let late = WindowRestore.fitted(nil, before: O, after: O, asked: Sz)
        #expect(WindowRestore.movedSince(late, R(150, 130, 800, 500)) == true, "movedSince: a late app moved at the size asked")
        #expect(WindowRestore.movedSince(late, R(150, 130, 1200, 800)) == true, "movedSince: a late app moved at the size read back")
        #expect(WindowRestore.movedSince(late, R(100, 100, 800, 500)) == false, "movedSince: a late app where Sill left it")
        #expect(WindowRestore.movedSince(late, R(-20, 100, 920, 500)) == false, "movedSince: a late app's left edge dragged out from the size asked")
        #expect(WindowRestore.movedSince(late, R(160, 40, 740, 560)) == false, "movedSince: a late app's top-left corner dragged, the size asked")
        #expect(WindowRestore.movedSince(late, R(600, 500, 850, 520)) == true, "movedSince: a late app moved and resized")
    }

    @Test("decide: every outcome")
    func decideEveryBranch() {
        let rec = first
        #expect(decide(rec, nil) == .gone, "decide: no frame is gone")
        #expect(decide(rec, nil, fullScreen: true) == .gone, "decide: gone before full screen")
        #expect(decide(rec, Sf, fullScreen: true) == .leave(.fullScreen), "decide: full screen is left as it is")
        #expect(decide(rec, O, fullScreen: true) == .leave(.fullScreen), "decide: full screen, even at the original frame")
        #expect(decide(rec, O) == .home, "decide: at the original frame is home")
        #expect(decide(rec, R(102, 98, 1198, 802)) == .home, "decide: within 2 pt of the original is home")
        #expect(decide(rec, Sf) == .restore(O, whole: true), "decide: where Sill left it goes back whole")
        #expect(decide(rec, R(102, 102, 798, 502)) == .restore(O, whole: true), "decide: within 2 pt of where Sill left it goes back whole")
        #expect(decide(rec, R(103, 100, 800, 500)) == .restore(R(103, 100, 1200, 800), whole: false),
                "decide: moved 3 pt keeps its place and gets its size back")
        #expect(decide(rec, R(900, 300, 800, 500)) == .restore(R(312, 145, 1200, 800), whole: false),
                "decide: moved near the corner: its size back, kept on the display")
        #expect(decide(rec, R(900, 300, 800, 500), area: nil) == .restore(R(900, 300, 1200, 800), whole: false), "decide: no area, no nudge")
        #expect(decide(rec, R(1600, 200, 800, 500), area: R(1512, 0, 1920, 1080)) == .restore(R(1600, 200, 1200, 800), whole: false),
                "decide: moved to the second display keeps to it")
        #expect(decide(rec, R(100, 100, 803, 500)) == .leave(.resized), "decide: 3 pt wider than Sill left it was resized on the Mac")
        #expect(decide(rec, R(100, 100, 800, 497)) == .leave(.resized), "decide: 3 pt shorter was resized on the Mac")
        #expect(decide(rec, R(100, 100, 1000, 700)) == .leave(.resized), "decide: resized on the Mac is left alone")
        #expect(decide(rec, R(300, 300, 1200, 800)) == .leave(.resized), "decide: its own size by hand elsewhere is the person's")
        // An app that applies a size after answering the write read back its old frame: at the asked size it
        // is Sill's all the same.
        let lagging = WindowRestore.fitted(nil, before: O, after: O, asked: Sz)
        #expect(decide(lagging, Sf) == .restore(O, whole: true), "decide: a late app at the asked size goes back whole")
        #expect(decide(lagging, R(400, 300, 800, 500)) == .restore(R(312, 145, 1200, 800), whole: false), "decide: a late app, moved")
        #expect(decide(lagging, O) == .settle(O), "decide: a late app stopped before it showed Sill's size: its frame written again")
        #expect(decide(lagging, R(101, 99, 1199, 801)) == .settle(O), "decide: settled within 2 pt of the original too")
        #expect(decide(WindowRestore.fitted(nil, before: O, after: O, asked: S(1202, 798)), O) == .home,
                "decide: asked within 2 pt of its own size: home, nothing to settle")
        #expect(decide(WindowRestore.fitted(nil, before: O, after: R(100, 100, 1203, 800), asked: Sz), O) == .home,
                "decide: a read-back that showed a change: home is home")
        #expect(decide(WindowRestore.fitted(lagging, before: Sf, after: Sf, asked: S(640, 400)), O) == .home,
                "decide: back at its own frame after a fit that showed: the person's (home)")
        #expect(decide(lagging, R(100, 100, 803, 500)) == .leave(.resized), "decide: a late app off both the read-back and the asked size")
        // An app with a minimum took more than asked: what it read back is Sill's.
        let clamped = WindowRestore.fitted(nil, before: O, after: R(100, 100, 900, 600), asked: Sz)
        #expect(decide(clamped, R(100, 100, 900, 600)) == .restore(O, whole: true), "decide: a minimum read back goes back whole")
        #expect(decide(clamped, R(100, 100, 800, 500)) == .restore(O, whole: true), "decide: the asked size of a clamped app is still Sill's")
        // Moved at a later fit: whole no longer, even where Sill last left it.
        let noted = WindowRestore.Record(original: O, set: Sf, asked: Sz, moved: true)
        #expect(decide(noted, Sf) == .restore(R(100, 100, 1200, 800), whole: false), "decide: a noted move keeps its place where Sill left it")
        #expect(decide(noted, R(200, 200, 800, 500)) == .restore(R(200, 145, 1200, 800), whole: false), "decide: a noted move, moved again")
        // A size the app refused (it read back its own): a move is all that is left, and the person's.
        let refused = WindowRestore.fitted(nil, before: O, after: O, asked: S(1200, 800))
        #expect(decide(refused, R(150, 120, 1200, 800)) == .home, "decide: its own size where it was moved is home")
        #expect(decide(refused, R(0, 0, 1200, 800)) == .restore(R(0, 25, 1200, 800), whole: false),
                "decide: its own size under the menu bar comes down (the area)")
        // Sill nudged it and the app kept its size: back to the original place.
        let nudged = WindowRestore.fitted(nil, before: R(900, 100, 600, 400), after: R(712, 100, 600, 400), asked: S(800, 500))
        #expect(decide(nudged, R(712, 100, 600, 400)) == .restore(R(900, 100, 600, 400), whole: true), "decide: a nudge Sill made is undone")
    }

    @Test("homeForStage")
    func homeForStage() {
        #expect(WindowRestore.homeForStage(.restore(O, whole: true)) == O, "homeForStage: the original")
        #expect(WindowRestore.homeForStage(.restore(R(5, 6, 7, 8), whole: false)) == R(5, 6, 7, 8), "homeForStage: its own size where it was moved")
        #expect(WindowRestore.homeForStage(.home) == nil, "homeForStage: already home: as found")
        #expect(WindowRestore.homeForStage(.settle(O)) == O, "homeForStage: settled: the original")
        #expect(WindowRestore.homeForStage(.leave(.resized)) == nil, "homeForStage: resized: as found")
        #expect(WindowRestore.homeForStage(.leave(.fullScreen)) == nil, "homeForStage: full screen: as found")
        #expect(WindowRestore.homeForStage(.gone) == nil, "homeForStage: gone")
    }

    @Test("the ledger")
    func ledger() {
        var ledger = WindowRestore.Ledger<String>()
        #expect(ledger.entries.isEmpty, "ledger: empty at first")
        ledger.fitted(7, handle: "seven", before: O, after: Sf, asked: Sz)
        #expect(ledger.record(7) == first, "ledger: the first fit's record")
        #expect(!ledger.entries.isEmpty, "ledger: not empty after a fit")
        ledger.fitted(7, handle: "seven again", before: Sf, after: R(100, 100, 500, 800), asked: S(500, 800))
        #expect(ledger.entries[7]?.handle == "seven", "ledger: a re-fit keeps the first fit's handle")
        #expect(ledger.record(7)?.original == O, "ledger: a re-fit keeps the original")
        #expect(ledger.record(7)?.set == R(100, 100, 500, 800), "ledger: a re-fit takes the new frame")
        ledger.fitted(9, handle: "nine", before: R(0, 25, 400, 300), after: R(0, 25, 500, 400), asked: S(500, 400))
        ledger.fitted(3, handle: "three", before: R(10, 30, 400, 300), after: R(10, 30, 500, 400), asked: S(500, 400))
        let out = ledger.stopping(keeping: 7)
        #expect(out.map(\.id) == [3, 9], "ledger: stopping returns every window but the one kept, in ID order")
        #expect(out.map(\.entry.handle) == ["three", "nine"], "ledger: with their handles")
        #expect(ledger.record(3) == nil, "ledger: a stopped window is taken out")
        #expect(ledger.record(7) != nil, "ledger: the kept window stays")
        #expect(ledger.stopping(keeping: 7).count == 0, "ledger: nothing more to stop")
        #expect(ledger.stopping(keeping: 42).map(\.id) == [7], "ledger: keeping a window it does not have stops every one")
        #expect(ledger.entries.isEmpty, "ledger: empty after the last stop")
        ledger.fitted(5, handle: "five", before: O, after: Sf, asked: Sz)
        #expect(ledger.take(5)?.handle == "five", "ledger: take hands over the entry")
        #expect(ledger.take(5) == nil, "ledger: taken once")
        #expect(ledger.entries.isEmpty, "ledger: empty after take")
        ledger.fitted(5, handle: "five, later", before: Sf, after: R(100, 100, 640, 400), asked: S(640, 400))
        #expect(ledger.record(5)?.original == Sf, "ledger: after take, a fit starts afresh from where it was")
        #expect(ledger.entries[5]?.handle == "five, later", "ledger: with the new handle")
        #expect(ledger.stopping(keeping: nil).map(\.id) == [5], "ledger: keeping nothing stops every one")
        // In window ID order whatever order the dictionary keeps (its seed is random per process).
        for id in [41, 7, 300, 12, 9, 1024, 2, 77, 5, 64, 1, 900] as [CGWindowID] {
            ledger.fitted(id, handle: "w\(id)", before: O, after: Sf, asked: Sz)
        }
        #expect(ledger.stopping(keeping: 77).map(\.id) == [1, 2, 5, 7, 9, 12, 41, 64, 300, 900, 1024], "ledger: stopping in window ID order")
        #expect(ledger.stopping(keeping: nil).map(\.id) == [77], "ledger: then the one kept")
    }

    @Test("the lines")
    func lines() {
        let safari = WindowRestore.name(app: "Safari", title: "Apple Developer")
        #expect(safari == "Safari — Apple Developer", "name: app and title")
        #expect(WindowRestore.name(app: "Finder", title: "") == "Finder", "name: an untitled window is its app")
        #expect(WindowRestore.text(R(212, 95, 1280, 800)) == "(212,95,1280×800)", "text: a frame as the stage writes it")
        #expect(WindowRestore.text(R(-1512, 24.4, 1280.6, 800)) == "(-1512,24,1281×800)", "text: rounded, a display to the left")
        #expect(WindowRestore.line(.gone, name: safari, current: nil, done: false) == nil, "line: none for a window gone")
        #expect(WindowRestore.line(.home, name: safari, current: O, done: false) == nil, "line: none for a window already home")
        #expect(WindowRestore.line(.settle(O), name: safari, current: O, done: true) == nil, "line: none for a window settled where it was")
        #expect(WindowRestore.line(.leave(.fullScreen), name: safari, current: R(0, 0, 1512, 982), done: false) == "Left Safari — Apple Developer as it is: it is full screen",
                "line: full screen")
        #expect(WindowRestore.line(.leave(.resized), name: safari, current: R(300, 300, 1000, 700), done: false) == "Left Safari — Apple Developer at (300,300,1000×700): it was resized on the Mac",
                "line: resized")
        #expect(WindowRestore.line(.restore(O, whole: true), name: safari, current: Sf, done: true) == "Restored Safari — Apple Developer to (100,100,1200×800)",
                "line: restored whole, in the stage's words")
        #expect(WindowRestore.line(.restore(R(312, 145, 1200, 800), whole: false), name: safari, current: R(900, 300, 800, 500), done: true) == "Restored Safari — Apple Developer to (312,145,1200×800), its own size where it was moved",
                "line: restored, moved")
        #expect(WindowRestore.line(.restore(O, whole: true), name: safari, current: Sf, done: false) == "Could not restore Safari — Apple Developer to (100,100,1200×800)",
                "line: a restore that failed")
        #expect(WindowRestore.notAnsweringLine(name: safari) == "Could not restore Safari — Apple Developer: it is not answering Accessibility",
                "line: an app that does not answer")
    }

    @Test("fit, stop and stageHome over a stand-in window")
    func sequences() {
        // A window in full screen: nothing read or written but that.
        var a = One(at: R(0, 0, 1512, 982), full: true)
        #expect(WindowRestore.fit(1, to: Sz, fallback: .zero, on: a) == .fullScreen, "fit: not in full screen")
        #expect(a.calls == ["fullScreen"], "fit: full screen, nothing written")
        // A plain fit: no nudge, the size, the read-back.
        a = One(at: O)
        #expect(WindowRestore.fit(1, to: Sz, fallback: .zero, on: a) == .fitted(before: O, after: Sf, timedOut: false), "fit: plain")
        #expect(a.calls == ["fullScreen", "frame", "size 800×500", "frame"], "fit: plain, its calls")
        // Near the right edge: nudged left first so the asked frame stays on the display.
        a = One(at: R(900, 100, 600, 400))
        #expect(WindowRestore.fit(1, to: Sz, fallback: .zero, on: a) == .fitted(before: R(900, 100, 600, 400), after: R(712, 100, 800, 500), timedOut: false),
                "fit: nudged onto the display")
        #expect(a.calls == ["fullScreen", "frame", "position 712,100", "size 800×500", "frame"], "fit: the nudge before the size")
        // The size refused after the nudge: the nudge put back, nothing recorded.
        a = One(at: R(900, 100, 600, 400), sizeAnswer: .refused(-25200))
        #expect(WindowRestore.fit(1, to: Sz, fallback: .zero, on: a) == .refused(-25200), "fit: the size refused")
        #expect(a.calls == ["fullScreen", "frame", "position 712,100", "size 800×500", "position 900,100"], "fit: the nudge put back after a refusal")
        #expect(a.at == R(900, 100, 600, 400), "fit: back where it was after a refusal")
        // Refused without a nudge: nothing to put back.
        a = One(at: O, sizeAnswer: .refused(-25200))
        #expect(WindowRestore.fit(1, to: Sz, fallback: .zero, on: a) == .refused(-25200), "fit: refused in place")
        #expect(a.calls == ["fullScreen", "frame", "size 800×500"], "fit: refused in place, no move")
        // A window that will not move still resizes, and the second nudge, refused too, leaves it where it took the size.
        a = One(at: R(900, 100, 600, 400), positionAnswer: .refused(-25200))
        #expect(WindowRestore.fit(1, to: Sz, fallback: .zero, on: a) == .fitted(before: R(900, 100, 600, 400), after: R(900, 100, 800, 500), timedOut: false),
                "fit: a window that will not move")
        #expect(a.calls == ["fullScreen", "frame", "position 712,100", "size 800×500", "frame", "position 712,100"], "fit: both nudges tried")
        // An app's minimum above the size asked: what it took, kept on the display by a second nudge.
        a = One(at: R(700, 100, 600, 400), minimum: S(900, 600))
        #expect(WindowRestore.fit(1, to: Sz, fallback: .zero, on: a) == .fitted(before: R(700, 100, 600, 400), after: R(612, 100, 900, 600), timedOut: false),
                "fit: a minimum, nudged after")
        #expect(a.calls == ["fullScreen", "frame", "size 800×500", "frame", "position 612,100", "frame"],
                "fit: the second nudge reads the frame again")
        // A minimum above the size asked, with room for it: what the app took, where it is.
        a = One(at: O, minimum: S(900, 600))
        #expect(WindowRestore.fit(1, to: Sz, fallback: .zero, on: a) == .fitted(before: O, after: R(100, 100, 900, 600), timedOut: false),
                "fit: a minimum, in place")
        // No frame from Accessibility: the window server's frame is the one before, and nothing to nudge
        // from; the size went through, unseen: recorded as a read-back that has not shown it yet.
        a = One(at: nil)
        #expect(WindowRestore.fit(1, to: Sz, fallback: O, on: a) == .fitted(before: O, after: O, timedOut: false), "fit: no frame, before or after")
        #expect(a.calls == ["fullScreen", "frame", "size 800×500", "frame"], "fit: no frame, no nudge")
        // The size went through, its read-back did not: its old size where it was put (after the nudge).
        a = One(at: R(900, 100, 600, 400), readBackFails: true)
        #expect(WindowRestore.fit(1, to: Sz, fallback: .zero, on: a) == .fitted(before: R(900, 100, 600, 400), after: R(712, 100, 600, 400), timedOut: false),
                "fit: a read-back that fails: its old size, where it was put")
        #expect(a.calls == ["fullScreen", "frame", "position 712,100", "size 800×500", "frame"], "fit: a read-back that fails, no second nudge")
        // Its record goes back whole whether the size showed by the stop or not, the nudge undone either way.
        let unseen = WindowRestore.fitted(nil, before: R(900, 100, 600, 400), after: R(712, 100, 600, 400), asked: Sz)
        #expect(decide(unseen, R(712, 100, 800, 500)) == .restore(R(900, 100, 600, 400), whole: true),
                "decide: an unseen size that showed: back whole")
        #expect(decide(unseen, R(712, 100, 600, 400)) == .restore(R(900, 100, 600, 400), whole: true),
                "decide: an unseen size not yet shown: the nudge undone")
        let unseenInPlace = WindowRestore.fitted(nil, before: O, after: O, asked: Sz)
        #expect(decide(unseenInPlace, O) == .settle(O), "decide: an unseen size in place, not yet shown: settled")
        // The size went unanswered: the nudge put back, the frame as it was, the size asked kept in the record.
        a = One(at: R(900, 100, 600, 400), sizeAnswer: .timedOut)
        #expect(WindowRestore.fit(1, to: Sz, fallback: .zero, on: a) == .fitted(before: R(900, 100, 600, 400), after: R(900, 100, 600, 400), timedOut: true),
                "fit: a size with no answer is recorded")
        #expect(a.calls == ["fullScreen", "frame", "position 712,100", "size 800×500", "position 900,100"],
                "fit: no answer: the nudge put back, no read-back")
        a = One(at: O, sizeAnswer: .timedOut)
        #expect(WindowRestore.fit(1, to: Sz, fallback: .zero, on: a) == .fitted(before: O, after: O, timedOut: true), "fit: no answer in place")
        #expect(a.calls == ["fullScreen", "frame", "size 800×500"], "fit: no answer in place, no move")
        // Its record: the app takes the size later and goes back whole; or never, and its frame is written again.
        let unanswered = WindowRestore.fitted(nil, before: O, after: O, asked: Sz)
        #expect(decide(unanswered, Sf) == .restore(O, whole: true), "decide: a size that went unanswered and landed later goes back")
        #expect(decide(unanswered, O) == .settle(O), "decide: a size that went unanswered and never landed: settled")
        // No display: no nudges.
        a = One(at: R(900, 100, 600, 400), screen: nil)
        #expect(WindowRestore.fit(1, to: Sz, fallback: .zero, on: a) == .fitted(before: R(900, 100, 600, 400), after: R(900, 100, 800, 500), timedOut: false),
                "fit: no display, no nudge")

        // stop: the rule's decision, and the move it calls for through the window's own element.
        a = One(at: Sf)
        #expect(WindowRestore.stop(7, 1, first, on: a) == WindowRestore.Stopped(id: 7, decision: .restore(O, whole: true), done: true, line: "Restored App — Doc to (100,100,1200×800)"),
                "stop: back whole")
        #expect(a.calls == ["frame", "fullScreen", "put (100,100,1200×800)"], "stop: read, then put")
        #expect(a.at == O, "stop: where it was")
        a = One(at: Sf, putAnswer: false)
        #expect(WindowRestore.stop(7, 1, first, on: a).line == "Could not restore App — Doc to (100,100,1200×800)", "stop: a put that failed")
        #expect(WindowRestore.stop(7, 1, first, on: a).done == false, "stop: a put that failed is not done")
        a = One(at: nil, listed: true)
        #expect(WindowRestore.stop(7, 1, first, on: a) == WindowRestore.Stopped(id: 7, decision: nil, done: false, line: "Could not restore App — Doc: it is not answering Accessibility"),
                "stop: no frame from a listed window: not answering")
        #expect(a.calls == ["frame", "listed"], "stop: not answering, no writes")
        a = One(at: nil, listed: false)
        #expect(WindowRestore.stop(7, 1, first, on: a) == WindowRestore.Stopped(id: 7, decision: .gone, done: false, line: nil), "stop: gone")
        #expect(a.calls == ["frame", "listed"], "stop: gone, no writes")
        a = One(at: Sf, full: true)
        #expect(WindowRestore.stop(7, 1, first, on: a) == WindowRestore.Stopped(id: 7, decision: .leave(.fullScreen), done: false, line: "Left App — Doc as it is: it is full screen"),
                "stop: full screen")
        #expect(a.calls == ["frame", "fullScreen"], "stop: full screen, no writes")
        a = One(at: O)
        #expect(WindowRestore.stop(7, 1, first, on: a) == WindowRestore.Stopped(id: 7, decision: .home, done: false, line: nil), "stop: home")
        #expect(a.calls == ["frame", "fullScreen"], "stop: home, no writes")
        a = One(at: O)
        #expect(WindowRestore.stop(7, 1, lagging, on: a) == WindowRestore.Stopped(id: 7, decision: .settle(O), done: true, line: nil),
                "stop: settled")
        #expect(a.calls == ["frame", "fullScreen", "put (100,100,1200×800)"], "stop: settled, written again")
        a = One(at: R(100, 100, 1000, 700))
        #expect(WindowRestore.stop(7, 1, first, on: a).line == "Left App — Doc at (100,100,1000×700): it was resized on the Mac", "stop: resized")
        #expect(a.calls == ["frame", "fullScreen"], "stop: resized, no writes")
        a = One(at: R(900, 300, 800, 500))
        #expect(WindowRestore.stop(7, 1, first, on: a).decision == .restore(R(312, 145, 1200, 800), whole: false),
                "stop: moved, kept on its display")

        // stageHome: the frame it would go back to, nothing moved.
        a = One(at: R(900, 300, 800, 500))
        #expect(WindowRestore.stageHome(1, first, on: a) == R(312, 145, 1200, 800), "stageHome: moved")
        #expect(a.calls == ["frame", "fullScreen"], "stageHome: reads only")
        a = One(at: O)
        #expect(WindowRestore.stageHome(1, first, on: a) == nil, "stageHome: home: as found")
        a = One(at: Sf, full: true)
        #expect(WindowRestore.stageHome(1, first, on: a) == nil, "stageHome: full screen: as found")
        a = One(at: nil)
        #expect(WindowRestore.stageHome(1, first, on: a) == nil, "stageHome: no frame: as found")
        #expect(a.calls == ["frame"], "stageHome: no frame, nothing more")
    }
}
#endif
