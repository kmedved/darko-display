// darko-display (MIT). Wave 13B: INPUT kind 8 from the picture's touch and the trackpad deck — the wire layout (Glass
// Act's `PhasedScroll`, pinned here by value; DarkoDisplayTests checks it against GlassActWire itself), each engine's
// gesture from its first delta to its glide's end, kind 7 without phases, and the glide's frame-rate independence.
import CoreGraphics
import DarkoCore
import DuoDerived
import Foundation
import Testing

private func phased(_ dx: Int16, _ dy: Int16, _ phase: ScrollPhase, _ momentum: MomentumPhase = .none,
                    at p: (Int, Int)) -> InputEvent {
    let s = PhasedScroll(dx: dx, dy: dy, phase: phase, momentum: momentum)
    return InputEvent(kind: InputKind.phasedScroll, x: p.0, y: p.1, a: s.a, b: s.b)
}

private func points(_ dx: Int, _ dy: Int, at p: (Int, Int)) -> InputEvent {
    InputEvent(kind: InputKind.scrollPoints, x: p.0, y: p.1, a: dx, b: dy)
}

// MARK: - The wire

@Suite("PhasedScroll: kind 8 on the wire")
struct PhasedScrollWireTests {
    @Test func kindAndPhaseValuesAreGlassActs() {
        #expect(InputKind.phasedScroll == 8 && PhasedScroll.kind == 8)
        #expect(InputKind.phasedScroll == DarkoInputKind.phasedScroll)
        #expect(ScrollPhase.allCases.map(\.rawValue) == [0, 1, 2, 3, 4, 5, 6])
        #expect([ScrollPhase.none, .began, .changed, .ended, .cancelled, .mayBegin, .stationary].map(\.rawValue)
                    == [0, 1, 2, 3, 4, 5, 6])
        #expect([MomentumPhase.none, .began, .changed, .ended, .cancelled].map(\.rawValue) == [0, 1, 2, 3, 4])
    }

    /// `a` = dx in the low 16 bits, dy in the high 16, as Glass Act's `Int32`; `b` = phase, then momentum.
    @Test func packsBitForBit() {
        let up = PhasedScroll(dx: 1, dy: 2, phase: .began, momentum: .none)
        #expect(up.a == 0x0002_0001 && up.b == 1)
        let back = PhasedScroll(dx: -1, dy: -2, phase: .none, momentum: .changed)
        #expect(back.a == Int(Int32(bitPattern: 0xFFFE_FFFF)) && back.a == -65537 && back.b == 2 << 8)
        let extremes = PhasedScroll(dx: .max, dy: .min, phase: .stationary, momentum: .cancelled)
        #expect(extremes.a == Int(Int32(bitPattern: 0x8000_7FFF)) && extremes.b == 6 | 4 << 8)
        let left = PhasedScroll(dx: -300, dy: 0, phase: .changed, momentum: .none)
        #expect(left.a == 0x0000_FED4 && left.b == 2)
        // The Host's lease makes the same ends (`SyntheticRelease.scrollGestureEnd`).
        #expect(PhasedScroll(dx: 0, dy: 0, phase: .cancelled, momentum: .none).b
                    == SyntheticRelease.scrollGestureEnd(momentum: false, x: 0, y: 0).b)
        #expect(PhasedScroll(dx: 0, dy: 0, phase: .none, momentum: .ended).b
                    == SyntheticRelease.scrollGestureEnd(momentum: true, x: 0, y: 0).b)
    }

    @Test func everyPhaseRoundTrips() {
        let deltas: [(Int16, Int16)] = [(0, 0), (1, -1), (-32767, 32767), (.min, .max), (123, -4567)]
        for phase in ScrollPhase.allCases {
            for momentum in MomentumPhase.allCases {
                for (dx, dy) in deltas {
                    let s = PhasedScroll(dx: dx, dy: dy, phase: phase, momentum: momentum)
                    #expect(PhasedScroll(a: s.a, b: s.b) == s)
                    #expect(Int32(exactly: s.a) != nil && (0 ... 0xFFFF).contains(s.b))
                }
            }
        }
        // Unknown phases (a newer peer's) read as none; the reserved bits are ignored.
        #expect(PhasedScroll(a: 0, b: 0x00FF_0907) == PhasedScroll(dx: 0, dy: 0, phase: .none, momentum: .none))
    }
}

