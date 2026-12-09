// Adapted from Duo Desktop app/DuoDesktop/Input.swift at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes: no GlassActSession import (the app adds `extension ViewerController: InputSink {}`);
// main-actor isolation made explicit for Swift 6; modifiers come from `DarkoCore.MacModifier`.
import DarkoCore

/// Where input goes: Glass Act's `ViewerController.sendInput` (§3.5 INPUT, 0x0E), or a recorder in tests.
/// Kinds: 1 move, 2 button down, 3 button up (a = click count, b = button: 0 left, 1 right), 7 scroll in points
/// (a = horizontal, b = vertical), 8 scroll in points with its gesture's phases (`PhasedScroll`), 5 key down, 6 key up
/// (x = key code, a = CGEventFlags).
@MainActor
public protocol InputSink: AnyObject {
    func sendInput(kind: UInt8, x: Int, y: Int, a: Int, b: Int)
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

/// One INPUT message, for tests and the log.
public struct InputEvent: Equatable, Sendable, CustomStringConvertible {
    public var kind: UInt8, x: Int, y: Int, a: Int, b: Int
    public init(kind: UInt8, x: Int, y: Int, a: Int, b: Int) {
        self.kind = kind
        self.x = x
        self.y = y
        self.a = a
        self.b = b
    }
    public var description: String { "k\(kind)(\(x),\(y),\(a),\(b))" }
}

/// Holds a sink weakly, so a view's engines never keep a finished session alive.
@MainActor
public final class InputRelay: InputSink {
    public weak var target: (any InputSink)?
    public init(target: (any InputSink)? = nil) { self.target = target }
    public func sendInput(kind: UInt8, x: Int, y: Int, a: Int, b: Int) {
        target?.sendInput(kind: kind, x: x, y: y, a: a, b: b)
    }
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
    /// Every input that reaches the Mac, by kind (the session's keyboard rules watch clicks, moves and keys).
    public var onSent: ((UInt8) -> Void)?
    /// Inputs that went nowhere because the gate was shut (darko-display Wave 11: the session log's
    /// `in_drop_gate_closed`), and each as it happens (`kind`, `b`), for the log's immediate line.
    public private(set) var droppedWhileClosed = 0
    public var onDropped: ((_ kind: UInt8, _ b: Int) -> Void)?

    public init() {}

    public func open(to sink: any InputSink) { target = sink }
    public func close() { target = nil }

    public func sendInput(kind: UInt8, x: Int, y: Int, a: Int, b: Int) {
        guard let target else {
            droppedWhileClosed += 1
            onDropped?(kind, b)
            return
        }
        target.sendInput(kind: kind, x: x, y: y, a: a, b: b)
        onSent?(kind)
    }
}
