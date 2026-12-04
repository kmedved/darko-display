// Adapted from Duo Desktop app/DuoDesktop/MacScreens.swift (`MacScreen`, `ScreenOverviewLayout`, `RememberedScreen`,
// `EdgeCrossing`) at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes (extras blueprint §3.2): pure geometry only, with no GlassActWire or UIKit import (the app
// maps `WireDisplay` to `ScreenInfo` and decodes thumbnails itself); `ScreenInfo` keeps the display's pixel density;
// `DisplayMapLayout.hitTest` for taps on the All Screens map; `EdgeCrossingResolver.neighbor(of:in:direction:)` for
// the Mac Viewer's Next/Previous Screen commands; `pixel` kept inside the picture; the remembered screen keyed by
// Host key fingerprint; no `@MainActor` needed (value types). Edge-crossing rules unchanged: sideways first, 1 pt
// counts as touching, a gap is a wall.
import CoreGraphics
import DarkoCore
import Foundation

/// One of the Mac's screens, from the Host's screen list (`DISPLAY_LIST`). Place and size in global points (the main
/// screen's top-left is 0,0; others may be negative); a rotated display's frame is already rotated.
public struct ScreenInfo: Identifiable, Equatable, Hashable, Sendable {
    public var id: UInt32
    public var name: String
    public var frame: CGRect
    public var isMain: Bool
    /// The Host is showing this screen now.
    public var isShown: Bool
    /// Pixels per point × 100 (200 on a Retina display).
    public var pixelsPerPoint100: UInt16

    public init(id: UInt32, name: String, frame: CGRect, isMain: Bool, isShown: Bool = false,
                pixelsPerPoint100: UInt16 = 100) {
        self.id = id
        self.name = name.isEmpty ? "Screen \(id)" : name
        self.frame = frame
        self.isMain = isMain
        self.isShown = isShown
        self.pixelsPerPoint100 = pixelsPerPoint100
    }

    /// The middle of the screen, in global points: where the Host puts the pointer on a switch.
    public var middle: (x: Int32, y: Int32) { (Int32(frame.midX.rounded(.down)), Int32(frame.midY.rounded(.down))) }

    public var pixelsPerPoint: Double { Double(max(1, pixelsPerPoint100)) / 100 }
}

/// The All Screens map: every screen placed and sized as on the Mac, scaled together to fit the area.
public enum DisplayMapLayout {
    /// Each screen's rectangle in an area of `size`, keeping the arrangement (gaps, offsets, shapes). Room is left
    /// for each name under its screen (`labelHeight`) and a margin round the whole. Empty when nothing fits.
    public static func place(_ screens: [ScreenInfo], in size: CGSize, margin: CGFloat = 16,
                             labelHeight: CGFloat = 18) -> [UInt32: CGRect] {
        guard let first = screens.first else { return [:] }
        let bounds = screens.dropFirst().reduce(first.frame) { $0.union($1.frame) }
        let room = CGSize(width: size.width - 2 * margin, height: size.height - 2 * margin - labelHeight)
        guard bounds.width > 0, bounds.height > 0, room.width > 0, room.height > 0 else { return [:] }
        let scale = min(room.width / bounds.width, room.height / bounds.height)
        let used = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        let origin = CGPoint(x: (size.width - used.width) / 2, y: (size.height - labelHeight - used.height) / 2)
        var out: [UInt32: CGRect] = [:]
        for s in screens {
            out[s.id] = CGRect(x: origin.x + (s.frame.minX - bounds.minX) * scale,
                               y: origin.y + (s.frame.minY - bounds.minY) * scale,
                               width: s.frame.width * scale, height: s.frame.height * scale)
        }
        return out
    }

    /// The screen under `point` in a map from `place` (nil: between screens). Screens never overlap on a Mac; if
    /// placed rectangles share an edge, the lower id wins, so the answer is stable.
    public static func hitTest(_ point: CGPoint, in placed: [UInt32: CGRect]) -> UInt32? {
        placed.filter { $0.value.contains(point) }.map(\.key).min()
    }
}

/// The last screen used on each Mac, kept by name and place rather than by number (macOS can renumber screens after
/// a restart or replug). If that screen is gone, the main screen.
public struct RememberedScreen: Codable, Equatable, Sendable {
    public var name: String
    public var x: Int
    public var y: Int

    public init(_ s: ScreenInfo) {
        name = s.name
        x = Int(s.frame.minX)
        y = Int(s.frame.minY)
    }

    /// `darko.screen.<fp>`, one per Host key fingerprint.
    public static func storageKey(fingerprint: String) -> String {
        "darko.screen." + HostFingerprint.canonical(fingerprint)
    }

    public static func stored(fingerprint: String, in defaults: UserDefaults = .standard) -> RememberedScreen? {
        defaults.data(forKey: storageKey(fingerprint: fingerprint))
            .flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }

    public func store(fingerprint: String, in defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.storageKey(fingerprint: fingerprint))
        }
    }

    /// The screen to open on: the same name and place; else the same name; else main; else the first.
    public static func resolve(_ remembered: RememberedScreen?, in screens: [ScreenInfo]) -> ScreenInfo? {
        if let r = remembered {
            if let s = screens.first(where: { $0.name == r.name && Int($0.frame.minX) == r.x
                    && Int($0.frame.minY) == r.y }) { return s }
            if let s = screens.first(where: { $0.name == r.name }) { return s }
        }
        return screens.first(where: \.isMain) ?? screens.first
    }
}

/// Crossing an edge with the trackpad: where a push past the shown screen's edge goes. Pure.
public enum EdgeCrossingResolver {
    /// Screens closer than this (global points) count as touching: macOS arranges screens edge to edge.
    public static let touching: CGFloat = 1