// MARK: - The picture's touch

@Suite("DirectTouchEngine: phased scrolls") @MainActor
struct DirectTouchPhasedScrollTests {
    let sink = RecordingSink()
    let touch: DirectTouchEngine
    let at = (100, 200)

    init() {
        touch = DirectTouchEngine(sink: sink)
        touch.sendsScrollPhases = true
    }

    @Test func aFlickIsOneGestureThenItsGlide() {
        touch.beginScroll(at: at)
        #expect(sink.events == [InputEvent(kind: InputKind.move, x: 100, y: 200, a: 0, b: 0)])
        sink.clear()
        touch.scroll(dx: 0.4, dy: 0) // under a point: no empty `began`
        #expect(sink.events.isEmpty)
        touch.scroll(dx: 2, dy: -3.5)
        touch.scroll(dx: 1, dy: 1)
        touch.endScroll()
        touch.glide(dx: 5, dy: 0)
        touch.glide(dx: 3.5, dy: 0)
        touch.glide(dx: 0.4, dy: 0) // 0.9: nothing whole, no empty `changed`
        touch.endGlide()
        #expect(sink.events == [
            phased(2, -3, .began, at: at), phased(1, 0, .changed, at: at), phased(0, 0, .ended, at: at),
            phased(5, 0, .none, .began, at: at), phased(3, 0, .none, .changed, at: at),
            phased(0, 0, .none, .ended, at: at),
        ])
        sink.clear()
        touch.endScroll()
        touch.endGlide()
        touch.cancelGlide()
        #expect(sink.events.isEmpty, "nothing open, nothing sent")
    }

    @Test func cancelsAndCutsShort() {
        touch.beginScroll(at: at)
        touch.scroll(dx: 0, dy: 4)
        touch.cancelScroll()
        touch.glide(dx: 0, dy: 9)
        touch.cancelGlide() // a new touch
        #expect(Array(sink.events.dropFirst()) == [
            phased(0, 4, .began, at: at), phased(0, 0, .cancelled, at: at),
            phased(0, 9, .none, .began, at: at), phased(0, 0, .none, .cancelled, at: at),
        ])
        // A finger scrolling while a glide nobody stopped still coasts: the glide is cancelled first.
        sink.clear()
        touch.glide(dx: 7, dy: 0)
        touch.scroll(dx: -2, dy: 0)
        #expect(sink.events == [phased(7, 0, .none, .began, at: at), phased(0, 0, .none, .cancelled, at: at),
                                phased(-2, 0, .began, at: at)])
        // A new scroll's start closes what is open before the pointer moves.
        sink.clear()
        touch.beginScroll(at: (5, 6))
        #expect(sink.events == [phased(0, 0, .cancelled, at: at),
                                InputEvent(kind: InputKind.move, x: 5, y: 6, a: 0, b: 0)])
    }

    @Test func releaseAllClosesAnOpenGesture() {
        touch.beginScroll(at: at)
        touch.scroll(dx: 3, dy: 0)
        sink.clear()
        touch.releaseAll()
        #expect(sink.events == [phased(0, 0, .cancelled, at: at)], "the fingers' gesture: cancelled")
        sink.clear()
        touch.glide(dx: 3, dy: 0)
        touch.releaseAll()
        #expect(sink.events == [phased(3, 0, .none, .began, at: at), phased(0, 0, .none, .ended, at: at)],
                "the glide: ended, as the Host ends one")
        sink.clear()
        touch.releaseAll()
        #expect(sink.events.isEmpty, "once")
    }

    @Test func deltasClampToAnInt16AndCarry() {
        touch.beginScroll(at: at)
        sink.clear()
        touch.scroll(dx: 40_000, dy: -40_000.5)
        touch.scroll(dx: 0, dy: 0)
        #expect(sink.events == [phased(32767, -32767, .began, at: at), phased(7233, -7233, .changed, at: at)])
    }

    @Test func aShrunkPictureScrollsInFullSizePoints() {
        touch.setCanvas(width: 960, height: 540, fullWidth: 1920)
        touch.beginScroll(at: at)
        sink.clear()
        touch.scroll(dx: 1.5, dy: 0)
        touch.glide(dx: 0, dy: -2)
        #expect(sink.events == [phased(3, 0, .began, at: at), phased(0, 0, .ended, at: at),
                                phased(0, -4, .none, .began, at: at)])
    }

    @Test func aGestureKeepsTheKindItOpenedIn() {
        touch.beginScroll(at: at)
        touch.scroll(dx: 1, dy: 0)
        touch.sendsScrollPhases = false // the session ended mid-gesture
        touch.scroll(dx: 1, dy: 0)
        touch.endScroll()
        touch.scroll(dx: 1, dy: 0)
        #expect(Array(sink.events.dropFirst()) == [phased(1, 0, .began, at: at), phased(1, 0, .changed, at: at),
                                                   phased(0, 0, .ended, at: at), points(1, 0, at: at)])
    }

    @Test func withoutPhasesScrollsAreKind7AndEndsSendNothing() {
        touch.sendsScrollPhases = false
        touch.beginScroll(at: at)
        sink.clear()
        touch.scroll(dx: 2.5, dy: 0)
        touch.endScroll()
        touch.glide(dx: 1.5, dy: -1)
        touch.glide(dx: 0.6, dy: 0)
        touch.endGlide()
        touch.cancelGlide()
        touch.cancelScroll()
        touch.releaseAll()
        #expect(sink.events == [points(2, 0, at: at), points(1, -1, at: at), points(1, 0, at: at)])
    }

    /// The Host's input lease (DarkoCore) reads the engine's gesture as closed after each end and after `releaseAll`:
    /// it has nothing of its own to end.
    @Test func theHostsLeaseSeesEveryGestureClosed() {
        var gate = HostInputLeaseGate()
        let lease = gate.issueLease(nowUS: 1_000)
        _ = gate.acceptResync(DarkoInputResync(generation: 1, token: lease.token, surfacePresentedSeq: 1), nowUS: 1_000)
        var now: UInt64 = 1_000
        func feed() {
            for e in sink.events {
                now += 1_000
                gate.stageStamp(DarkoInputStamp(generation: 1, token: lease.token,
                                                isRelease: DarkoInputKind.isRelease(e.kind)))
                #expect(gate.evaluateInput(kind: e.kind, x: e.x, y: e.y, a: e.a, b: e.b, nowUS: now) == .allow)
            }
            sink.clear()
        }
        touch.beginScroll(at: at)
        touch.scroll(dx: 4, dy: 4)
        touch.endScroll()
        touch.glide(dx: 4, dy: 4)
        touch.endGlide()
        feed()
        #expect(gate.releaseAll().isEmpty)
        touch.beginScroll(at: at)
        touch.scroll(dx: 4, dy: 4)
        feed()
        #expect(!gate.releaseAll().isEmpty, "open: the Host would end it")
        touch.beginScroll(at: at)
        touch.scroll(dx: 4, dy: 4)
        touch.releaseAll()
        touch.glide(dx: 4, dy: 4)
        touch.releaseAll()
        feed()
        #expect(gate.releaseAll().isEmpty)
    }
}

