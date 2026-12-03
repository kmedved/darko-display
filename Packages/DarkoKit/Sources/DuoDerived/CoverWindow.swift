// Adapted from Duo Desktop app/DuoDesktop/OuterScreen.swift at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes: only the pure parts (`OuterMode`, `OuterWindow`, `OuterStripLayout` and the strip's
// measured constants), renamed Cover*; no SwiftUI/UIKit/GlassAct imports. UI blueprint §15 G17: Duo's cover math
// assumed one Mac pixel per phone point (Scale 1920 × 1080 @1). The Mac size is now measured in Mac POINTS, the
// canvas's pixels divided by `canvasPxPerMacPt`, so a 2× virtual display's dialogs show at 1:1 instead of 2×.
import CoreGraphics

/// The cover screen's two views. Vertical (the default): fixed sideways at the centre, one finger scrolls up and
/// down and a tap clicks. Free: one finger taps or drags on the Mac, two fingers move the picture in any direction.
public enum CoverMode: String, CaseIterable, Identifiable, Sendable, Codable {
    case vertical, free

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .vertical: "Vertical"
        case .free: "Free"
        }
    }
    public var systemImage: String {
        switch self {
        case .vertical: "arrow.up.and.down"
        case .free: "arrow.up.and.down.and.arrow.left.and.right"
        }
    }
}

/// The cover screen's geometry: one Mac point per phone point over the whole cover display. Both views open at the
/// dialog spot: the Mac screen's horizontal centre on the display's centre, raised to where macOS puts dialogs.
/// Every `mac` size and origin here is in Mac points (see `macSize`).
public enum CoverWindow {
    /// macOS puts dialogs high, not centred: the window's centre at y 400 of 1080.
    public static let raisedCentre: CGFloat = 400.0 / 1080.0

    /// Canvas pixels per Mac point: 2 for Darko's virtual display (always requested at scale 2), the display's
    /// `WireDisplay.pixelsPerPoint100 / 100` for a physical one. Never below 1.
    public static func canvasPxPerMacPt(virtualDisplay: Bool, pixelsPerPoint100: Int? = nil) -> CGFloat {
        if virtualDisplay { return 2 }
        guard let p = pixelsPerPoint100, p > 0 else { return 1 }
        return max(1, CGFloat(p) / 100)
    }

    /// The Mac screen's size in Mac points: the full picture width (before any slow-link shrink), same shape,
    /// divided by the canvas's pixels per Mac point (G17).
    public static func macSize(gridWidth: Int, gridHeight: Int, fullWidth: Int?, canvasPxPerMacPt: CGFloat) -> CGSize {
        guard gridWidth > 0, gridHeight > 0 else { return .zero }
        let k = canvasPxPerMacPt.isFinite && canvasPxPerMacPt > 0 ? canvasPxPerMacPt : 1
        let w = max(gridWidth, fullWidth ?? gridWidth)
        return CGSize(width: CGFloat(w) / k, height: CGFloat(gridHeight) * CGFloat(w) / CGFloat(gridWidth) / k)
    }

    /// Keeps the display's top-left (Mac points) so the display stays on the Mac screen, on each axis; a Mac screen
    /// smaller than the display on an axis is centred on it.
    public static func clamp(_ o: CGPoint, mac: CGSize, display: CGSize) -> CGPoint {
        func axis(_ v: CGFloat, _ m: CGFloat, _ d: CGFloat) -> CGFloat {
            m <= d ? (m - d) / 2 : min(m - d, max(0, v))
        }
        return CGPoint(x: axis(o.x, mac.width, display.width), y: axis(o.y, mac.height, display.height))
    }

    /// The dialog spot: the Mac point at the display's top-left. Horizontally the Mac's centre is on the display's
    /// centre; vertically the raised centre (400/1080) sits at the touchable area's centre.
    public static func dialogSpot(mac: CGSize, display: CGSize, touchable: CGRect) -> CGPoint {
        clamp(CGPoint(x: (mac.width - display.width) / 2, y: raisedCentre * mac.height - touchable.midY),
              mac: mac, display: display)
    }

