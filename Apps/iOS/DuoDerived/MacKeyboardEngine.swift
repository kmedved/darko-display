// Adapted from Duo Desktop app/DuoDesktop/MacKeyboard.swift at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes: modifiers are `DarkoCore.MacModifier` and input goes to a `DuoDerived.InputSink`; the engine
// owns key repeat, latches can lock, and the software keyboard's typing comes through it too, so the latches apply to
// it.
import DarkoCore
import DuoDerived
import Foundation
import Observation

/// One Mac key the app can press: a physical US ANSI key (Carbon `kVK_*` code), never a character.
struct MacKey: Identifiable, Equatable, Sendable {
    enum Role: Equatable, Sendable {
        case key
        /// A latching modifier (⌘ ⌥ ⌃ ⇧).
        case modifier(MacModifier)
        /// "…": swaps the band to its second page and back.
        case functionBlock
    }

    let id: String
    let label: String
    let code: UInt16
    /// Flags the key carries itself, as a Mac keyboard's own events have them: fn and numeric pad for arrows, fn for
    /// the navigation block and the F-keys (`HIDKeyMap` does the same).
    let ownFlags: UInt32
    let role: Role
    /// Held down, it repeats (key downs only, as macOS's own repeat).
    let repeats: Bool

    init(_ label: String, _ code: UInt16, id: String? = nil, flags: UInt32 = 0, role: Role = .key,
         repeats: Bool = false) {
        self.id = id ?? label
        self.label = label
        self.code = code
        ownFlags = flags
        self.role = role
        self.repeats = repeats
    }

    static func == (l: MacKey, r: MacKey) -> Bool { l.id == r.id }

    /// A modifier's own key (⌘ 55, ⇧ 56, ⌥ 58, ⌃ 59), as a latch.
    static func modifier(_ m: MacModifier, id: String) -> MacKey {
        MacKey(m.symbol ?? id, m.keyCode ?? 0, id: id, role: .modifier(m))
    }
}

/// The US ANSI keys the app sends, by name.
enum MacKeyboardLayout {
    static let commandKey = MacKey.modifier(.command, id: "command")
    static let optionKey = MacKey.modifier(.option, id: "option")
    static let controlKey = MacKey.modifier(.control, id: "control")
    static let shiftKey = MacKey.modifier(.shift, id: "shift")

    static let escape = MacKey("esc", 53, id: "escape")
    static let tab = MacKey("⇥", 48, id: "tab")
    static let left = MacKey("←", 123, id: "left", flags: MacKeyFlags.arrow, repeats: true)
    static let right = MacKey("→", 124, id: "right", flags: MacKeyFlags.arrow, repeats: true)
    static let down = MacKey("↓", 125, id: "down", flags: MacKeyFlags.arrow, repeats: true)
    static let up = MacKey("↑", 126, id: "up", flags: MacKeyFlags.arrow, repeats: true)

    /// The navigation block, with fn as a Mac keyboard's own events have it.
    static let forwardDelete = MacKey("⌦", 117, id: "forwarddelete", flags: MacKeyFlags.function, repeats: true)
    static let home = MacKey("↖", 115, id: "home", flags: MacKeyFlags.function)
    static let end = MacKey("↘", 119, id: "end", flags: MacKeyFlags.function)
    static let pageUp = MacKey("pg↑", 116, id: "pageup", flags: MacKeyFlags.function)
    static let pageDown = MacKey("pg↓", 121, id: "pagedown", flags: MacKeyFlags.function)

    /// Volume keys: the codes Glass Act's own `HIDKeyMap` sends for a hardware keyboard's (kVK_VolumeUp 72,
    /// kVK_VolumeDown 73, kVK_Mute 74).
    static let volumeDown = MacKey("vol−", 73, id: "volumedown", repeats: true)
    static let volumeUp = MacKey("vol+", 72, id: "volumeup", repeats: true)
    static let mute = MacKey("mute", 74, id: "mute")

    static let functionKeys: [MacKey] =
        zip((1...12).map { "F\($0)" }, [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111] as [UInt16])
            .map { MacKey($0, $1, flags: MacKeyFlags.function) }