// MARK: - The trackpad deck

@Suite("TrackpadEngine: phased scrolls") @MainActor
struct TrackpadPhasedScrollTests {
    let sink = RecordingSink()
    let pad: TrackpadEngine
    let at = (960, 540)

    init() {
        pad = TrackpadEngine(sink: sink, now: { 1000 })
        pad.sendsScrollPhases = true
    }

    @Test func twoFingersThenTheirGlide() {
        pad.scroll(dx: 1.5, dy: -2.7)
        pad.scroll(dx: 0.6, dy: 0)
        pad.scroll(dx: 0.2, dy: 0.2) // remainders 0.3, -0.5: nothing whole, nothing sent
        pad.endScroll()
        pad.glide(dx: 4, dy: 0)
        pad.glide(dx: 2, dy: 0)
        pad.endGlide()
        #expect(sink.events == [
            phased(1, -2, .began, at: at), phased(1, 0, .changed, at: at), phased(0, 0, .ended, at: at),
            phased(4, 0, .none, .began, at: at), phased(2, 0, .none, .changed, at: at),
            phased(0, 0, .none, .ended, at: at),
        ])
    }

    @Test func theScrollButtonsOneFingerScrollEndsWithIt() {
        var released = 0
        pad.onScrollReleased = { released += 1 }
        pad.pressScroll()
        pad.move(dx: 3, dy: 4, dt: 0.1)
        pad.move(dx: 1, dy: 0, dt: 0.1)
        pad.releaseScroll()
        #expect(sink.events == [phased(3, 4, .began, at: at), phased(1, 0, .changed, at: at),
                                phased(0, 0, .ended, at: at)])
        #expect(released == 1 && !pad.scrollHeld)
        sink.clear()
        pad.move(dx: 1, dy: 0, dt: 1)
        #expect(sink.kinds == [InputKind.move], "the pointer again")
        // Its glide stops with the button: cancelled.
        pad.pressScroll()
        pad.move(dx: 0, dy: 2, dt: 0.01)
        pad.endScroll()
        pad.glide(dx: 0, dy: 5)
        sink.clear()
        pad.releaseScroll()
        #expect(sink.events == [phased(0, 0, .none, .cancelled, at: pad.pixel)])
    }

    @Test func releaseAllClosesWhatTheViewLeftOpen() {
        var viewStopped = 0
        pad.onReleaseAll = { viewStopped += 1 }
        pad.scroll(dx: 0, dy: 3)
        sink.clear()
        pad.releaseAll()
        #expect(sink.events == [phased(0, 0, .cancelled, at: at)] && viewStopped == 1)
        sink.clear()
        pad.glide(dx: 0, dy: 3)
        pad.releaseAll()
        #expect(sink.events == [phased(0, 3, .none, .began, at: at), phased(0, 0, .none, .ended, at: at)])
        // The view stops its glide first (`onReleaseAll`): then it is the momentum's cancel, once.
        sink.clear()
        pad.onReleaseAll = { [pad] in pad.cancelGlide() }
        pad.glide(dx: 0, dy: 3)
        pad.releaseAll()
        #expect(sink.events == [phased(0, 3, .none, .began, at: at), phased(0, 0, .none, .cancelled, at: at)])
    }

    @Test func cancelledTouchesCancelTheGesture() {
        pad.scroll(dx: -5, dy: 0)
        pad.cancelScroll()
        pad.cancelScroll()
        #expect(sink.events == [phased(-5, 0, .began, at: at), phased(0, 0, .cancelled, at: at)])
    }

    @Test func withoutPhasesGlidesAreKind7AndEndsSendNothing() {
        pad.sendsScrollPhases = false
        pad.scroll(dx: 1.5, dy: 0)
        pad.endScroll()
        pad.glide(dx: 2.5, dy: 0)
        pad.endGlide()
        pad.cancelGlide()
        pad.releaseAll()
        #expect(sink.events == [points(1, 0, at: at), points(2, 0, at: at)])
    }
}

