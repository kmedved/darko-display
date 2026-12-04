// Adapted from Duo Desktop app/DuoDesktop/KeyboardView.swift at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes: the band is one wrapping strip (⌘ ⌥ ⌃ ⇧ esc ⇥ ← ↑ ↓ → … and a "…" page of F-keys, volume
// and navigation; `SpecialKeysLayout`) laid out by `BandGrid` with every key at least 44 × 44 pt, instead of Duo's
// 8 × 4 upright grid and `NormalPhoneBand`; keys drive the `@MainActor @Observable` `MacKeyboardEngine` directly
// (no `KeyboardState` wrapper, no view timers); a locked latch shows a bar under its glyph; `KeyLook` / `KeyFace`
// keep Duo's flat system-keyboard look; the Paste control, Ctrl Alt Del, Windows faces, glass/clear horizontal-view
// looks and the Keys sheet's descriptions are not ported. Accessibility identifier `darko.band`. Carbon Tier 3: a key's
// touch is `@GestureState`, so a touch the system cancels (a notification, Control Center, the app going inactive)
// lets the key go on the Mac: `onEnded` never comes for a cancelled gesture.
import DarkoCore
import SwiftUI
import UIKit

/// The keys' look, one recipe everywhere: the iOS 27 system keyboard's flat keys (Duo's sampled values). Flat filled
/// rounded rectangles on the keyboard's panel colour; a held modifier (or "…" on) is the accent fill with a white
/// glyph.
enum KeyLook {
    static let cornerRadius: CGFloat = 12
    /// A glyph (⌘ ⇧ ← …) and an SF Symbol; a short word (esc, F12, vol+) a little smaller.
    static let glyphSize: CGFloat = 18
    static let wordSize: CGFloat = 14
    /// Every key and button: Apple's least touch target (HIG Layout).
    static let minTouch: CGFloat = 44
    /// Between keys, both ways.
    static let gap: CGFloat = 6

    static var shape: RoundedRectangle { RoundedRectangle(cornerRadius: cornerRadius, style: .continuous) }

    private static func gray(_ v: Int) -> UIColor {
        UIColor(red: CGFloat(v) / 255, green: CGFloat(v) / 255, blue: CGFloat(v) / 255, alpha: 1)
    }

    private static func rgb(_ r: Int, _ g: Int, _ b: Int) -> UIColor {
        UIColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
    }

    private static func dynamic(light: UIColor, dark: UIColor) -> UIColor {
        UIColor { $0.userInterfaceStyle == .dark ? dark : light }
    }

    /// light #FFFFFF, dark #444444.
    static let uiKeyFill = dynamic(light: gray(255), dark: gray(0x44))
    /// light #B8BBC3, dark #6B6B6B.
    static let uiPressedFill = dynamic(light: rgb(0xB8, 0xBB, 0xC3), dark: gray(0x6B))
    /// light #E2E3E8, dark #202020.
    static let uiPanel = dynamic(light: rgb(0xE2, 0xE3, 0xE8), dark: gray(0x20))

    static var keyFill: Color { Color(uiColor: uiKeyFill) }
    static var pressedFill: Color { Color(uiColor: uiPressedFill) }
    static var panel: Color { Color(uiColor: uiPanel) }
}

/// What a key shows: ONE thing — a glyph or short word, or an SF Symbol.
enum KeyFaceContent: Equatable, Sendable {
    case text(String)
    case symbol(String)

    /// A label with letters in it is a word (esc, F12); arrows and ⌘ ⇧ are glyphs.
    var isWord: Bool {
        if case let .text(t) = self { return t.contains { $0.isLetter } }
        return false
    }
}

/// The one key component: shape, corner, fill, label style. Every key and click button draws through it.
struct KeyFace: View {
    let content: KeyFaceContent
    /// A latched modifier, or "…" on: the accent fill, white glyph.
    var lit = false
    /// A locked modifier: lit, with a bar under the glyph (as the system keyboard's caps lock).
    var locked = false
    /// The finger is on it.
    var pressed = false
    /// Off for now (the other shortcuts while the app switcher is open): the glyph is faded.
    var dimmed = false

