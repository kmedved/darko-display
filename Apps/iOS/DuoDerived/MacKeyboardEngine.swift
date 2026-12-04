// Adapted from Duo Desktop app/DuoDesktop/MacKeyboard.swift at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes: modifiers are `DarkoCore.MacModifier` (bridged to Glass Act's `KeyMap.Modifier` by raw value)
// and flags `DarkoCore.MacKeyFlags`; input goes to a `DuoDerived.InputSink`; the engine is `@MainActor @Observable`
// (Duo's `KeyboardState` wrapper and `onChange` callback are gone) and owns key repeat (a main-actor task instead of
// view timers); latches gain `.locked` (a second tap within `lockInterval`, as the system keyboard's caps lock);
// `SpecialKeysLayout` is the band's one row (⌘ ⌥ ⌃ ⇧ esc ⇥ ← ↑ ↓ → …) and its "…" page (F1–F12, volume, navigation)
// instead of Duo's 6 × 4 grid; the US letter layers, 16:10 tables, Remote Desktop / Windows targets and Ctrl Alt Del
// are not ported. Three-finger touch shortcuts arrive through `DuoDerived.TouchShortcutSink`. Carbon Tier 3: the
// software keyboard's typing comes through here too (`softwareKey`), so the band's latches apply to it.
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
    static let returnKey = MacKey("⏎", 36, id: "return")
    static let delete = MacKey("⌫", 51, id: "delete", repeats: true)
    static let space = MacKey("space", 49, id: "space", repeats: true)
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

/// A one-press Mac shortcut (the regular iPhone deck's "…" page, `PhoneDeckLayout.moreTable`).
struct MacShortcut: Identifiable, Equatable, Sendable {
    let id: String
    /// The name: the accessibility label, and the key's face when `symbol` is nil.
    let title: String
    /// The key's SF Symbol; nil where a symbol would be ambiguous (the key shows `face`).
    let symbol: String?
    let code: UInt16
    let modifiers: MacModifier
    /// The key's own event flags (an arrow carries fn and numeric pad, as `MacKey.ownFlags`).
    var keyFlags: UInt32 = 0

    /// The short word shown when there is no symbol.
    var face: String { title == "Select All" ? "All" : title }

    static let copy = MacShortcut(id: "copy", title: "Copy", symbol: "doc.on.doc", code: 8, modifiers: .command)
    static let paste = MacShortcut(id: "paste", title: "Paste", symbol: "clipboard", code: 9, modifiers: .command)
    static let cut = MacShortcut(id: "cut", title: "Cut", symbol: "scissors", code: 7, modifiers: .command)
    static let undo = MacShortcut(id: "undo", title: "Undo", symbol: "arrow.uturn.backward", code: 6,
                                  modifiers: .command)
    static let redo = MacShortcut(id: "redo", title: "Redo", symbol: "arrow.uturn.forward", code: 6,
                                  modifiers: [.shift, .command])
    static let selectAll = MacShortcut(id: "selectall", title: "Select All", symbol: nil, code: 0, modifiers: .command)
    static let save = MacShortcut(id: "save", title: "Save", symbol: "square.and.arrow.down", code: 1,
                                  modifiers: .command)
    static let find = MacShortcut(id: "find", title: "Find", symbol: nil, code: 3, modifiers: .command)
    /// Opens the Mac's app switcher and keeps it open (`MacKeyboardEngine.tapAppSwitcher`).
    static let switchApp = MacShortcut(id: "switchapp", title: "Apps", symbol: nil, code: 48, modifiers: .command)
    static let spotlight = MacShortcut(id: "spotlight", title: "Spotlight", symbol: "magnifyingglass", code: 49,
                                       modifiers: .command)
    static let closeWindow = MacShortcut(id: "close", title: "Close", symbol: "xmark", code: 13, modifiers: .command)
    static let quit = MacShortcut(id: "quit", title: "Quit", symbol: "power", code: 12, modifiers: .command)

    static let all: [MacShortcut] = [copy, paste, cut, undo, redo, selectAll, save, find, switchApp, spotlight,
                                     closeWindow, quit]

    /// A touch gesture's shortcut (`DirectTouchEngine`'s three-finger swipes), sent the same way.
    init(_ touch: TouchShortcut) {
        self.init(id: touch.id, title: touch.title, symbol: nil, code: touch.code, modifiers: touch.modifiers,
                  keyFlags: touch.keyFlags)
    }

    init(id: String, title: String, symbol: String?, code: UInt16, modifiers: MacModifier, keyFlags: UInt32 = 0) {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.code = code
        self.modifiers = modifiers
        self.keyFlags = keyFlags
    }
}