// MARK: - The glide

@Suite("ScrollGlide")
struct ScrollGlideTests {
    /// 0.5 s at 60 Hz and at 120 Hz (ProMotion): the same velocity left, and nearly the same distance. The old 0.93 a
    /// tick kept 0.93^60 ≈ 1 % at 120 Hz, against 0.93^30 ≈ 11 % at 60 Hz.
    @Test func decayIsTheSameAtAnyDisplayRate() {
        func run(hz: Double) -> (velocity: CGPoint, distance: CGFloat) {
            var v = CGPoint(x: 0, y: 1000)
            var distance: CGFloat = 0
            for _ in 0 ..< Int(0.5 * hz) {
                guard let d = ScrollGlide.step(&v, dt: 1 / hz) else { break }
                distance += d.y
            }
            return (v, distance)
        }
        let at60 = run(hz: 60), at120 = run(hz: 120)
        #expect(abs(at60.velocity.y - 1000 * pow(0.93, 30)) < 1e-6)
        #expect(abs(at120.velocity.y - at60.velocity.y) < 1e-6)
        #expect(abs(at120.distance - at60.distance) / at60.distance < 0.03, "\(at60.distance) \(at120.distance)")
        #expect(abs(ScrollGlide.decay(dt: 1.0 / 120) * ScrollGlide.decay(dt: 1.0 / 120) - 0.93) < 1e-12)
    }