    var body: some View {
        glyph
            .foregroundStyle(lit ? Color.white : Color.primary)
            .opacity(dimmed ? 0.3 : 1)
            .overlay(alignment: .bottom) {
                if locked {
                    Capsule().fill(Color.white).frame(width: 14, height: 2.5).offset(y: 9)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(KeyLook.shape.fill(lit ? Color.accentColor : pressed ? KeyLook.pressedFill : KeyLook.keyFill))
            .contentShape(KeyLook.shape)
    }

    @ViewBuilder private var glyph: some View {
        switch content {
        case let .text(t):
            Text(t)
                .font(.system(size: content.isWord ? KeyLook.wordSize : KeyLook.glyphSize, weight: .regular))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .padding(.horizontal, 3)
        case let .symbol(name):
            Image(systemName: name).font(.system(size: KeyLook.glyphSize - 2, weight: .regular))
        }
    }
}

/// A key drawn by `KeyFace` that shows its press, for one-press keys (Buttons).
struct KeyButtonStyle: ButtonStyle {
    let content: KeyFaceContent
    var lit = false
    var dimmed = false

    func makeBody(configuration: Configuration) -> some View {
        KeyFace(content: content, lit: lit, pressed: configuration.isPressed && !dimmed, dimmed: dimmed)
    }
}

/// Equal keys in as many columns as fit at `minKeyWidth` or wider, wrapping to more rows, each row `keyHeight`
/// tall. Its height follows from the width it is offered, so a parent can stack it under anything.
struct BandGrid: Layout {
    var minKeyWidth: CGFloat = KeyLook.minTouch
    var keyHeight: CGFloat = KeyLook.minTouch
    var gap: CGFloat = KeyLook.gap

    /// Columns for `count` keys in `width` points: as many as fit, at least one, at most `count`.
    static func columns(count: Int, width: CGFloat, minKeyWidth: CGFloat = KeyLook.minTouch,
                        gap: CGFloat = KeyLook.gap) -> Int {
        guard count > 0 else { return 1 }
        guard width.isFinite, width > 0 else { return count }
        return max(1, min(count, Int(((width + gap) / (minKeyWidth + gap)).rounded(.down))))
    }

    /// The band's height for `count` keys in `width` points.
    static func height(count: Int, width: CGFloat, keyHeight: CGFloat = KeyLook.minTouch,
                       minKeyWidth: CGFloat = KeyLook.minTouch, gap: CGFloat = KeyLook.gap) -> CGFloat {
        let cols = columns(count: count, width: width, minKeyWidth: minKeyWidth, gap: gap)
        let rows = max(1, (count + cols - 1) / cols)
        return CGFloat(rows) * keyHeight + CGFloat(rows - 1) * gap
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let n = subviews.count
        let ideal = CGFloat(n) * minKeyWidth + CGFloat(max(0, n - 1)) * gap
        let width = proposal.width.map { $0.isFinite ? $0 : ideal } ?? ideal
        return CGSize(width: width, height: Self.height(count: n, width: width, keyHeight: keyHeight,
                                                         minKeyWidth: minKeyWidth, gap: gap))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let cols = Self.columns(count: subviews.count, width: bounds.width, minKeyWidth: minKeyWidth, gap: gap)
        let keyWidth = max(minKeyWidth, ((bounds.width - CGFloat(cols - 1) * gap) / CGFloat(cols)).rounded(.down))
        for (i, view) in subviews.enumerated() {
            let row = i / cols, col = i % cols
            let origin = CGPoint(x: bounds.minX + CGFloat(col) * (keyWidth + gap),
                                 y: bounds.minY + CGFloat(row) * (keyHeight + gap))
            view.place(at: origin, anchor: .topLeading, proposal: ProposedViewSize(width: keyWidth, height: keyHeight))
        }
    }
}

/// The modifier and special-key strip: ⌘ ⌥ ⌃ ⇧ esc ⇥ ← ↑ ↓ → and "…", which swaps in a second page of F1–F12,
/// volume and the navigation keys (`SpecialKeysLayout`). Modifiers latch (`MacKeyboardEngine.Latch`): a tap holds
/// one for the next key or click, a quick second tap locks it, a tap on a locked one lets it go. Every key is at least
/// 44 × 44 pt; keys wrap to more rows when the width is short.
struct ModifierBand: View {
    let keyboard: MacKeyboardEngine
    /// Each row's height (at least 44 pt).
    var keyHeight: CGFloat = KeyLook.minTouch

    var body: some View {
        BandGrid(keyHeight: max(KeyLook.minTouch, keyHeight)) {
            ForEach(SpecialKeysLayout.cells(more: keyboard.showsMorePage)) { cell in
                BandKeyCell(keyboard: keyboard, cell: cell)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(keyboard.showsMorePage ? "Mac keys, more" : "Mac keys")
        .accessibilityIdentifier("darko.band")
        // A page swap or the band going away never leaves a key down on the Mac.
        .onDisappear { keyboard.releaseAll() }
    }

    /// The band's height for `width` points on `more`'s page, for a parent that lays it out by hand.
    static func height(width: CGFloat, more: Bool = false, keyHeight: CGFloat = KeyLook.minTouch) -> CGFloat {
        BandGrid.height(count: SpecialKeysLayout.cells(more: more).count, width: width,
                        keyHeight: max(KeyLook.minTouch, keyHeight))
    }
}

/// One cell of the band.
struct BandKeyCell: View {
    let keyboard: MacKeyboardEngine
    let cell: SpecialKeysLayout.Cell

    var body: some View {
        switch cell {
        case let .key(key):
            switch key.role {
            case let .modifier(m): LatchKey(keyboard: keyboard, key: key, modifier: m)
            case .functionBlock: MoreKey(keyboard: keyboard, key: key)
            case .key: HoldKey(keyboard: keyboard, key: key)
            }
        case let .shortcut(s):
            ShortcutKey(keyboard: keyboard, shortcut: s)
        }
    }

    /// The Mac glyph as text, or the SF Symbol that draws it where the system font draws it small (⇥) or there is
    /// no glyph character ("…", volume).
    static func face(_ key: MacKey) -> KeyFaceContent {
        switch key.id {
        case "fblock": .symbol("ellipsis")
        case "tab": .symbol("arrow.right.to.line")
        case "volumedown": .symbol("speaker.wave.1.fill")
        case "volumeup": .symbol("speaker.wave.3.fill")
        case "mute": .symbol("speaker.slash.fill")
        default: .text(key.label)
        }
    }

    /// Spoken names for the glyph keys.
    static func accessibilityName(_ key: MacKey, more: Bool) -> String {
        switch key.id {
        case "command": "Command"
        case "option": "Option"
        case "control": "Control"
        case "shift": "Shift"
        case "escape": "Escape"
        case "tab": "Tab"
        case "return": "Return"
        case "delete": "Delete"
        case "space": "Space"
        case "forwarddelete": "Forward Delete"
        case "home": "Home"
        case "end": "End"
        case "pageup": "Page Up"
        case "pagedown": "Page Down"
        case "left": "Left Arrow"
        case "right": "Right Arrow"
        case "up": "Up Arrow"
        case "down": "Down Arrow"
        case "volumedown": "Volume Down"
        case "volumeup": "Volume Up"
        case "mute": "Mute"
        case "fblock": more ? "Back" : "More Keys"
        default: key.label
        }
    }

    static func identifier(_ key: MacKey) -> String { "darko.key.\(key.id)" }
}

/// ⌘ ⌥ ⌃ ⇧: latches on touch down, as the system keyboard's shift.
private struct LatchKey: View {
    let keyboard: MacKeyboardEngine
    let key: MacKey
    let modifier: MacModifier
    /// A finger is on the key (reset by SwiftUI when the touch ends or is cancelled).
    @GestureState private var touching = false

    var body: some View {
        let latch = keyboard.latch(of: modifier)
        // ⌘ also shows held while the Apps key keeps the app switcher open.
        let lit = latch != .off || (modifier == keyboard.switcherModifier && keyboard.switcherOpen)
        KeyFace(content: BandKeyCell.face(key), lit: lit, locked: latch == .locked, pressed: touching)
            .gesture(DragGesture(minimumDistance: 0).updating($touching) { _, state, _ in state = true })
            .onChange(of: touching) { _, now in
                // Latches on touch down; nothing to let go.
                if now { keyboard.tapModifier(modifier) }
            }
            .sensoryFeedback(.selection, trigger: latch)
            .accessibilityElement()
            .accessibilityLabel(BandKeyCell.accessibilityName(key, more: false))
            .accessibilityValue(Self.spoken(latch))
            .accessibilityHint("Holds the key for the next key or click. Tap twice quickly to lock it.")
            .accessibilityAddTraits(.isButton)
            .accessibilityAddTraits(lit ? .isSelected : [])
            .accessibilityAction { keyboard.tapModifier(modifier) }
            .accessibilityIdentifier(BandKeyCell.identifier(key))
    }

    static func spoken(_ latch: MacKeyboardEngine.Latch) -> String {
        switch latch {
        case .off: "Off"
        case .once: "Held for the next key"
        case .locked: "Locked"
        }
    }
}

/// A Mac key (esc, ⇥, arrows, F-keys, …): down on the Mac while the finger is down, repeating if it repeats.
private struct HoldKey: View {
    let keyboard: MacKeyboardEngine
    let key: MacKey
    /// A finger is on the key (reset by SwiftUI when the touch ends or is cancelled).
    @GestureState private var touching = false
    /// The key is down on the Mac.
    @State private var pressed = false

    var body: some View {
        KeyFace(content: BandKeyCell.face(key), pressed: pressed)
            .gesture(DragGesture(minimumDistance: 0).updating($touching) { _, state, _ in state = true })
            .onChange(of: touching) { _, now in
                if now { press() } else { release() }
            }
            .sensoryFeedback(.impact(weight: .light), trigger: pressed) { _, new in new }
            .onDisappear { release() }
            .accessibilityElement()
            .accessibilityLabel(BandKeyCell.accessibilityName(key, more: keyboard.showsMorePage))
            .accessibilityAddTraits(.isKeyboardKey)
            .accessibilityAction { keyboard.tap(key) }
            .accessibilityIdentifier(BandKeyCell.identifier(key))
    }

    private func press() {
        guard !pressed else { return }
        pressed = true
        keyboard.beginKey(key)
    }

    private func release() {
        guard pressed else { return }
        pressed = false
        keyboard.endKey(key)
    }
}

/// "…": swaps the band's page; lit while the second page shows.
private struct MoreKey: View {
    let keyboard: MacKeyboardEngine
    let key: MacKey

    var body: some View {
        Button {
            keyboard.showsMorePage.toggle()
        } label: {
            EmptyView()
        }
        .buttonStyle(KeyButtonStyle(content: BandKeyCell.face(key), lit: keyboard.showsMorePage))
        .sensoryFeedback(.selection, trigger: keyboard.showsMorePage)
        .accessibilityLabel(BandKeyCell.accessibilityName(key, more: keyboard.showsMorePage))
        .accessibilityHint(keyboard.showsMorePage ? "Shows the modifier keys again."
            : "Shows the function, volume and navigation keys.")
        .accessibilityIdentifier(BandKeyCell.identifier(key))
    }
}

/// A one-press Mac shortcut: an SF Symbol, or a short word where a symbol would be ambiguous.
private struct ShortcutKey: View {
    let keyboard: MacKeyboardEngine
    let shortcut: MacShortcut

    var body: some View {
        let isApps = shortcut == .switchApp
        // While the app switcher is open, Apps shows held and the other shortcuts are off (Quit would quit the
        // highlighted app).
        let disabled = !isApps && keyboard.switcherOpen
        Button {
            keyboard.sendShortcut(shortcut)
        } label: {
            EmptyView()
        }
        .buttonStyle(KeyButtonStyle(content: shortcut.symbol.map(KeyFaceContent.symbol) ?? .text(shortcut.face),
                                    lit: isApps && keyboard.switcherOpen, dimmed: disabled))
        .disabled(disabled)
        .accessibilityLabel(shortcut.title)
        .accessibilityAddTraits(isApps && keyboard.switcherOpen ? .isSelected : [])
        .accessibilityIdentifier("darko.shortcut.\(shortcut.id)")
    }
}