    public enum Direction: Sendable, CaseIterable {
        case left, right, up, down
    }

    public struct Target: Equatable, Sendable {
        public let screen: ScreenInfo
        /// Where the pointer enters, in global points: the matching spot along the shared edge, just inside.
        public let x: Int32
        public let y: Int32
    }

    /// Which way a push past the edge went, -1/0/1 on each axis (left/up negative). The crossing slide moves the
    /// content the other way: push right, content moves left.
    public static func direction(px: Double, py: Double, width: Int, height: Int) -> (dx: Int, dy: Int) {
        (px < 0 ? -1 : px >= Double(width) ? 1 : 0, py < 0 ? -1 : py >= Double(height) ? 1 : 0)
    }

    /// The pointer pushed to canvas pixel (`px`, `py`) of a `width` × `height` picture of `shown` (outside the
    /// picture on at least one side). The neighbour on that side at that spot, or nil: a gap, an offset screen or
    /// the outside edge is a wall. Sideways first, then up or down (a push into a corner).
    public static func target(from shown: ScreenInfo, in screens: [ScreenInfo], px: Double, py: Double,
                              width: Int, height: Int) -> Target? {
        guard width > 0, height > 0, px.isFinite, py.isFinite else { return nil }
        let f = shown.frame
        // The spot along the edge, in global points, kept on the shown screen.
        let gx = f.minX + CGFloat(min(max(px, 0), Double(width - 1))) * f.width / CGFloat(width)
        let gy = f.minY + CGFloat(min(max(py, 0), Double(height - 1))) * f.height / CGFloat(height)
        let others = screens.filter { $0.id != shown.id }
        func along(_ v: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> Bool { v >= lo && v < hi }
        func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) <= touching }
        func inside(_ v: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> Int32 {
            Int32(min(max(v, lo), hi - 1).rounded(.down))
        }
        if px < 0, let n = others.first(where: {
            near($0.frame.maxX, f.minX) && along(gy, $0.frame.minY, $0.frame.maxY)
        }) {
            return Target(screen: n, x: Int32(n.frame.maxX - 1), y: inside(gy, n.frame.minY, n.frame.maxY))
        }
        if px > Double(width - 1), let n = others.first(where: {
            near($0.frame.minX, f.maxX) && along(gy, $0.frame.minY, $0.frame.maxY)
        }) {
            return Target(screen: n, x: Int32(n.frame.minX + 1), y: inside(gy, n.frame.minY, n.frame.maxY))
        }
        if py < 0, let n = others.first(where: {
            near($0.frame.maxY, f.minY) && along(gx, $0.frame.minX, $0.frame.maxX)
        }) {
            return Target(screen: n, x: inside(gx, n.frame.minX, n.frame.maxX), y: Int32(n.frame.maxY - 1))
        }
        if py > Double(height - 1), let n = others.first(where: {
            near($0.frame.minY, f.maxY) && along(gx, $0.frame.minX, $0.frame.maxX)
        }) {
            return Target(screen: n, x: inside(gx, n.frame.minX, n.frame.maxX), y: Int32(n.frame.minY + 1))
        }
        return nil
    }

    /// A global point on `screen` in its picture's pixels (`width` × `height`), kept inside the picture.
    public static func pixel(_ x: Int32, _ y: Int32, on screen: ScreenInfo, width: Int, height: Int) -> (Int, Int) {
        let f = screen.frame
        guard f.width > 0, f.height > 0, width > 0, height > 0 else { return (0, 0) }
        let px = Int(((CGFloat(x) - f.minX) * CGFloat(width) / f.width).rounded(.down))
        let py = Int(((CGFloat(y) - f.minY) * CGFloat(height) / f.height).rounded(.down))
        return (min(max(px, 0), width - 1), min(max(py, 0), height - 1))
    }

    /// The next screen in `direction` from `shown`, for menu commands (no pointer, so a gap is no wall): among the
    /// screens wholly past `shown`'s edge on that side, one that overlaps the edge's span first, then the nearest,
    /// then the one whose middle is closest across, then the lower id. Nil when there is none.
    public static func neighbor(of shown: ScreenInfo, in screens: [ScreenInfo], direction: Direction)
        -> ScreenInfo? {
        let f = shown.frame
        let candidates = screens.filter { s in
            guard s.id != shown.id else { return false }
            switch direction {
            case .left: return s.frame.maxX <= f.minX + touching
            case .right: return s.frame.minX >= f.maxX - touching
            case .up: return s.frame.maxY <= f.minY + touching
            case .down: return s.frame.minY >= f.maxY - touching
            }
        }
        func overlap(_ s: ScreenInfo) -> CGFloat {
            switch direction {
            case .left, .right: max(0, min(f.maxY, s.frame.maxY) - max(f.minY, s.frame.minY))
            case .up, .down: max(0, min(f.maxX, s.frame.maxX) - max(f.minX, s.frame.minX))
            }
        }
        func gap(_ s: ScreenInfo) -> CGFloat {
            switch direction {
            case .left: f.minX - s.frame.maxX
            case .right: s.frame.minX - f.maxX
            case .up: f.minY - s.frame.maxY
            case .down: s.frame.minY - f.maxY
            }
        }
        func across(_ s: ScreenInfo) -> CGFloat {
            switch direction {
            case .left, .right: abs(s.frame.midY - f.midY)
            case .up, .down: abs(s.frame.midX - f.midX)
            }
        }
        return candidates.min { a, b in
            let (oa, ob) = (overlap(a) > 0, overlap(b) > 0)
            if oa != ob { return oa }
            if gap(a) != gap(b) { return gap(a) < gap(b) }
            if across(a) != across(b) { return across(a) < across(b) }
            return a.id < b.id
        }
    }
}