    /// The dialog spot straight from the negotiated canvas (the G17-safe entry point).
    public static func dialogSpot(gridWidth: Int, gridHeight: Int, fullWidth: Int?, canvasPxPerMacPt: CGFloat,
                                  display: CGSize, touchable: CGRect) -> CGPoint {
        dialogSpot(mac: macSize(gridWidth: gridWidth, gridHeight: gridHeight, fullWidth: fullWidth,
                                canvasPxPerMacPt: canvasPxPerMacPt),
                   display: display, touchable: touchable)
    }

    /// Vertical: x fixed at the Mac's centre on the display's centre; y between the Mac screen's top (at the
    /// display's top) and its bottom (at the touchable area's bottom, so the last Mac rows stay tappable). With the
    /// keyboard up the Mac's bottom stops at the keyboard's top instead.
    public static func verticalClamp(_ o: CGPoint, mac: CGSize, display: CGSize, touchable: CGRect,
                                     keyboardTop: CGFloat? = nil) -> CGPoint {
        let x = clamp(CGPoint(x: (mac.width - display.width) / 2, y: 0), mac: mac, display: display).x
        let bottom = mac.height - Self.bottom(touchable: touchable, keyboardTop: keyboardTop)
        let y = bottom <= 0 ? bottom / 2 : min(bottom, max(0, o.y))
        return CGPoint(x: x, y: y)
    }

    /// The Mac lock screen's password field, as a proportion of the Mac screen (x, y of its centre), measured by
    /// Duo on a 1920 × 1080 screen.
    public static let passwordField = CGPoint(x: 0.5, y: 981.5 / 1080.0)

    /// The bottom of the space the picture may use: the keyboard's top while it is up, else the touchable bottom.
    public static func bottom(touchable: CGRect, keyboardTop: CGFloat?) -> CGFloat {
        keyboardTop.map { min($0, touchable.maxY) } ?? touchable.maxY
    }

    /// Vertical's opening place over the Mac's lock screen. Keyboard up: the Mac's bottom edge resting on the
    /// keyboard's top. Keyboard not up yet: the password field in the middle of the touchable area.
    public static func passwordSpot(mac: CGSize, display: CGSize, touchable: CGRect, keyboardTop: CGFloat?) -> CGPoint {
        if keyboardTop != nil {
            return verticalClamp(CGPoint(x: 0, y: CGFloat.greatestFiniteMagnitude), mac: mac, display: display,
                                 touchable: touchable, keyboardTop: keyboardTop)
        }
        let middle = (touchable.minY + bottom(touchable: touchable, keyboardTop: nil)) / 2
        return verticalClamp(CGPoint(x: 0, y: passwordField.y * mac.height - middle), mac: mac, display: display,
                             touchable: touchable, keyboardTop: nil)
    }

    /// How far the place last tapped (Mac y `tapY`) stays above the keyboard's top so the field there reads.
    public static let tapClearance: CGFloat = 44

    /// The keyboard came up (or grew): moves the picture just enough that Mac y `tapY` sits `tapClearance` above
    /// the keyboard's top; unchanged when it is already visible there.
    public static func keepVisible(_ o: CGPoint, tapY: CGFloat, keyboardTop: CGFloat) -> CGPoint {
        let limit = keyboardTop - tapClearance
        let y = tapY - o.y
        return y > limit ? CGPoint(x: o.x, y: tapY - limit) : o
    }

    /// Where the whole picture sits in the view (phone points), on whole device pixels: one Mac point per phone
    /// point, the display's top-left at Mac point `origin`.
    public static func pictureFrame(mac: CGSize, origin: CGPoint, screenScale: CGFloat) -> CGRect {
        let s = max(1, screenScale)
        return CGRect(x: (-origin.x * s).rounded() / s, y: (-origin.y * s).rounded() / s,
                      width: mac.width, height: mac.height)
    }

