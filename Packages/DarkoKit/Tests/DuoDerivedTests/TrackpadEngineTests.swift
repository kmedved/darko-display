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

@Suite("TrackpadEngine") @MainActor
struct TrackpadEngineTests {
    let sink = RecordingSink()
    let pad: TrackpadEngine

    init() { pad = TrackpadEngine(sink: sink) }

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

    @Test func hostPointerUntilFirstTouch() {
        pad.hostPointer(x: 100, y: 200)
        #expect(pad.pixel == (100, 200))
        pad.move(dx: 0, dy: 0, dt: 0)
        pad.hostPointer(x: 5, y: 5)
        #expect(pad.pixel == (100, 200))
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