    /// "…" on the band's first page; the lit way back on the second.
    static let moreKey = MacKey("…", 0, id: "fblock", role: .functionBlock)
}

/// The modifier band's keys (`ModifierBand`): ONE table per page, by key id. Moving a key is a change here only.
enum SpecialKeysLayout {
    /// The band: the latches, as a Mac keyboard's left side reads from the space bar out, then esc ⇥ ← ↑ ↓ → "…".
    static let table: [String] = [
        "command", "option", "control", "shift", "escape", "tab", "left", "up", "down", "right", "fblock",
    ]

    /// "…": F1–F12, volume, the navigation block, and "…" lit in the same last place as the way back. The latches stay
    /// on the first page; a latch set there applies to these keys too (⌘ then F-key).
    static let moreTable: [String] = (1...12).map { "F\($0)" } + [
        "volumedown", "volumeup", "mute", "home", "pageup", "pagedown", "end", "forwarddelete", "fblock",
    ]

    private static let keysByID: [String: MacKey] = Dictionary(uniqueKeysWithValues: ([
        MacKeyboardLayout.commandKey, MacKeyboardLayout.optionKey, MacKeyboardLayout.controlKey,
        MacKeyboardLayout.shiftKey, MacKeyboardLayout.escape, MacKeyboardLayout.tab, MacKeyboardLayout.left,
        MacKeyboardLayout.right, MacKeyboardLayout.up, MacKeyboardLayout.down, MacKeyboardLayout.forwardDelete,
        MacKeyboardLayout.home, MacKeyboardLayout.end, MacKeyboardLayout.pageUp, MacKeyboardLayout.pageDown,
        MacKeyboardLayout.volumeDown, MacKeyboardLayout.volumeUp, MacKeyboardLayout.mute, MacKeyboardLayout.moreKey,
    ] + MacKeyboardLayout.functionKeys).map { ($0.id, $0) })

    /// The page's keys, in order. `more`: the "…" page is showing.
    static func cells(more: Bool) -> [MacKey] {
        (more ? moreTable : table).map { id in
            guard let key = keysByID[id] else { preconditionFailure("SpecialKeysLayout: no key \(id)") }
            return key
        }
    }
}

/// The keyboard's behaviour, apart from any view: latching modifiers, held keys, repeat, and the INPUT messages they
/// make (kinds 5 / 6: x = key code, a = CGEventFlags).
@MainActor @Observable
final class MacKeyboardEngine: TouchShortcutSink {
    /// A modifier's state. Tap: off → once (held for the next key or click, then let go). Tap again within
    /// `lockInterval`: once → locked (held for every key and click until tapped again). Tap later: once → off.
    /// Tap a locked one: off.
    enum Latch: Equatable, Sendable { case off, once, locked }

    /// Hold a repeating key this long before it repeats, then repeat this often (key downs only, as macOS).
    static let repeatDelay: TimeInterval = 0.5
    static let repeatInterval: TimeInterval = 0.05
    /// Two taps of one modifier this close together lock it (the system keyboard's caps-lock double tap).
    static let lockInterval: TimeInterval = 0.35

    let sink: any InputSink
    private(set) var latches: [MacModifier: Latch] = [:]
    /// The band shows its "…" page (F-keys, volume, navigation) instead of the first.
    var showsMorePage = false

    /// Keys down now (key id → code and the flags sent with its down).
    @ObservationIgnored private(set) var held: [String: (code: UInt16, flags: UInt32)] = [:]
    /// Modifier keys pressed for latches during the current key or click.
    @ObservationIgnored private var modifiersDown: [MacModifier] = []
    @ObservationIgnored private var lastModifierTap: (modifier: MacModifier, time: TimeInterval)?
    @ObservationIgnored private var repeaters: [String: Task<Void, Never>] = [:]
    private let now: () -> TimeInterval

    /// `now`: the clock modifier taps are timed by (tests inject one).
    init(sink: any InputSink, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.sink = sink
        self.now = now
    }

    func latch(of m: MacModifier) -> Latch { latches[m] ?? .off }