    /// The part of the Mac screen (Mac points) the whole display shows for a picture frame.
    public static func shown(picture: CGRect, display: CGSize) -> CGRect {
        CGRect(x: -picture.minX, y: -picture.minY, width: display.width, height: display.height)
            .intersection(CGRect(origin: .zero, size: picture.size))
    }
}

/// The cover strip's measured sizes (Duo's build-28 screenshot of the 466 × 678 pt cover display).
public enum CoverStripMetrics {
    /// The system capsule's centre is 47.3 pt in from the display's edge.
    public static let edgeToCentre: CGFloat = 466 - 418.7
    /// The system's standard spacing between separate groups.
    public static let gap: CGFloat = 16
    public static let button: CGFloat = 44
    public static let padding: CGFloat = 4.5
    public static let width: CGFloat = button + 2 * padding
    public static let groupHeight: CGFloat = 2 * button + 4 + 2 * padding
    /// Top of the first group to the bottom of the second.
    public static let height: CGFloat = 2 * groupHeight + gap

    /// How far the strip's frame moves outward from the safe area's edge so its centre sits `edgeToCentre` from
    /// the display's edge.
    public static func offset(strip: CGFloat) -> CGFloat { strip - edgeToCentre + width / 2 }
}

/// Where the cover strip's controls go, clear of the system's occlusion regions (the status capsule, the camera).
public enum CoverStripLayout {
    /// The strip's free run, display points: `systemEnd` (the top regions' end, 190 without a reading) down to
    /// `bottomRegionTop` (the top of the highest region in the column's bottom half; nil when there is none).
    public struct Run: Equatable, Sendable {
        public var systemEnd: CGFloat
        public var bottomRegionTop: CGFloat?
        public init(systemEnd: CGFloat = CoverStripLayout.reservedSystemBottom, bottomRegionTop: CGFloat? = nil) {
            self.systemEnd = systemEnd
            self.bottomRegionTop = bottomRegionTop
        }
    }

    public enum Arrangement: Equatable, Sendable { case twoGroups, oneGroup, row }

    public static let reservedSystemBottom: CGFloat = 190
    /// The first group's top with the system area at its floor (206).
    public static let top: CGFloat = reservedSystemBottom + CoverStripMetrics.gap
    public static let margin: CGFloat = 8
    public static let groupLong: CGFloat = 2 * CoverStripMetrics.button + 4 + 2 * CoverStripMetrics.padding // 101
    public static let oneGroupLong: CGFloat = 4 * CoverStripMetrics.button + 3 * 4 + 2 * CoverStripMetrics.padding // 197
    public static let twoGroupsLong: CGFloat = 2 * groupLong + CoverStripMetrics.gap // 218

    public struct Placement: Equatable, Sendable {
        public let arrangement: Arrangement
        /// The controls' whole frame, display points.
        public let frame: CGRect
    }

    /// The system area as a rectangle in display points: the strip's column (as wide as the strip's controls, on
    /// the capsule's centre line, `margin` either side) from the top down to `systemEnd`.
    public static func systemArea(display: CGSize, stripOnRight: Bool, systemEnd: CGFloat) -> CGRect {
        let centreX = stripOnRight ? display.width - CoverStripMetrics.edgeToCentre : CoverStripMetrics.edgeToCentre
        let half = CoverStripMetrics.width / 2 + margin
        return CGRect(x: centreX - half, y: 0, width: 2 * half, height: max(0, systemEnd))
    }

    /// The system area's end from the occlusion regions: the lowest bottom among the regions in the strip's column.
    /// 190 when none is there or the reading is nonsense (not above 0, or more than 3/4 down the display).
    public static func systemEnd(regions: [CGRect], display: CGSize, stripOnRight: Bool) -> CGFloat {
        let column = column(display: display, stripOnRight: stripOnRight)
        let ends = regions.filter { $0.intersects(column) && $0.minY < display.height / 2 }.map(\.maxY)
        guard let end = ends.max(), end.isFinite, end > 0, end <= display.height * 0.75 else {
            return reservedSystemBottom
        }
        return end
    }

