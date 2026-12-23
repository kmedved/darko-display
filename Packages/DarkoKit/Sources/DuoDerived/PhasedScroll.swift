// darko-display (MIT). INPUT kind 8 for the picture's touch and the trackpad deck: a touch scroll goes to the Mac as a
// trackpad's gesture, its fingers' phases and its glide's momentum on every event, so the Mac's apps scroll elastically
// and tell a flick from a drag. DuoDerived doesn't import GlassActWire (InputGate.swift), so the types here mirror
// Glass Act's `WireScrollPhase`, `WireMomentumPhase` and `PhasedScroll`
// (vendor/glassact/Sources/GlassActWire/ScrollPhases.swift) bit for bit; DarkoDisplayTests checks them against it.
import CoreGraphics
import Foundation

/// A scroll gesture's phase (kind 8's `b`, low byte): `GlassActWire.WireScrollPhase`.
public enum ScrollPhase: UInt8, Sendable, CaseIterable {
    case none = 0
    case began = 1
    case changed = 2
    case ended = 3
    case cancelled = 4
    case mayBegin = 5
    case stationary = 6
}

/// The momentum after a gesture (kind 8's `b`, second byte): `GlassActWire.WireMomentumPhase`.
public enum MomentumPhase: UInt8, Sendable, CaseIterable {
    case none = 0
    case began = 1
    case changed = 2
    case ended = 3
    case cancelled = 4
}

/// INPUT kind 8 (`GlassActWire.PhasedScroll`): `a` = dx i16 in the low 16 bits, dy i16 in the high 16; `b` = the
/// phase in the low byte, the momentum in the next, the rest 0. dx and dy are kind 7's: Mac points, the content
/// following the finger.
public struct PhasedScroll: Equatable, Sendable {
    public static let kind = InputKind.phasedScroll

    public var dx: Int16
    public var dy: Int16
    public var phase: ScrollPhase
    public var momentum: MomentumPhase

    public init(dx: Int16, dy: Int16, phase: ScrollPhase, momentum: MomentumPhase) {
        self.dx = dx
        self.dy = dy
        self.phase = phase
        self.momentum = momentum
    }

    /// INPUT's `a`: Glass Act's `Int32`, widened with its sign.
    public var a: Int {
        Int(Int32(bitPattern: UInt32(UInt16(bitPattern: dy)) << 16 | UInt32(UInt16(bitPattern: dx))))
    }

    /// INPUT's `b`.
    public var b: Int { Int(phase.rawValue) | Int(momentum.rawValue) << 8 }
}

/// One device's scrolling as it goes out: whole Mac points, fractions carried to the next event. With phases (kind 8)
/// the fingers' gesture and the glide after it each open with their first whole delta (`began`, never empty), carry
/// `changed` after, and close with an end of their own, with no delta; a part opening closes the other first. Without
/// phases (kind 7) only deltas go and the ends send nothing. An open gesture keeps kind 8 until it closes.
struct ScrollOutput {
    enum Send {
        case points(dx: Int, dy: Int)
        case phased(PhasedScroll)
    }

    private(set) var remainder = CGPoint.zero
    private(set) var fingersOpen = false
    private(set) var momentumOpen = false

    mutating func resetRemainder() { remainder = .zero }

    /// A delta in Mac points: the fingers' (`momentum` false) or the glide's.
    mutating func move(dx: CGFloat, dy: CGFloat, momentum: Bool, phased: Bool) -> [Send] {
        var out: [Send] = []
        let phases = phased || fingersOpen || momentumOpen
        if momentum, fingersOpen, let fingers = end(momentum: false, cancelled: false) { out.append(.phased(fingers)) }
        if !momentum, momentumOpen, let glide = end(momentum: true, cancelled: true) { out.append(.phased(glide)) }
        remainder.x += dx.isFinite ? dx : 0
        remainder.y += dy.isFinite ? dy : 0
        // An i16 per event: past it the rest carries (kind 7's i32 is far past any finger).
        let limit = phases ? CGFloat(Int16.max) : CGFloat(Int32.max)
        let sx = min(max(remainder.x.rounded(.towardZero), -limit), limit)
        let sy = min(max(remainder.y.rounded(.towardZero), -limit), limit)
        remainder.x -= sx
        remainder.y -= sy
        guard sx != 0 || sy != 0 else { return out }
        guard phases else { return out + [.points(dx: Int(sx), dy: Int(sy))] }
        var scroll = PhasedScroll(dx: Int16(sx), dy: Int16(sy), phase: .none, momentum: .none)
        if momentum {
            scroll.momentum = momentumOpen ? .changed : .began
            momentumOpen = true
        } else {
            scroll.phase = fingersOpen ? .changed : .began
            fingersOpen = true
        }
        return out + [.phased(scroll)]
    }

