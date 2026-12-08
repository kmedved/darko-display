import CoreGraphics
import DarkoCore
import DuoDerived
import Testing

@MainActor
final class RecordingSink: InputSink {
    var events: [InputEvent] = []
    func sendInput(kind: UInt8, x: Int, y: Int, a: Int, b: Int) {
        events.append(InputEvent(kind: kind, x: x, y: y, a: a, b: b))
    }
    var kinds: [UInt8] { events.map(\.kind) }
    func clear() { events = [] }
}

@MainActor
final class PadClock {
    var now: Double = 1000
    func advance(_ s: Double) { now += s }
}

@Suite("TrackpadEngine") @MainActor
struct TrackpadEngineTests {
    let sink = RecordingSink()
    let clock = PadClock()
    let pad: TrackpadEngine

    init() { pad = TrackpadEngine(sink: sink, now: { [clock] in clock.now }) }

    @Test func gainCurve() {
        #expect(TrackpadEngine.gain(speed: 0) == 2)
        #expect(TrackpadEngine.gain(speed: 500) == 4) // smoothstep(0.5) = 0.5
        #expect(TrackpadEngine.gain(speed: 1000) == 6)
        #expect(TrackpadEngine.gain(speed: 5000) == 6)
        #expect(TrackpadEngine.gain(speed: -10) == 2)
        var last = 0.0
        for v in stride(from: 0.0, through: 1200, by: 50) {
            let g = TrackpadEngine.gain(speed: v)
            #expect(g >= last)
            last = g
        }
    }

    @Test func moveAppliesGainAndClamps() {
        #expect(pad.pixel == (960, 540))
        pad.move(dx: 10, dy: 0, dt: 10) // 1 pt/s: gain ≈ 2
        #expect(sink.events.last == InputEvent(kind: InputKind.move, x: 980, y: 540, a: 0, b: 0))
        sink.clear()
        pad.move(dx: 100, dy: 0, dt: 0.01) // 10,000 pt/s: gain 6
        #expect(sink.events.last?.x == 1580)
        pad.move(dx: 10_000, dy: 10_000, dt: 0.01)
        #expect(pad.pixel == (1919, 1079))
        pad.move(dx: -100_000, dy: -100_000, dt: 0.01)
        #expect(pad.pixel == (0, 0))
    }

    @Test func gainScalesOnAShrunkPicture() {
        pad.setCanvas(width: 960, height: 540, fullWidth: 1920)
        #expect(pad.pixel == (480, 270))
        pad.move(dx: 10, dy: 0, dt: 0.01) // 1000 pt/s: gain 6 × 0.5
        #expect(pad.pixel.0 == 510)
    }

    /// Carbon A.7: the Host's pointer is followed whenever the pad is idle, not only before its first touch, so the
    /// Mac's own mouse doesn't leave the pad behind; echoes of the pad's own moves are still ignored.
    @Test func hostPointerFollowsWhileThePadIsIdle() {
        pad.hostPointer(x: 100, y: 200)
        #expect(pad.pixel == (100, 200))
        pad.move(dx: 10, dy: 0, dt: 10) // gain 2: the pad leads at (120, 200)
        #expect(pad.touchedYet && pad.localCursorActive)
        pad.hostPointer(x: 110, y: 200) // a stale echo of an older place
        #expect(pad.pixel == (120, 200))
        clock.advance(TrackpadEngine.hostEchoWindow / 2)
        pad.hostPointer(x: 5, y: 5)
        #expect(pad.pixel == (120, 200))
        clock.advance(TrackpadEngine.hostEchoWindow / 2)
        #expect(!pad.localCursorActive)
        pad.hostPointer(x: 1500, y: 900) // the Mac's own mouse moved it
        #expect(pad.pixel == (1500, 900))
        sink.clear()
        pad.tap(button: 0, at: .zero, time: 50) // the pad's next click lands there
        #expect(sink.events.first == InputEvent(kind: InputKind.move, x: 1500, y: 900, a: 0, b: 0))
        pad.hostPointer(x: 1, y: 1) // the tap leads again for a while
        #expect(pad.pixel == (1500, 900))
    }