    /// Every modifier latched once or locked.
    var activeModifiers: MacModifier {
        var m: MacModifier = []
        for (mod, latch) in latches where latch != .off { m.insert(mod) }
        return m
    }

    // MARK: Modifiers

    /// Tap a modifier (the same rule for ⌘ ⌥ ⌃ ⇧; any number can be latched together; see `Latch`).
    func tapModifier(_ m: MacModifier) {
        let t = now()
        let quick = lastModifierTap.map { $0.modifier == m && t - $0.time <= Self.lockInterval } ?? false
        switch latch(of: m) {
        case .off:
            latches[m] = .once
            lastModifierTap = (m, t)
        case .once:
            latches[m] = quick ? .locked : .off
            lastModifierTap = nil
        case .locked:
            latches[m] = .off
            lastModifierTap = nil
        }
    }

    /// Presses the latched modifiers' own keys (so Mac apps that watch modifier keys see them), in a physical
    /// keyboard's order. Returns their flags.
    @discardableResult
    private func pressLatchedModifiers() -> UInt32 {
        let mods = activeModifiers
        var flags: UInt32 = 0
        for m in MacModifier.order where mods.contains(m) {
            guard let code = m.keyCode else { continue }
            flags |= m.eventFlags
            send(InputKind.keyDown, code: code, flags: flags)
            modifiersDown.append(m)
        }
        return flags
    }

    /// Lifts the modifier keys pressed for this key or click, and lets the once latches go (locked ones stay).
    private func releaseLatchedModifiers() {
        var flags: UInt32 = 0
        for m in modifiersDown { flags |= m.eventFlags }
        for m in modifiersDown.reversed() {
            flags &= ~m.eventFlags
            if let code = m.keyCode { send(InputKind.keyUp, code: code, flags: flags) }
        }
        modifiersDown.removeAll()
        useOnceLatches()
    }

    private func useOnceLatches() {
        for (m, l) in latches where l == .once { latches[m] = .off }
    }

    // MARK: Keys

    /// A key goes down on the Mac (with the latched modifiers pressed first if it is the first key down).
    func keyDown(_ key: MacKey) {
        guard case .key = key.role, held[key.id] == nil else { return }
        let modifierFlags = held.isEmpty ? pressLatchedModifiers() : activeModifiers.eventFlags
        let flags = modifierFlags | key.ownFlags
        held[key.id] = (key.code, flags)
        send(InputKind.keyDown, code: key.code, flags: flags)
    }

    /// A key from the software keyboard's typing (`CanvasView.onSoftwareKey`), with the band's latches as a band key:
    /// ⌘ latched, then "c" typed, sends ⌘C. `flags`: the typing's own (⇧ for a capital, fn for an arrow).
    func softwareKey(code: UInt16, down: Bool, flags: UInt32) {
        let id = "software.\(code)"
        if down {
            if let h = held[id] {
                // Down again while down: the typing's own repeat.
                send(InputKind.keyDown, code: h.code, flags: h.flags)
                return
            }
            let modifierFlags = held.isEmpty ? pressLatchedModifiers() : activeModifiers.eventFlags
            let sent = modifierFlags | flags
            held[id] = (code, sent)
            send(InputKind.keyDown, code: code, flags: sent)
        } else {
            guard let h = held.removeValue(forKey: id) else {
                send(InputKind.keyUp, code: code, flags: flags)
                return
            }
            send(InputKind.keyUp, code: h.code, flags: h.flags)
            if held.isEmpty { releaseLatchedModifiers() }
        }
    }

    /// One repeat of a held key: another key down, as macOS's own repeat.
    func keyRepeat(_ key: MacKey) {
        guard key.repeats, let h = held[key.id] else { return }
        send(InputKind.keyDown, code: h.code, flags: h.flags)
    }

    func keyUp(_ key: MacKey) {
        stopRepeat(key.id)
        guard let h = held.removeValue(forKey: key.id) else { return }
        send(InputKind.keyUp, code: h.code, flags: h.flags)
        if held.isEmpty { releaseLatchedModifiers() }
    }