    /// The fingers lifted (`momentum` false) or the glide stopped: that part's end, with no delta, if it is open.
    /// The fractions left go either way.
    mutating func end(momentum: Bool, cancelled: Bool) -> PhasedScroll? {
        remainder = .zero
        if momentum {
            guard momentumOpen else { return nil }
            momentumOpen = false
            return PhasedScroll(dx: 0, dy: 0, phase: .none, momentum: cancelled ? .cancelled : .ended)
        }
        guard fingersOpen else { return nil }
        fingersOpen = false
        return PhasedScroll(dx: 0, dy: 0, phase: cancelled ? .cancelled : .ended, momentum: .none)
    }

    /// Whatever is open, closed as the Host closes a session's gesture (`GlassActWire.ScrollGestureState.close`): the
    /// fingers' cancelled, then the glide ended.
    mutating func close() -> [PhasedScroll] {
        [end(momentum: false, cancelled: true), end(momentum: true, cancelled: false)].compactMap { $0 }
    }
}

/// The scrolling half of the picture's touch and of the trackpad deck. Scroll amounts are Mac points, unscaled (kinds 7
/// and 8), the content following the fingers.
@MainActor
public class ScrollSender {
    public let sink: any InputSink
    /// Scrolls go out with their gesture's phases (kind 8): the session's Host takes them (Glass Act's
    /// `ViewerController.sendsScrollPhases`). Otherwise kind 7, and a gesture's ends send nothing.
    public var sendsScrollPhases = false
    private var scrollOut = ScrollOutput()

    init(sink: any InputSink) { self.sink = sink }

    /// Where the Mac scrolls, canvas pixels.
    var scrollPoint: (Int, Int) { (0, 0) }
    /// Mac points per unit the view scrolls in.
    var scrollScale: CGFloat { 1 }

    /// The fingers moved. With phases, the gesture opens with its first whole point (`began`) and carries `changed`
    /// after.
    public func scroll(dx: CGFloat, dy: CGFloat) { scrollBy(dx: dx, dy: dy, momentum: false) }

    /// The fingers lifted: with phases, the gesture's end (`ended`, no delta). Fractions left go.
    public func endScroll() { sendScroll(scrollOut.end(momentum: false, cancelled: false)) }

    /// The system took the touches: with phases, the gesture's `cancelled`.
    public func cancelScroll() { sendScroll(scrollOut.end(momentum: false, cancelled: true)) }

    /// One frame of the glide after a flick: with phases, the momentum's (`began` on the first, `changed` after);
    /// without, a scroll like the fingers'.
    public func glide(dx: CGFloat, dy: CGFloat) { scrollBy(dx: dx, dy: dy, momentum: true) }

    /// The glide slowed to a stop: with phases, the momentum's `ended`.
    public func endGlide() { sendScroll(scrollOut.end(momentum: true, cancelled: false)) }

    /// The glide was cut short (a touch, the Scroll button's release, a release of everything): with phases, the
    /// momentum's `cancelled`.
    public func cancelGlide() { sendScroll(scrollOut.end(momentum: true, cancelled: true)) }

    public func resetScroll() { scrollOut.resetRemainder() }

    /// Whatever scroll gesture is open ends (the fingers' cancelled, the glide ended), as the Host ends one.
    func closeScroll() { for scroll in scrollOut.close() { sendScroll(scroll) } }