    @Test func hostPointerIgnoredWhileAButtonOrDragOrSwitchLeads() {
        pad.hostPointer(x: 300, y: 300)
        pad.pressButton(0, time: 0)
        clock.advance(5) // held still, past the echo window: the held button still leads
        #expect(!pad.localCursorActive)
        pad.hostPointer(x: 10, y: 10)
        #expect(pad.pixel == (300, 300))
        pad.releaseButton(0)
        pad.hostPointer(x: 10, y: 10)
        #expect(pad.pixel == (10, 10))

        pad.beginDrag()
        clock.advance(5)
        pad.hostPointer(x: 700, y: 700)
        #expect(pad.pixel == (10, 10))
        pad.endDrag()
        pad.hostPointer(x: 700, y: 700)
        #expect(pad.pixel == (700, 700))

        pad.onPushPastEdge = { _, _, _, _ in true }
        pad.hostPointer(x: 5, y: 540)
        pad.move(dx: -50, dy: 0, dt: 0.1)
        clock.advance(5)
        #expect(pad.switching)
        pad.hostPointer(x: 800, y: 800) // the switch places it (`switchEnded`)
        #expect(pad.pixel == (0, 540))
        pad.switchEnded(at: nil)
        pad.hostPointer(x: 800, y: 800)
        #expect(pad.pixel == (800, 800))
    }