    /// The finger went down on a key: the key goes down now, and a repeating key repeats after `repeatDelay` until
    /// `endKey`.
    func beginKey(_ key: MacKey) {
        keyDown(key)
        guard key.repeats, held[key.id] != nil, repeaters[key.id] == nil else { return }
        repeaters[key.id] = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(Self.repeatDelay))
                while true {
                    self?.keyRepeat(key)
                    try await Task.sleep(for: .seconds(Self.repeatInterval))
                }
            } catch {
                // Cancelled: the key came up.
            }
        }
    }

    /// The finger came up (or slid away, or the view went): the repeat stops and the key goes up.
    func endKey(_ key: MacKey) { keyUp(key) }

    /// A key tapped from VoiceOver or a test: down and straight up.
    func tap(_ key: MacKey) {
        keyDown(key)
        keyUp(key)
    }

    private func stopRepeat(_ id: String) {
        repeaters.removeValue(forKey: id)?.cancel()
    }

    // MARK: Shortcuts

    /// `TouchShortcutSink`: one press of a three-finger swipe's shortcut: its modifiers down in keyboard order, the key
    /// down and up, the modifiers up. Latched modifiers are added and once latches are used up, as by a key.
    func sendShortcut(_ shortcut: TouchShortcut) {
        guard held.isEmpty else { return }
        let all = shortcut.modifiers.union(activeModifiers)
        var flags: UInt32 = 0
        var pressed: [MacModifier] = []
        for m in MacModifier.order where all.contains(m) {
            guard let code = m.keyCode else { continue }
            flags |= m.eventFlags
            send(InputKind.keyDown, code: code, flags: flags)
            pressed.append(m)
        }
        send(InputKind.keyDown, code: shortcut.code, flags: flags | shortcut.keyFlags)
        send(InputKind.keyUp, code: shortcut.code, flags: flags | shortcut.keyFlags)
        for m in pressed.reversed() {
            flags &= ~m.eventFlags
            if let code = m.keyCode { send(InputKind.keyUp, code: code, flags: flags) }
        }
        useOnceLatches()
    }

    // MARK: Clicks

    /// A trackpad click with the latched modifiers held around it (⌘-click, ⌃-click).
    func withModifiers(_ body: () -> Void) {
        guard modifiersDown.isEmpty else { return body() }
        pressLatchedModifiers()
        body()
        releaseLatchedModifiers()
    }

    /// Holds the latched modifiers down for the duration of a button press or drag, returning a closure that releases
    /// them once the button lifts (`TrackpadEngine.modifierHold`).
    func holdModifiers() -> () -> Void {
        guard modifiersDown.isEmpty else { return {} }
        pressLatchedModifiers()
        guard !modifiersDown.isEmpty else { return {} }
        return { [weak self] in self?.releaseLatchedModifiers() }
    }

    /// Makes the trackpad's (and touch's) clicks and drags carry this keyboard's latches. The engines hold this
    /// keyboard weakly, so neither keeps the other alive.
    func attach(to pad: TrackpadEngine) {
        pad.modifierWrap = { [weak self] body in
            if let self { self.withModifiers(body) } else { body() }
        }
        pad.modifierHold = { [weak self] in
            self?.holdModifiers() ?? {}
        }
    }

    func attach(to touch: DirectTouchEngine) {
        touch.modifierWrap = { [weak self] body in
            if let self { self.withModifiers(body) } else { body() }
        }
        touch.keys = self
    }

    // MARK: Letting go

    /// Lifts everything: the view is going away, the layout changed, the app is leaving the foreground, or the session
    /// ended. Locked latches are let go too, so nothing stays held on a Mac the user can no longer see.
    func releaseAll() {
        for (_, task) in repeaters { task.cancel() }
        repeaters.removeAll()
        for (_, h) in held { send(InputKind.keyUp, code: h.code, flags: 0) }
        held.removeAll()
        releaseLatchedModifiers()
        if latches.values.contains(where: { $0 != .off }) { latches.removeAll() }
        lastModifierTap = nil
    }

    private func send(_ kind: UInt8, code: UInt16, flags: UInt32) {
        sink.sendInput(kind: kind, x: Int(code), y: 0, a: Int(Int32(bitPattern: flags)), b: 0)
    }
}