    @Test func framesAreBoundedAndTheGlideStops() {
        #expect(ScrollGlide.frameDuration(0) == 0.001)
        #expect(ScrollGlide.frameDuration(1) == 0.05)
        #expect(ScrollGlide.frameDuration(.nan) == 1.0 / 60)
        var v = CGPoint(x: 21, y: 0)
        #expect(ScrollGlide.step(&v, dt: 1.0 / 60) == nil, "under 20 pt/s: over")
        var fast = CGPoint(x: 0, y: -600)
        #expect(ScrollGlide.step(&fast, dt: 1.0 / 60) != nil)
        #expect(fast.y < 0, "direction kept")
    }

    @Test func velocityIsSmoothedTheSameAtAnyTouchRate() {
        #expect(ScrollGlide.smoothed(.zero, move: CGPoint(x: 15.625, y: 0), dt: 1.0 / 64) == CGPoint(x: 1000, y: 0),
                "the first move seeds it")
        let v = CGPoint(x: 1000, y: 0)
        #expect(ScrollGlide.smoothed(v, move: CGPoint(x: 50, y: 0), dt: 0.0005) == v, "a duplicate timestamp: ignored")
        // The finger stops for 50 ms: the same smoothed velocity from three 60 Hz moves as from six 120 Hz ones.
        func stopped(hz: Double) -> CGFloat {
            var s = v
            for _ in 0 ..< Int(0.05 * hz) { s = ScrollGlide.smoothed(s, move: CGPoint(x: 0.0001, y: 0), dt: 1 / hz) }
            return s.x
        }
        #expect(abs(stopped(hz: 60) - stopped(hz: 120)) < 0.1)
        #expect(abs(stopped(hz: 60) - 1000 * exp(-0.05 / ScrollGlide.smoothing)) < 1)
        // One noisy sample moves it a third of the way at 60 Hz, not all the way (the last 8 ms decided it before).
        let noisy = ScrollGlide.smoothed(v, move: .zero, dt: 1.0 / 60)
        #expect(noisy.x > 600 && noisy.x < 700)
    }

    /// The lift glides when the scroll moved within 0.12 s: a second finger lifting 50–100 ms after the first (its
    /// own moves scroll nothing) still flicks.
    @Test func aStaggeredLiftStillFlicks() {
        let v = CGPoint(x: 0, y: 400)
        #expect(ScrollGlide.flicks(velocity: v, sinceLastScroll: 0.01))
        #expect(ScrollGlide.flicks(velocity: v, sinceLastScroll: 0.1))
        #expect(!ScrollGlide.flicks(velocity: v, sinceLastScroll: 0.12))
        #expect(!ScrollGlide.flicks(velocity: CGPoint(x: 59, y: 0), sinceLastScroll: 0))
        #expect(ScrollGlide.flicks(velocity: CGPoint(x: 45, y: 45), sinceLastScroll: 0))
    }
}