    /// Carbon A.7: a touch or pointer on the picture moves the pad's pointer even after the pad was used, without
    /// sending anything or carrying a pad gesture across the jump.
    @Test func adoptMovesThePadsPointerAfterUse() {
        pad.hostPointer(x: 100, y: 100)
        pad.tap(button: 0, at: CGPoint(x: 20, y: 20), time: 1.0)
        #expect(sink.events.filter { $0.kind == InputKind.buttonDown }
                == [InputEvent(kind: InputKind.buttonDown, x: 100, y: 100, a: 1, b: 0)])
        sink.clear()
        pad.adopt(x: CGFloat(1200), y: CGFloat(700))
        #expect(pad.pixel == (1200, 700) && sink.events.isEmpty)
        #expect(!pad.touchStartsDrag(at: 1.1), "the tap before the jump starts no drag")
        pad.tap(button: 0, at: CGPoint(x: 20, y: 20), time: 1.2) // same spot, in time: a single click, there
        #expect(sink.events == [
            InputEvent(kind: InputKind.move, x: 1200, y: 700, a: 0, b: 0),
            InputEvent(kind: InputKind.buttonDown, x: 1200, y: 700, a: 1, b: 0),
            InputEvent(kind: InputKind.buttonUp, x: 1200, y: 700, a: 1, b: 0),
        ])
        pad.hostPointer(x: 100, y: 100) // a stale report of the old place
        #expect(pad.pixel == (1200, 700))

        // Sub-pixel and out-of-picture places, clamped to the canvas; nonsense ignored.
        pad.adopt(x: 1200.6, y: 700.4)
        #expect(pad.pixel == (1200, 700))
        pad.adopt(x: 5000.5, y: -3)
        #expect(pad.pixel == (1919, 0))
        pad.adopt(x: CGFloat.nan, y: 5)
        #expect(pad.pixel == (1919, 0))
        // After the echo window the Host's pointer is followed again.
        clock.advance(TrackpadEngine.hostEchoWindow)
        pad.hostPointer(x: 42, y: 43)
        #expect(pad.pixel == (42, 43))
    }

    @Test func tapsCountDoubleAndTripleClicks() {
        pad.tap(button: 0, at: CGPoint(x: 10, y: 10), time: 1.0)
        #expect(sink.events == [
            InputEvent(kind: InputKind.move, x: 960, y: 540, a: 0, b: 0),
            InputEvent(kind: InputKind.buttonDown, x: 960, y: 540, a: 1, b: 0),
            InputEvent(kind: InputKind.buttonUp, x: 960, y: 540, a: 1, b: 0),
        ])
        sink.clear()
        pad.tap(button: 0, at: CGPoint(x: 14, y: 12), time: 1.2)
        #expect(sink.events.filter { $0.kind == InputKind.buttonDown }.map(\.a) == [2])
        sink.clear()
        pad.tap(button: 0, at: CGPoint(x: 14, y: 12), time: 1.4)
        #expect(sink.events.filter { $0.kind == InputKind.buttonDown }.map(\.a) == [3])
        sink.clear()
        pad.tap(button: 0, at: CGPoint(x: 14, y: 12), time: 1.6) // wraps to a fresh single click
        #expect(sink.events.filter { $0.kind == InputKind.buttonDown }.map(\.a) == [1])
        sink.clear()
        pad.tap(button: 0, at: CGPoint(x: 14, y: 12), time: 3.0) // too late
        #expect(sink.events.filter { $0.kind == InputKind.buttonDown }.map(\.a) == [1])
        sink.clear()
        pad.tap(button: 0, at: CGPoint(x: 40, y: 12), time: 3.1) // too far
        #expect(sink.events.filter { $0.kind == InputKind.buttonDown }.map(\.a) == [1])
    }

    @Test func twoFingerTapIsARightClick() {
        pad.tap(button: 1, at: .zero, time: 0)
        #expect(sink.events.map(\.b) == [0, 1, 1])
        #expect(sink.kinds == [InputKind.move, InputKind.buttonDown, InputKind.buttonUp])
        // A right click right after a left one isn't a double click.
        sink.clear()
        pad.tap(button: 0, at: .zero, time: 0.1)
        #expect(sink.events[1].a == 1)
    }

    @Test func tapThenHoldDrags() {
        pad.tap(button: 0, at: .zero, time: 5.0)
        #expect(pad.touchStartsDrag(at: 5.2))
        #expect(!pad.touchStartsDrag(at: 5.5))
        sink.clear()
        pad.beginDrag()
        #expect(pad.dragging)
        pad.move(dx: 5, dy: 5, dt: 1)
        pad.endDrag()
        #expect(sink.kinds == [InputKind.buttonDown, InputKind.move, InputKind.buttonUp])
        #expect(sink.events.first?.a == 1 && sink.events.first?.b == 0)
        #expect(!pad.dragging)
        // A right-click tap never starts a drag.
        pad.tap(button: 1, at: .zero, time: 9)
        #expect(!pad.touchStartsDrag(at: 9.1))
    }

    @Test func twoFingerScrollKeepsRemainders() {
        pad.scroll(dx: 1.5, dy: -2.7)
        #expect(sink.events == [InputEvent(kind: InputKind.scrollPoints, x: 960, y: 540, a: 1, b: -2)])
        sink.clear()
        pad.scroll(dx: 0.6, dy: 0)
        #expect(sink.events == [InputEvent(kind: InputKind.scrollPoints, x: 960, y: 540, a: 1, b: 0)])
        sink.clear()
        pad.scroll(dx: 0.2, dy: 0.2) // remainders 0.3, -0.5: nothing whole yet
        #expect(sink.events.isEmpty)
    }

    @Test func latchedScrollButtonTurnsMovesIntoScrolls() {
        var released = 0
        pad.onScrollReleased = { released += 1 }
        pad.pressScroll()
        #expect(sink.events.isEmpty)
        pad.move(dx: 3, dy: 4, dt: 0.1)
        #expect(sink.events == [InputEvent(kind: InputKind.scrollPoints, x: 960, y: 540, a: 3, b: 4)])
        pad.releaseScroll()
        #expect(released == 1 && !pad.scrollHeld)
        sink.clear()
        pad.move(dx: 1, dy: 0, dt: 1)
        #expect(sink.kinds == [InputKind.move])
    }

    @Test func modifierWrapSurroundsClicks() {
        pad.modifierWrap = { [sink] body in
            sink.sendInput(kind: InputKind.keyDown, x: 55, y: 0, a: Int(MacModifier.command.eventFlags), b: 0)
            body()
            sink.sendInput(kind: InputKind.keyUp, x: 55, y: 0, a: 0, b: 0)
        }
        pad.tap(button: 0, at: .zero, time: 0)
        #expect(sink.kinds == [InputKind.keyDown, InputKind.move, InputKind.buttonDown, InputKind.buttonUp,
                               InputKind.keyUp])
        sink.clear()
        pad.pressButton(0, time: 10)
        #expect(sink.kinds == [InputKind.keyDown, InputKind.move, InputKind.buttonDown, InputKind.keyUp])
        sink.clear()
        pad.releaseButton(0) // the up isn't wrapped
        #expect(sink.kinds == [InputKind.buttonUp])
        // Moves aren't wrapped either.
        sink.clear()
        pad.move(dx: 1, dy: 1, dt: 1)
        #expect(sink.kinds == [InputKind.move])
    }

    /// A latched modifier held from the press to the last up (`modifierHold`): every move of a drag carries it, as a
    /// Mac's ⌥-drag does, from a click button and from tap-and-hold alike; one hold for a click button and a drag
    /// together; ups held back by a screen switch go before it lifts; `releaseAll` lifts it.
    @Test func modifierHoldSpansTheDrag() {
        var holds = 0
        var lifts = 0
        let option = Int(MacModifier.option.eventFlags)
        pad.modifierHold = { [sink] in
            holds += 1
            sink.sendInput(kind: InputKind.keyDown, x: 58, y: 0, a: option, b: 0)
            return {
                lifts += 1
                sink.sendInput(kind: InputKind.keyUp, x: 58, y: 0, a: 0, b: 0)
            }
        }
        pad.modifierWrap = { _ in Issue.record("no press is wrapped while a hold is set") }

        // A click button: ⌥ down before the button, through the drag's moves, up after the button's up.
        pad.pressButton(0, time: 1)
        pad.move(dx: 10, dy: 0, dt: 1)
        pad.move(dx: 5, dy: 0, dt: 1)
        #expect(sink.kinds == [InputKind.keyDown, InputKind.move, InputKind.buttonDown, InputKind.move, InputKind.move])
        #expect(lifts == 0, "held while the drag moves")
        pad.releaseButton(0)
        #expect(sink.kinds.suffix(2) == [InputKind.buttonUp, InputKind.keyUp])
        #expect(holds == 1 && lifts == 1)

        // Tap and hold, then drag (`beginDrag`): the same.
        sink.clear()
        pad.beginDrag()
        pad.move(dx: 3, dy: 0, dt: 1)
        pad.endDrag()
        #expect(sink.kinds == [InputKind.keyDown, InputKind.buttonDown, InputKind.move, InputKind.buttonUp,
                               InputKind.keyUp])
        #expect(holds == 2 && lifts == 2)

        // A drag and the Right click button together: one hold, lifted after the last up.
        sink.clear()
        pad.beginDrag()
        pad.pressButton(1, time: 20)
        pad.endDrag()
        #expect(lifts == 2, "the Right button is still down")
        pad.releaseButton(1)
        #expect(sink.kinds.first == InputKind.keyDown && sink.kinds.last == InputKind.keyUp)
        #expect(sink.kinds.filter { $0 == InputKind.keyDown }.count == 1 && holds == 3 && lifts == 3)

        // An up held back by a screen switch goes first, then ⌥.
        sink.clear()
        pad.onPushPastEdge = { _, _, _, _ in true }
        pad.pressButton(0, time: 30)
        pad.move(dx: 5_000, dy: 0, dt: 0.01)
        #expect(pad.switching)
        pad.releaseButton(0)
        #expect(lifts == 3, "the up waits for the switch, and so does ⌥")
        pad.switchEnded(at: (x: 10, y: 10, width: 1920, height: 1080))
        #expect(sink.kinds.suffix(2) == [InputKind.buttonUp, InputKind.keyUp] && lifts == 4)

        // Let go of everything: ⌥ goes up last.
        sink.clear()
        pad.onPushPastEdge = nil
        pad.pressButton(0, time: 40)
        pad.releaseAll()
        #expect(sink.kinds.suffix(2) == [InputKind.buttonUp, InputKind.keyUp] && holds == 5 && lifts == 5)
    }

    /// Without a hold, a tap-and-hold drag's press is wrapped like a click button's (the modifiers lift before the
    /// moves, as before `modifierHold`).
    @Test func dragPressWrappedWithoutHold() {
        pad.modifierWrap = { [sink] body in
            sink.sendInput(kind: InputKind.keyDown, x: 55, y: 0, a: Int(MacModifier.command.eventFlags), b: 0)
            body()
            sink.sendInput(kind: InputKind.keyUp, x: 55, y: 0, a: 0, b: 0)
        }
        pad.beginDrag()
        pad.move(dx: 1, dy: 0, dt: 1)
        pad.endDrag()
        #expect(sink.kinds == [InputKind.keyDown, InputKind.buttonDown, InputKind.keyUp, InputKind.move,
                               InputKind.buttonUp])
    }

    @Test func clickButtonsCountAndDrag() {
        pad.pressButton(0, time: 1)
        pad.releaseButton(0)
        pad.pressButton(0, time: 1.3)
        #expect(sink.events.filter { $0.kind == InputKind.buttonDown }.map(\.a) == [1, 2])
        pad.move(dx: 10, dy: 0, dt: 1) // held: the Mac sees a drag
        pad.releaseButton(0)
        #expect(sink.events.last == InputEvent(kind: InputKind.buttonUp, x: 980, y: 540, a: 2, b: 0))
        // A repeated press while held does nothing.
        sink.clear()
        pad.pressButton(1, time: 5)
        pad.pressButton(1, time: 5.1)
        #expect(sink.events.filter { $0.kind == InputKind.buttonDown }.count == 1)
    }

    @Test func releaseAllLiftsEverything() {
        var stopped = 0
        pad.onReleaseAll = { stopped += 1 }
        pad.pressButton(0, time: 0)
        pad.pressButton(1, time: 0)
        pad.pressScroll()
        pad.beginDrag() // Left click already holds the button: no second down
        sink.clear()
        pad.releaseAll()
        #expect(stopped == 1)
        #expect(sink.events.filter { $0.kind == InputKind.buttonUp }.map(\.b).sorted() == [0, 1])
        #expect(pad.heldButtons.isEmpty && !pad.scrollHeld && !pad.dragging)
        sink.clear()
        pad.releaseAll() // idempotent
        #expect(sink.events.isEmpty)
    }

    @Test func edgePushHoldsMovesAndUpsUntilTheSwitchEnds() {
        var pushes = 0
        pad.onPushPastEdge = { _, _, _, _ in pushes += 1; return true }
        pad.pressButton(0, time: 0)
        sink.clear()
        pad.move(dx: 10_000, dy: 0, dt: 0.01)
        #expect(pushes == 1 && pad.switching)
        #expect(sink.events.isEmpty)
        pad.move(dx: 5, dy: 0, dt: 0.1) // held back
        pad.releaseButton(0)
        #expect(sink.events.isEmpty && pad.pendingUps.count == 1)
        pad.switchEnded(at: (x: 10, y: 20, width: 2560, height: 1440))
        #expect(!pad.switching && pad.canvasWidth == 2560)
        #expect(sink.events == [InputEvent(kind: InputKind.buttonUp, x: 10, y: 20, a: 1, b: 0)])
    }

    /// The handoff end to end: the push goes through `EdgeCrossingResolver`, the Host's answer comes back as a pixel
    /// on the new screen's picture, and the pad carries on there; the button let go meanwhile goes up once, there.
    @Test func crossingCarriesThePointerIntoTheNewScreen() throws {
        let main = ScreenInfo(id: 1, name: "Main", frame: CGRect(x: 0, y: 0, width: 1920, height: 1080), isMain: true)
        let left = ScreenInfo(id: 2, name: "Left", frame: CGRect(x: -1680, y: 30, width: 1680, height: 1050),
                              isMain: false)
        var target: EdgeCrossingResolver.Target?
        pad.onPushPastEdge = { x, y, w, h in
            target = EdgeCrossingResolver.target(from: main, in: [main, left], px: x, py: y, width: w, height: h)
            return target != nil
        }
        pad.adopt(x: 5, y: 540)
        pad.pressButton(0, time: 0) // holding a window's title bar
        sink.clear()
        pad.move(dx: -50, dy: 0, dt: 0.1)
        let t = try #require(target)
        #expect(pad.switching && t.screen.id == 2 && t.x == -1 && t.y == 540)
        #expect(sink.events.isEmpty, "the Host places the pointer (DISPLAY_SELECT carries it)")
        pad.move(dx: -10, dy: 0, dt: 0.1) // paused
        pad.releaseButton(0) // let go while the Mac switches: held back
        #expect(sink.events.isEmpty && pad.pendingUps.count == 1)
        // DISPLAY_SELECTED: the left screen's picture, and the pointer where the Host put it.
        let p = EdgeCrossingResolver.pixel(t.x, t.y, on: t.screen, width: 1680, height: 1050)
        #expect(p == (1679, 510))
        pad.switchEnded(at: (x: p.0, y: p.1, width: 1680, height: 1050))
        #expect(!pad.switching && pad.canvasWidth == 1680 && pad.canvasHeight == 1050 && pad.pixel == (1679, 510))
        #expect(sink.events == [InputEvent(kind: InputKind.buttonUp, x: 1679, y: 510, a: 1, b: 0)])
        #expect(pad.heldButtons.isEmpty)
        sink.clear()
        pad.move(dx: -1, dy: 0, dt: 1) // carries on from there
        #expect(sink.events.last?.kind == InputKind.move && sink.events.last?.y == 510)
        #expect(sink.events.last.map { $0.x < 1679 } == true)
    }

    @Test func wallOrFailedCrossing() {
        let main = ScreenInfo(id: 1, name: "Main", frame: CGRect(x: 0, y: 0, width: 1920, height: 1080), isMain: true)
        let gap = ScreenInfo(id: 2, name: "Gap", frame: CGRect(x: 1960, y: 0, width: 1920, height: 1080),
                             isMain: false)
        let left = ScreenInfo(id: 3, name: "Left", frame: CGRect(x: -1920, y: 0, width: 1920, height: 1080),
                              isMain: false)
        pad.onPushPastEdge = { x, y, w, h in
            EdgeCrossingResolver.target(from: main, in: [main, gap, left], px: x, py: y, width: w, height: h) != nil
        }
        // A wall: the pointer stops at the edge and the move is sent as before.
        pad.adopt(x: 1910, y: 500)
        pad.move(dx: 50, dy: 0, dt: 0.1)
        #expect(!pad.switching)
        #expect(sink.events.last == InputEvent(kind: InputKind.move, x: 1919, y: 500, a: 0, b: 0))
        // A crossing the Host refuses (or never answers): the held-back up goes at the old edge, nothing stays held.
        pad.adopt(x: 5, y: 540)
        pad.pressButton(0, time: 0)
        sink.clear()
        pad.move(dx: -50, dy: 0, dt: 0.1)
        #expect(pad.switching)
        pad.releaseButton(0)
        pad.switchEnded(at: nil)
        #expect(!pad.switching && pad.canvasWidth == 1920)
        #expect(sink.events == [InputEvent(kind: InputKind.buttonUp, x: 0, y: 540, a: 1, b: 0)])
        pad.switchEnded(at: (x: 1, y: 1, width: 1920, height: 1080)) // a late answer changes nothing
        #expect(sink.events.count == 1 && pad.pixel == (0, 540))
    }

    @Test func canvasChangesKeepThePointerProportional() {
        pad.setCanvas(width: 3840, height: 2160)
        #expect(pad.pixel == (1920, 1080))
        pad.setCanvas(width: 0, height: 100) // ignored
        #expect(pad.canvasWidth == 3840)
    }
}

