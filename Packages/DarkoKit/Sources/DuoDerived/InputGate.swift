// Adapted from Duo Desktop app/DuoDesktop/Input.swift at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes: no GlassActSession import (the app adapts ViewerController);
// main-actor isolation made explicit for Swift 6; modifiers come from `DarkoCore.MacModifier`.
import DarkoCore

/// Where input goes: Glass Act's `ViewerController.sendInputIfAccepted` (INPUT, 0x0E), or a recorder in tests.
/// Kinds: 1 move, 2 button down, 3 button up (a = click count, b = button: 0 left, 1 right), 7 scroll in points
/// (a = horizontal, b = vertical), 8 scroll in points with its gesture's phases (`PhasedScroll`), 5 key down, 6 key up
/// (x = key code, a = CGEventFlags).
@MainActor
public protocol InputSink: AnyObject {
    @discardableResult
    func sendInputIfAccepted(kind: UInt8, x: Int, y: Int, a: Int, b: Int) -> Bool
}

public extension InputSink {
    func sendInput(kind: UInt8, x: Int, y: Int, a: Int, b: Int) {
        sendInputIfAccepted(kind: kind, x: x, y: y, a: a, b: b)
    }
}

public enum InputKind {
    public static let move: UInt8 = 1
    public static let buttonDown: UInt8 = 2
    public static let buttonUp: UInt8 = 3
    public static let keyDown: UInt8 = 5
    public static let keyUp: UInt8 = 6
    public static let scrollPoints: UInt8 = 7
    /// A scroll with its gesture's phases (`PhasedScroll`), to a Host whose HELLO carries Glass Act's
    /// `WireCaps.scrollPhases` (`DarkoCore.DarkoInputKind.phasedScroll`).
    public static let phasedScroll: UInt8 = 8
}

/// Belt and braces at the start of every session: before anything else, a key up for each modifier (⌃ ⌥ ⇧ ⌘ fn),
/// flags 0. If a crash or a killed app left one down on a Mac whose Host did not let it go, the new session lifts it.
/// A stray key up is harmless on the Mac. Mouse buttons are not sent: an up needs a point, and the Host's own release
/// covers them.
public enum ConnectRelease {
    @MainActor
    public static func send(to sink: any InputSink) {
        for m in MacModifier.order {
            guard let code = m.keyCode else { continue }
            sink.sendInput(kind: InputKind.keyUp, x: Int(code), y: 0, a: 0, b: 0)
        }
    }
}

/// The session screen's one door to the Mac. Open only while the picture is live: while a session is being
/// rejoined (or the app is locked or away), taps, keys and trackpad go nowhere (nothing is queued for later), so the
/// Mac never receives input the user made against an old picture.
@MainActor
public final class InputGate: InputSink {
    public private(set) weak var target: (any InputSink)?
    public var isOpen: Bool { target != nil }
    /// Each input that went nowhere because the gate was shut, for the session log (`in_drop_gate_closed`).
    public var onDropped: ((_ kind: UInt8, _ b: Int) -> Void)?
    public var onAccepted: ((_ kind: UInt8) -> Void)?

    public init() {}

    public func open(to sink: any InputSink) { target = sink }
    public func close() { target = nil }

    @discardableResult
    public func sendInputIfAccepted(kind: UInt8, x: Int, y: Int, a: Int, b: Int) -> Bool {
        guard let target else {
            onDropped?(kind, b)
            return false
        }
        guard target.sendInputIfAccepted(kind: kind, x: x, y: y, a: a, b: b) else { return false }
        onAccepted?(kind)
        return true
    }
}