    /// The strip's side of the display, `edgeToCentre` x 2 wide, full height: where the regions that count are.
    public static func column(display: CGSize, stripOnRight: Bool) -> CGRect {
        let w = CoverStripMetrics.edgeToCentre * 2
        return CGRect(x: stripOnRight ? display.width - w : 0, y: 0, width: w, height: display.height)
    }

    /// The top of the highest region in the bottom half of the strip's column; nil when there is none.
    public static func bottomRegionTop(regions: [CGRect], display: CGSize, stripOnRight: Bool) -> CGFloat? {
        let column = column(display: display, stripOnRight: stripOnRight)
        let tops = regions.filter { $0.intersects(column) && $0.minY >= display.height / 2 }.map(\.minY)
        guard let top = tops.min(), top.isFinite, top < display.height else { return nil }
        return top
    }

    /// The strip's free run from the occlusion regions.
    public static func run(regions: [CGRect], display: CGSize, stripOnRight: Bool) -> Run {
        Run(systemEnd: systemEnd(regions: regions, display: display, stripOnRight: stripOnRight),
            bottomRegionTop: bottomRegionTop(regions: regions, display: display, stripOnRight: stripOnRight))
    }

    /// The region low in the strip's column as a rectangle.
    public static func bottomArea(display: CGSize, stripOnRight: Bool, bottomRegionTop: CGFloat) -> CGRect {
        let top = systemArea(display: display, stripOnRight: stripOnRight, systemEnd: 0)
        return CGRect(x: top.minX, y: bottomRegionTop, width: top.width,
                      height: max(0, display.height - bottomRegionTop))
    }

    /// Two groups down the column when they fit, one group of four when that fits, else a row (on the strip's side,
    /// or the other side when that would meet a region). Never under a region or the keyboard.
    public static func place(display: CGSize, stripOnRight: Bool, keyboardTop: CGFloat?,
                             systemEnd: CGFloat = reservedSystemBottom, bottomRegionTop: CGFloat? = nil) -> Placement {
        let w = CoverStripMetrics.width
        let centreX = stripOnRight ? display.width - CoverStripMetrics.edgeToCentre : CoverStripMetrics.edgeToCentre
        let limit = (keyboardTop.map { min($0, display.height) } ?? display.height) - margin
        let columnLimit = bottomRegionTop.map { min(limit, $0 - CoverStripMetrics.gap) } ?? limit
        let sideways = display.width > display.height
        let end = max(0, systemEnd)
        let top = end + CoverStripMetrics.gap
        let blocked = [systemArea(display: display, stripOnRight: stripOnRight, systemEnd: end)]
            + (bottomRegionTop.map { [bottomArea(display: display, stripOnRight: stripOnRight, bottomRegionTop: $0)] }
                ?? [])
        func row(y: CGFloat) -> Placement {
            let near = stripOnRight ? display.width - margin - twoGroupsLong : margin
            let far = stripOnRight ? margin : display.width - margin - twoGroupsLong
            let frame = CGRect(x: near, y: y, width: twoGroupsLong, height: w)
            if !blocked.contains(where: frame.intersects) { return Placement(arrangement: .row, frame: frame) }
            return Placement(arrangement: .row, frame: CGRect(x: far, y: y, width: twoGroupsLong, height: w))
        }
        if sideways, keyboardTop != nil { return row(y: margin) }
        if top + twoGroupsLong <= columnLimit {
            return Placement(arrangement: .twoGroups,
                             frame: CGRect(x: centreX - w / 2, y: top, width: w, height: twoGroupsLong))
        }
        if top + oneGroupLong <= columnLimit {
            return Placement(arrangement: .oneGroup,
                             frame: CGRect(x: centreX - w / 2, y: top, width: w, height: oneGroupLong))
        }
        return row(y: max(margin, columnLimit - w))
    }
}
