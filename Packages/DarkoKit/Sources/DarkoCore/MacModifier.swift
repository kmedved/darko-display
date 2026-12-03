// The Mac's modifier keys, without GlassActSession. Raw values, key codes and CGEventFlags bits match Glass Act's
// `KeyMap.Modifier` exactly, so the app bridges with `KeyMap.Modifier(rawValue: m.rawValue)`.

/// A set of Mac modifier keys.
public struct MacModifier: OptionSet, Sendable, Hashable, Codable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let shift = MacModifier(rawValue: 1 << 0)
    public static let control = MacModifier(rawValue: 1 << 1)
    public static let option = MacModifier(rawValue: 1 << 2)
    public static let command = MacModifier(rawValue: 1 << 3)
    public static let function = MacModifier(rawValue: 1 << 4)

    /// CGEventFlags bits (INPUT key events carry them in `a`).
    public var eventFlags: UInt32 {
        var f: UInt32 = 0
        if contains(.shift) { f |= MacKeyFlags.shift }
        if contains(.control) { f |= MacKeyFlags.control }
        if contains(.option) { f |= MacKeyFlags.option }
        if contains(.command) { f |= MacKeyFlags.command }
        if contains(.function) { f |= MacKeyFlags.function }
        return f
    }

    /// The modifier's own key (ANSI virtual key code), for a single modifier; nil for a set or none.
    public var keyCode: UInt16? {
        switch self {
        case .command: 55
        case .shift: 56
        case .option: 58
        case .control: 59
        case .function: 63
        default: nil
        }
    }

    /// Press order: the one physical keyboards produce.
    public static let order: [MacModifier] = [.control, .option, .shift, .command, .function]

    /// The glyph shown on a latch button.
    public var symbol: String? {
        switch self {
        case .command: "⌘"
        case .shift: "⇧"
        case .option: "⌥"
        case .control: "⌃"
        case .function: "fn"
        default: nil
        }
    }
}

/// CGEventFlags bits used on the wire.
public enum MacKeyFlags {
    public static let shift: UInt32 = 0x0002_0000
    public static let control: UInt32 = 0x0004_0000
    public static let option: UInt32 = 0x0008_0000
    public static let command: UInt32 = 0x0010_0000
    public static let numericPad: UInt32 = 1 << 21
    public static let function: UInt32 = 1 << 23
    /// What a Mac keyboard's own arrow events carry.
    public static let arrow: UInt32 = function | numericPad
}
