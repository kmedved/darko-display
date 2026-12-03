// Adapted from Duo Desktop app/DuoDesktop/NormalPhone.swift at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes: only `NormalPhoneLayout`, renamed; Duo's `PhoneKind` (a hardware-model list) is dropped,
// since `DarkoCore.ClientLayoutResolver` decides the device form; the Terminal view's metrics are dropped (Terminal is
// not ported); Duo's own-keyboard height is inlined from `TouchKeyboardLayout.Sizes.portrait`.
import CoreGraphics

/// A regular iPhone's upright session layout, top to bottom: the Mac picture, square and full width (Follow
/// Pointer), then the deck (Click full height at the outer left edge, a column of Right click, "…", Scroll, then the
/// trackpad), then the keyboard. Sizes from Duo's drawing at 402 pt wide (Click 80, column 50, 6 and 8 pt gaps, the
/// deck 126 tall), scaled with the width. Every touch area is 44 pt or more. When the screen is too short to keep the
/// picture square above a deck of three 44 pt rows, the picture gives way first; the deck never does.
public struct PhoneDeckLayout: Equatable, Sendable {
    public static let drawnWidth: CGFloat = 402
    public static let margin: CGFloat = 8
    public static let gap: CGFloat = 6
    public static let split: CGFloat = 8
    /// The drawing's 6 pt between the picture and the deck and between the deck and the keyboard.
    public static let pad: CGFloat = 6
    /// Duo's own upright keyboard: 6 pt top inset, four 40 pt rows 48 apart, nothing below: 190 pt at every width.
    public static let ownKeyboardHeight: CGFloat = 6 + 4 * 40 + 3 * (48 - 40)
    /// One column cell drawn 38 tall; with half of each 6 pt gap above and below it touches 44.
    public static let cellHeight: CGFloat = 38
    public static let minTouch: CGFloat = 44
    /// The deck's least height: three cells and two gaps.
    public static let minDeck: CGFloat = 3 * cellHeight + 2 * gap
    /// The "…" page: 3 rows of 8.
    public static let moreColumns = 8

    public let size: CGSize
    public let keyboardInset: CGFloat
    /// The gap between the deck and the keyboard: `pad` over the system keyboard; 0 over our own keyboard, whose
    /// first row already sits 6 pt down.
    public var keyboardGap: CGFloat

    public init(size: CGSize, keyboardInset: CGFloat, keyboardGap: CGFloat = PhoneDeckLayout.pad) {
        self.size = size
        self.keyboardInset = keyboardInset
        self.keyboardGap = keyboardGap
    }

    private var k: CGFloat { size.width / Self.drawnWidth }
    public var keyboardTop: CGFloat { size.height - keyboardInset }
    /// Square when it fits; otherwise as tall as leaves the deck its least height.
    public var picture: CGRect {
        let room = keyboardTop - Self.pad - keyboardGap - Self.minDeck
        return CGRect(x: 0, y: 0, width: size.width, height: max(0, min(size.width, room)).rounded(.down))
    }
    public var pictureIsSquare: Bool { picture.height >= size.width }
    public var deck: CGRect {
        let top = picture.maxY + Self.pad
        return CGRect(x: Self.margin, y: top, width: size.width - 2 * Self.margin,
                      height: max(Self.minDeck, keyboardTop - keyboardGap - top))
    }
    public var clickWidth: CGFloat { max(Self.minTouch, (80 * k).rounded()) }
    public var columnWidth: CGFloat { max(Self.minTouch, (50 * k).rounded()) }
    public var click: CGRect { CGRect(x: deck.minX, y: deck.minY, width: clickWidth, height: deck.height) }
    public var column: CGRect {
        CGRect(x: click.maxX + Self.gap, y: deck.minY, width: columnWidth, height: deck.height)
    }
    /// The column's three cells, top to bottom: Right click, "…", Scroll.
    public func cell(_ i: Int) -> CGRect {
        let h = (deck.height - 2 * Self.gap) / 3
        return CGRect(x: column.minX, y: deck.minY + CGFloat(i) * (h + Self.gap), width: column.width, height: h)
    }
    public var trackpad: CGRect {
        let x = column.maxX + Self.split
        return CGRect(x: x, y: deck.minY, width: deck.maxX - x, height: deck.height)
    }
    /// A cell's touch height: its drawn height plus the gaps it shares.
    public var cellTouchHeight: CGFloat { cell(0).height + Self.gap }
    /// The "…" page's key size.
    public var moreKey: CGSize {
        let w = ((deck.width - CGFloat(Self.moreColumns - 1) * Self.gap) / CGFloat(Self.moreColumns)).rounded(.down)
        return CGSize(width: w, height: ((deck.height - 2 * Self.gap) / 3).rounded(.down))
    }
    public var moreKeyTouch: CGSize { CGSize(width: moreKey.width + Self.gap, height: moreKey.height + Self.gap) }

    /// The "…" page, by key id; "back" is the lit way back, in the "…" button's spot.
    public static let moreTable: [[String]] = [
        ["copy", "paste", "cut", "undo", "redo", "selectall", "save", "find"],
        ["escape", "tab", "back", "control", "option", "command", "shift", "fblock"],
        ["switchapp", "spotlight", "close", "quit", "left", "up", "down", "right"],
    ]
}