    private func scrollBy(dx: CGFloat, dy: CGFloat, momentum: Bool) {
        let k = scrollScale
        for out in scrollOut.move(dx: dx * k, dy: dy * k, momentum: momentum, phased: sendsScrollPhases) {
            switch out {
            case let .points(sx, sy):
                let p = scrollPoint
                sink.sendInput(kind: InputKind.scrollPoints, x: p.0, y: p.1, a: sx, b: sy)
            case let .phased(scroll):
                sendScroll(scroll)
            }
        }
    }

    private func sendScroll(_ scroll: PhasedScroll?) {
        guard let scroll else { return }
        let p = scrollPoint
        sink.sendInput(kind: PhasedScroll.kind, x: p.0, y: p.1, a: scroll.a, b: scroll.b)
    }
}

/// The glide after a flicked scroll (the picture's touch, the trackpad deck), the same at any display rate: the
/// velocity keeps 0.93 of itself per 60th of a second (on 120 Hz ProMotion as on 60 Hz) and stops under 20 pt/s. A
/// lift flicks when the scroll's smoothed velocity is over 60 pt/s and it last moved under 0.12 s before.
public enum ScrollGlide {
    /// The velocity kept per 60th of a second.
    public static let friction = 0.93
    /// The glide stops under this (pt/s).
    public static let stopSpeed: CGFloat = 20
    /// A lift glides from over this (pt/s)...
    public static let flickSpeed: CGFloat = 60
    /// ...when the scroll moved within this (s): a finger lifting a little after the other keeps the flick.
    public static let liftWindow: TimeInterval = 0.12
    /// The velocity's smoothing time constant (s): a move's weight is `1 - e^(-dt/τ)`, about 0.35 at 60 Hz.
    public static let smoothing: TimeInterval = 0.04

    /// A display frame's duration (s), bounded: a stall can't jump the glide, a duplicate frame can't stop it.
    public static func frameDuration(_ dt: TimeInterval) -> TimeInterval {
        dt.isFinite ? min(0.05, max(0.001, dt)) : 1.0 / 60
    }

    /// What the velocity keeps over `dt` seconds.
    public static func decay(dt: TimeInterval) -> CGFloat {
        CGFloat(pow(friction, frameDuration(dt) * 60))
    }

    /// One frame of the glide: the velocity decays, and the scroll for the frame (pt), or nil once it is too slow
    /// (the glide is over).
    public static func step(_ velocity: inout CGPoint, dt: TimeInterval) -> CGPoint? {
        let dt = frameDuration(dt)
        let k = decay(dt: dt)
        velocity.x *= k
        velocity.y *= k
        guard hypot(velocity.x, velocity.y) > stopSpeed else { return nil }
        return CGPoint(x: velocity.x * CGFloat(dt), y: velocity.y * CGFloat(dt))
    }

    /// The scroll's velocity (pt/s) after a move of `move` points `dt` seconds after the last: smoothed by the time
    /// between moves (the same at any touch rate), the first move taken as it is, a move under a millisecond after the
    /// last (a duplicate timestamp) left out.
    public static func smoothed(_ velocity: CGPoint, move: CGPoint, dt: TimeInterval) -> CGPoint {
        guard dt.isFinite, dt >= 0.001 else { return velocity }
        let sample = CGPoint(x: move.x / CGFloat(dt), y: move.y / CGFloat(dt))
        guard velocity != .zero else { return sample }
        let w = CGFloat(1 - exp(-dt / smoothing))
        return CGPoint(x: velocity.x + (sample.x - velocity.x) * w, y: velocity.y + (sample.y - velocity.y) * w)
    }

    /// The lift starts a glide: fast enough, and the scroll moved within `liftWindow` of it.
    public static func flicks(velocity: CGPoint, sinceLastScroll: TimeInterval) -> Bool {
        hypot(velocity.x, velocity.y) > flickSpeed && sinceLastScroll < liftWindow
    }
}