/// The modifier band's keys (`ModifierBand`): ONE table per page, by key id. Moving a key is a change here only.
enum SpecialKeysLayout {
    /// A cell of the band: a key (modifier latch, Mac key or "…") or a one-press shortcut.
    enum Cell: Identifiable, Equatable, Sendable {
        case key(MacKey)
        case shortcut(MacShortcut)

        var id: String {
            switch self {
            case let .key(k): "k-" + k.id
            case let .shortcut(s): "s-" + s.id
            }
        }
    }

    /// The latches in the band's order, as a Mac keyboard's left side reads from the space bar out: ⌘ ⌥ ⌃ ⇧.
    static let modifiers: [MacModifier] = [.command, .option, .control, .shift]

    /// The band: ⌘ ⌥ ⌃ ⇧ esc ⇥ ← ↑ ↓ →, then "…".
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
        MacKeyboardLayout.shiftKey, MacKeyboardLayout.escape, MacKeyboardLayout.tab, MacKeyboardLayout.returnKey,
        MacKeyboardLayout.delete, MacKeyboardLayout.space, MacKeyboardLayout.left, MacKeyboardLayout.right,
        MacKeyboardLayout.up, MacKeyboardLayout.down, MacKeyboardLayout.forwardDelete, MacKeyboardLayout.home,
        MacKeyboardLayout.end, MacKeyboardLayout.pageUp, MacKeyboardLayout.pageDown, MacKeyboardLayout.volumeDown,
        MacKeyboardLayout.volumeUp, MacKeyboardLayout.mute, MacKeyboardLayout.moreKey,
    ] + MacKeyboardLayout.functionKeys).map { ($0.id, $0) })

    /// Any id a table names: these two, and `PhoneDeckLayout.moreTable`'s (whose "back" is the "…" key). nil for an
    /// unknown id.
    static func cell(_ id: String) -> Cell? {
        if id == "back" { return .key(MacKeyboardLayout.moreKey) }
        if let k = keysByID[id] { return .key(k) }
        if let s = MacShortcut.all.first(where: { $0.id == id }) { return .shortcut(s) }
        return nil
    }

    /// The page's cells, in order. `more`: the "…" page is showing.
    static func cells(more: Bool) -> [Cell] {
        (more ? moreTable : table).map { id in
            guard let c = cell(id) else { preconditionFailure("SpecialKeysLayout: no key \(id)") }
            return c
        }
    }
}

