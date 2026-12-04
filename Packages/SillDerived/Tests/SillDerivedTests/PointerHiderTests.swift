// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 darko-display contributors. Written for darko-display (not derived from Sill's sources):
// PointerHider against recorded PointerCalls, so the window server is never asked.
//
// Missing private calls are tolerated (the pointer stays visible, one line); hides and shows stay
// balanced, one hide outstanding at most; the pointer is always shown before a lift.

#if os(macOS)
import Foundation
import SillPrivacyCurtain
import Testing

/// Stands in for the window server: records every call, answers as told.
final class PointerRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    private var _setAnswer: Int32 = 0
    private var _hideAnswer: Int32 = 0
    private var _showAnswers: [Int32] = []
    private var _visible = true

    var calls: [String] { lock.withLock { _calls } }
    func answer(set: Int32? = nil, hide: Int32? = nil, shows: [Int32]? = nil) {
        lock.withLock {
            if let set { _setAnswer = set }
            if let hide { _hideAnswer = hide }
            if let shows { _showAnswers = shows }
        }
    }

    func pointerCalls(withProperty: Bool = true) -> PointerCalls {
        var set: (@Sendable (Bool) -> Int32)? = nil
        if withProperty {
            set = { [self] (value: Bool) -> Int32 in
                lock.withLock { () -> Int32 in
                    _calls.append("set(\(value))")
                    return _setAnswer
                }
            }
        }
        return PointerCalls(setsCursorInBackground: set,
                            hideCursor: { [self] () -> Int32 in
                                lock.withLock { () -> Int32 in
                                    _calls.append("hide")
                                    if _hideAnswer == 0 { _visible = false }
                                    return _hideAnswer
                                }
                            },
                            showCursor: { [self] () -> Int32 in
                                lock.withLock { () -> Int32 in
                                    _calls.append("show")
                                    let answer = _showAnswers.isEmpty ? 0 : _showAnswers.removeFirst()
                                    if answer == 0 { _visible = true }
                                    return answer
                                }
                            },
                            isVisible: { [self] in lock.withLock { _visible } })
    }
}

@MainActor
@Suite("Curtain: PointerHider")
struct PointerHiderTests {
    @Test("No private call on this macOS: nothing hidden, nothing called, one line")
    func missingSymbols() {
        let r = PointerRecorder()
        let hider = PointerHider(calls: r.pointerCalls(withProperty: false))
        var lines: [String] = []
        hider.log = { lines.append($0) }
        #expect(!hider.available)
        hider.hide()
        hider.hide()
        hider.renew()
        hider.reassert()
        hider.show()
        #expect(!hider.hidden)
        #expect(r.calls.isEmpty)
        #expect(lines.count == 1)
        #expect(hider.hides == 0 && hider.shows == 0)
    }

    @Test("Balanced: one hide outstanding at most; the property set before it and taken back after the show")
    func balanced() {
        let r = PointerRecorder()
        let hider = PointerHider(calls: r.pointerCalls())
        #expect(hider.available)
        hider.hide()
        hider.hide()                                                    // already hidden: nothing
        #expect(hider.hidden)
        #expect(hider.showing() == false)
        hider.renew()
        hider.reassert()
        hider.show()
        hider.show()                                                    // already shown: nothing
        #expect(!hider.hidden)
        #expect(hider.showing() == true)
        #expect(hider.hides == hider.shows)
        #expect(hider.hides == 3)
        #expect(r.calls == ["set(true)", "hide",
                            "set(true)", "show", "hide",                // renew
                            "show", "hide",                             // reassert
                            "show", "set(false)"])
    }

    @Test("Not hidden: renew and reassert make no call")
    func idle() {
        let r = PointerRecorder()
        let hider = PointerHider(calls: r.pointerCalls())
        hider.renew()
        hider.reassert()
        hider.show()
        #expect(r.calls.isEmpty)
    }

    @Test("Refusals: the property refused, or the hide refused (the property taken back); one line")
    func refusals() {
        let r = PointerRecorder()
        r.answer(set: 1000)
        let hider = PointerHider(calls: r.pointerCalls())
        var lines: [String] = []
        hider.log = { lines.append($0) }
        hider.hide()
        #expect(!hider.hidden && hider.hides == 0)
        #expect(r.calls == ["set(true)"])

        let h = PointerRecorder()
        h.answer(hide: 1001)
        let other = PointerHider(calls: h.pointerCalls())
        other.log = { lines.append($0) }
        other.hide()
        #expect(!other.hidden && other.hides == 0)
        #expect(h.calls == ["set(true)", "hide", "set(false)"])
        #expect(lines.count == 2)
        hider.hide()
        #expect(lines.count == 2)                                        // each once a run
    }

    @Test("A show that fails is tried again; failing twice it is not hidden any more and says so")
    func showFails() {
        let r = PointerRecorder()
        let hider = PointerHider(calls: r.pointerCalls())
        var lines: [String] = []
        hider.log = { lines.append($0) }
        hider.hide()
        r.answer(shows: [1001])
        hider.show()
        #expect(!hider.hidden)
        #expect(r.calls.suffix(3) == ["show", "show", "set(false)"])

        hider.hide()
        r.answer(shows: [1001, 1001])
        hider.show()
        #expect(!hider.hidden)
        #expect(Array(r.calls.suffix(2)) == ["show", "show"])           // the property stays set
        #expect(lines.count == 1)
    }

    @Test("The curtain always shows the pointer before a lift, and hides it only while shown")
    func liftShows() {
        let r = PointerRecorder()
        let hider = PointerHider(calls: r.pointerCalls())
        let curtain = WindowCurtain(pointer: hider)
        curtain.setPointer(hidden: true)                                 // nothing shows: no hide
        #expect(!hider.hidden)
        hider.hide()                                                     // hidden, as by an earlier raise
        #expect(curtain.perform(.lift))
        #expect(!hider.hidden)
        #expect(hider.hides == hider.shows)
        #expect(!curtain.isShowing && curtain.screens.isEmpty)
        curtain.liftNow()                                                // any number of times
        #expect(!curtain.perform(.lock))                                 // the glue's
        #expect(!curtain.perform(.requestExclusion(token: 1)))
    }

    @Test("A DEBUG curtain is see-through")
    func debugAlpha() {
        let alpha = Double(CurtainDebug.shownAlpha)
        let expected: Double = CurtainDebug.isDebugBuild ? CurtainPolicy.debugAlpha : 1
        #expect(alpha == expected)
    }
}
#endif