@Suite("Input gate and relay") @MainActor
struct InputGateTests {
    @Test func gateDropsWhileClosed() {
        let sink = RecordingSink()
        let gate = InputGate()
        var sent: [UInt8] = []
        gate.onSent = { sent.append($0) }
        gate.sendInput(kind: 1, x: 0, y: 0, a: 0, b: 0)
        #expect(sink.events.isEmpty && !gate.isOpen)
        gate.open(to: sink)
        gate.sendInput(kind: 2, x: 1, y: 2, a: 1, b: 0)
        gate.close()
        gate.sendInput(kind: 3, x: 1, y: 2, a: 1, b: 0)
        #expect(sink.kinds == [2] && sent == [2])
    }

    /// darko-display Wave 11: each input the shut gate drops is counted and told (kind, button), none it lets
    /// through.
    @Test func gateCountsAndTellsWhatItDrops() {
        let sink = RecordingSink()
        let gate = InputGate()
        var dropped: [String] = []
        gate.onDropped = { kind, b in dropped.append("k\(kind) b\(b)") }
        gate.sendInput(kind: 2, x: 1, y: 2, a: 1, b: 1)
        gate.sendInput(kind: 1, x: 1, y: 2, a: 0, b: 0)
        gate.open(to: sink)
        gate.sendInput(kind: 3, x: 1, y: 2, a: 1, b: 1)
        #expect(gate.droppedWhileClosed == 2 && dropped == ["k2 b1", "k1 b0"] && sink.kinds == [3])
    }

    @Test func relayHoldsWeakly() {
        let relay = InputRelay()
        do {
            let sink = RecordingSink()
            relay.target = sink
            relay.sendInput(kind: 1, x: 0, y: 0, a: 0, b: 0)
            #expect(sink.events.count == 1)
        }
        #expect(relay.target == nil)
        relay.sendInput(kind: 1, x: 0, y: 0, a: 0, b: 0) // no crash, nowhere to go
    }

    @Test func connectReleaseLiftsEveryModifier() {
        let sink = RecordingSink()
        ConnectRelease.send(to: sink)
        #expect(sink.events.map(\.x) == [59, 58, 56, 55, 63])
        #expect(sink.events.allSatisfy { $0.kind == InputKind.keyUp && $0.a == 0 })
    }
}