/// The keyboard's behaviour, apart from any view: latching modifiers, held keys, repeat, the app switcher, and the
/// INPUT messages they make (kinds 5 / 6: x = key code, a = CGEventFlags).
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
    /// The Apps key has opened the Mac's app switcher: ⌘ is down on the Mac until it is picked or let go.
    private(set) var switcherOpen = false
    /// The band shows its "…" page (F-keys, volume, navigation) instead of the first.
    var showsMorePage = false

    /// Keys down now (key id → code and the flags sent with its down).
    @ObservationIgnored private(set) var held: [String: (code: UInt16, flags: UInt32)] = [:]
    /// Modifier keys pressed for latches during the current key or click.
    @ObservationIgnored private var modifiersDown: [MacModifier] = []
    @ObservationIgnored private var lastModifierTap: (modifier: MacModifier, time: TimeInterval)?
    @ObservationIgnored private var repeaters: [String: Task<Void, Never>] = [:]
    private let now: () -> TimeInterval

    /// The modifier the Apps key holds down for the app switcher.
    let switcherModifier: MacModifier = .command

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

    /// Tap a modifier (the same rule for ⌘ ⌥ ⌃ ⇧; any number can be latched together; see `Latch`). While the app
    /// switcher is open, a tap on ⌘ lets ⌘ go (picks the highlighted app).
    func tapModifier(_ m: MacModifier) {
        if switcherOpen, m == switcherModifier {
            closeAppSwitcher()
            return
        }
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

    /// Flags down on the Mac apart from the latches: ⌘ while the app switcher is open.
    private var baseFlags: UInt32 { switcherOpen ? switcherModifier.eventFlags : 0 }

    /// Presses the latched modifiers' own keys (so Mac apps that watch modifier keys see them), in a physical
    /// keyboard's order. Returns their flags. ⌘, already down for the open switcher, is not pressed again.
    private func pressLatchedModifiers() -> UInt32 {
        let mods = activeModifiers
        var flags: UInt32 = baseFlags
        for m in MacModifier.order where mods.contains(m) {
            if switcherOpen, m == switcherModifier { continue }
            guard let code = m.keyCode else { continue }
            flags |= m.eventFlags
            send(InputKind.keyDown, code: code, flags: flags)
            modifiersDown.append(m)
        }
        return flags
    }

    /// Lifts the modifier keys pressed for this key or click, and lets the once latches go (locked ones stay).
    private func releaseLatchedModifiers() {
        var flags: UInt32 = baseFlags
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

    // MARK: App switcher

    /// The Apps key. Closed: ⌘ down, Tab down and up, ⌘ kept down, so the Mac's app switcher stays on screen. Open:
    /// ⌘ up, which switches to the highlighted app. Latches are let go on opening.
    func tapAppSwitcher() {
        if switcherOpen { closeAppSwitcher(); return }
        guard held.isEmpty, modifiersDown.isEmpty, let cmd = switcherModifier.keyCode else { return }
        let flags = switcherModifier.eventFlags
        send(InputKind.keyDown, code: cmd, flags: flags)
        send(InputKind.keyDown, code: MacKeyboardLayout.tab.code, flags: flags)
        send(InputKind.keyUp, code: MacKeyboardLayout.tab.code, flags: flags)
        switcherOpen = true
        latches.removeAll()
    }

    /// Lets ⌘ go: the Mac switches to the highlighted app (or, after Escape, has already cancelled).
    func closeAppSwitcher() {
        guard switcherOpen, let cmd = switcherModifier.keyCode else { return }
        switcherOpen = false
        send(InputKind.keyUp, code: cmd, flags: 0)
    }

    // MARK: Keys

    /// A key goes down on the Mac (with the latched modifiers pressed first if it is the first key down).
    func keyDown(_ key: MacKey) {
        guard case .key = key.role, held[key.id] == nil else { return }
        // Return while the switcher is open picks the highlighted app: ⌘ up, no Return sent.
        if switcherOpen, held.isEmpty, key.id == MacKeyboardLayout.returnKey.id {
            closeAppSwitcher()
            return
        }
        let modifierFlags = held.isEmpty ? pressLatchedModifiers() : activeModifiers.eventFlags | baseFlags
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
            let modifierFlags = held.isEmpty ? pressLatchedModifiers() : activeModifiers.eventFlags | baseFlags
            let sent = modifierFlags | flags
            held[id] = (code, sent)
            send(InputKind.keyDown, code: code, flags: sent)
        } else {
            guard let h = held.removeValue(forKey: id) else {
                send(InputKind.keyUp, code: code, flags: flags | baseFlags)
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
        // Escape cancels the switcher on the Mac; then ⌘ goes up.
        if key.id == MacKeyboardLayout.escape.id, held.isEmpty { closeAppSwitcher() }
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

    /// How many repeats a key held for `duration` seconds has sent.
    static func repeatCount(heldFor duration: TimeInterval) -> Int {
        guard duration >= repeatDelay else { return 0 }
        return Int(((duration - repeatDelay) / repeatInterval).rounded(.down)) + 1
    }

    // MARK: Shortcuts

    /// One press of a whole shortcut: its modifiers down in keyboard order, the key down and up, the modifiers up.
    /// Latched modifiers are added (⌥ latched + Copy sends ⌥⌘C) and once latches are used up, as by a key. The Apps
    /// key opens and picks in the app switcher instead. While the switcher is open the other shortcuts send nothing:
    /// Quit (⌘Q) would quit the highlighted app.
    func sendShortcut(_ shortcut: MacShortcut) {
        if shortcut.id == MacShortcut.switchApp.id { tapAppSwitcher(); return }
        guard held.isEmpty, !switcherOpen else { return }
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

    /// `TouchShortcutSink`: a three-finger swipe's Mission Control / App Exposé / Spaces shortcut.
    func sendShortcut(_ shortcut: TouchShortcut) { sendShortcut(MacShortcut(shortcut)) }

    // MARK: Clicks

    /// A trackpad click with the latched modifiers held around it (⌘-click, ⌃-click). While the app switcher is open,
    /// the click (on an app's icon) picks: the click is sent, then ⌘ goes up.
    func withModifiers(_ body: () -> Void) {
        let alreadyDown = !modifiersDown.isEmpty
        if !alreadyDown { _ = pressLatchedModifiers() }
        body()
        if !alreadyDown {
            releaseLatchedModifiers()
            closeAppSwitcher()
        }
    }

    /// Holds the latched modifiers down for the duration of a button press or drag, returning a closure that releases
    /// them once the button lifts (`TrackpadEngine.modifierHold`).
    func holdModifiers() -> () -> Void {
        let alreadyDown = !modifiersDown.isEmpty
        if !alreadyDown { _ = pressLatchedModifiers() }
        let didPress = !alreadyDown && !modifiersDown.isEmpty
        return { [weak self] in
            guard let self, !alreadyDown else { return }
            if didPress { self.releaseLatchedModifiers() }
            self.closeAppSwitcher()
        }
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
        closeAppSwitcher()
        if latches.values.contains(where: { $0 != .off }) { latches.removeAll() }
        lastModifierTap = nil
    }

    private func send(_ kind: UInt8, code: UInt16, flags: UInt32) {
        sink.sendInput(kind: kind, x: Int(code), y: 0, a: Int(Int32(bitPattern: flags)), b: 0)
    }
}
