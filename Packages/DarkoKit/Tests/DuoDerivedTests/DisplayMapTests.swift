// Partly ported from Duo Desktop app/DuoDesktopTests/EdgeCrossingTests.swift and MultiScreenTests.swift at 8249be0.
// MIT, Copyright (c) 2026 Ben Thompson. darko-display changes: Swift Testing, `ScreenInfo`, and the arrangements of
// extras blueprint §6 (stacked, three in a row, L-shape corner, rotated, mixed density, a Scale picture).
import CoreGraphics
import DuoDerived
import Foundation
import Testing

@Suite("Display map and edge-crossing")
struct DisplayMapTests {
    /// The Glass Act test host's four fake screens (`glassact-testhost --displays`), in global points.
    static let four = [
        ScreenInfo(id: 1, name: "Main", frame: CGRect(x: 0, y: 0, width: 1920, height: 1080), isMain: true),
        ScreenInfo(id: 2, name: "Left 16:10", frame: CGRect(x: -1680, y: 30, width: 1680, height: 1050),
                   isMain: false),
        ScreenInfo(id: 3, name: "Portrait", frame: CGRect(x: 1960, y: -420, width: 1080, height: 1920),
                   isMain: false),
        ScreenInfo(id: 4, name: "Top", frame: CGRect(x: 0, y: -1080, width: 1920, height: 1080), isMain: false),
    ]
    var main: ScreenInfo { Self.four[0] }

    func screen(_ id: UInt32, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, ppp: UInt16 = 100) -> ScreenInfo {
        ScreenInfo(id: id, name: "S\(id)", frame: CGRect(x: x, y: y, width: w, height: h), isMain: id == 1,
                   pixelsPerPoint100: ppp)
    }

    func target(_ from: ScreenInfo, _ screens: [ScreenInfo], _ px: Double, _ py: Double, _ w: Int, _ h: Int)
        -> EdgeCrossingResolver.Target? {
        EdgeCrossingResolver.target(from: from, in: screens, px: px, py: py, width: w, height: h)
    }

    // MARK: Crossing

    @Test func sideBySide() throws {
        let a = screen(1, 0, 0, 1920, 1080), b = screen(2, 1920, 0, 2560, 1440)
        let right = try #require(target(a, [a, b], 1925, 540, 1920, 1080))
        #expect(right.screen.id == 2 && right.x == 1921 && right.y == 540)
        let back = try #require(target(b, [a, b], -3, 100, 2560, 1440))
        #expect(back.screen.id == 1 && back.x == 1919 && back.y == 100)
        // Below a's bottom, b still goes on: that part of b's left edge is a wall.
        #expect(target(b, [a, b], -3, 1200, 2560, 1440) == nil)
    }

    @Test func stacked() throws {
        let up = try #require(target(main, Self.four, 700, -3, 1920, 1080))
        #expect(up.screen.id == 4 && up.x == 700 && up.y == -1)
        let down = try #require(target(Self.four[3], Self.four, 700, 1085, 1920, 1080))
        #expect(down.screen.id == 1 && down.x == 700 && down.y == 1)
        #expect(target(main, Self.four, 900, 1085, 1920, 1080) == nil) // nothing below Main
    }

    @Test func negativeXAndHalfSizePicture() throws {
        let t = try #require(target(main, Self.four, -5, 540, 1920, 1080))
        #expect(t.screen.id == 2 && t.x == -1 && t.y == 540)
        // A half-size picture (slow link): the same place on the Mac.
        let h = try #require(target(main, Self.four, -2, 270, 960, 540))
        #expect(h.screen.id == 2 && h.y == 540)
    }

    @Test func gapsAndOffsetsAreWalls() {
        #expect(target(main, Self.four, 1925, 540, 1920, 1080) == nil) // the 40-point gap to Portrait
        #expect(target(main, Self.four, -4, 10, 1920, 1080) == nil) // above where Left starts (30 pt lower)
        #expect(target(Self.four[1], Self.four, -4, 500, 1680, 1050) == nil) // the outside edge
        // Within 1 pt counts as touching; 2 pt is a gap.
        let near = screen(2, 1921, 0, 1920, 1080), far = screen(2, 1922, 0, 1920, 1080)
        #expect(target(main, [main, near], 1925, 540, 1920, 1080)?.screen.id == 2)
        #expect(target(main, [main, far], 1925, 540, 1920, 1080) == nil)
        // No picture: nothing.
        #expect(target(main, Self.four, -5, 540, 0, 1080) == nil)
    }

    @Test func mismatchedHeightsWallOutsideTheOverlap() throws {
        let tall = screen(2, 1920, -200, 1920, 1600)
        let short = screen(3, -1280, 400, 1280, 400)
        let screens = [main, tall, short]
        #expect(try #require(target(main, screens, 1930, 10, 1920, 1080)).screen.id == 2) // inside tall's span
        #expect(target(main, screens, -3, 300, 1920, 1080) == nil) // above short
        #expect(try #require(target(main, screens, -3, 500, 1920, 1080)).y == 500)
        #expect(target(main, screens, -3, 900, 1920, 1080) == nil) // below short (it ends at 800)
        // From the tall screen, only the part beside Main crosses.
        #expect(target(tall, screens, -3, 100, 1920, 1600) == nil) // y = −100: above Main
        #expect(try #require(target(tall, screens, -3, 1000, 1920, 1600)).y == 800)
    }

    @Test func threeInARow() throws {
        let a = screen(1, -1920, 0, 1920, 1080), b = screen(2, 0, 0, 1920, 1080), c = screen(3, 1920, 0, 1920, 1080)
        let row = [a, b, c]
        #expect(try #require(target(b, row, 1925, 500, 1920, 1080)).screen.id == 3)
        #expect(try #require(target(b, row, -5, 500, 1920, 1080)).screen.id == 1)
        #expect(try #require(target(a, row, 1925, 500, 1920, 1080)).screen.id == 2)
        #expect(target(c, row, 1925, 500, 1920, 1080) == nil)
        #expect(target(a, row, -5, 500, 1920, 1080) == nil)
    }

    @Test func lShapeCornerGoesSidewaysFirst() throws {
        let right = screen(2, 1920, 0, 1920, 1080), top = screen(3, 0, -1080, 1920, 1080)
        let screens = [main, right, top]
        let corner = try #require(target(main, screens, 1930, -6, 1920, 1080))
        #expect(corner.screen.id == 2 && corner.x == 1921 && corner.y == 0)
        // Into a corner with nothing sideways: up.
        let other = try #require(target(main, screens, -6, -6, 1920, 1080))
        #expect(other.screen.id == 3 && other.x == 0 && other.y == -1)
        #expect(EdgeCrossingResolver.direction(px: 1930, py: -6, width: 1920, height: 1080) == (1, -1))
        #expect(EdgeCrossingResolver.direction(px: 1919.5, py: 1080, width: 1920, height: 1080) == (0, 1))
        #expect(EdgeCrossingResolver.direction(px: -0.1, py: 5, width: 1920, height: 1080) == (-1, 0))
    }

    @Test func rotatedPortraitNeighbour() throws {
        let portrait = screen(2, 1920, -420, 1080, 1920)
        let t = try #require(target(main, [main, portrait], 1925, 540, 1920, 1080))
        #expect(t.screen.id == 2 && t.x == 1921 && t.y == 540)
        #expect(EdgeCrossingResolver.pixel(t.x, t.y, on: t.screen, width: 1080, height: 1920) == (1, 960))
        // Back from the portrait picture, low down: below Main's bottom it's a wall.
        #expect(target(portrait, [main, portrait], -3, 1800, 1080, 1920) == nil)
        #expect(try #require(target(portrait, [main, portrait], -3, 960, 1080, 1920)).y == 540)
    }

    @Test func mixedPixelDensities() throws {
        let retina = screen(1, 0, 0, 1920, 1080, ppp: 200), plain = screen(2, 1920, 0, 1920, 1080, ppp: 100)
        #expect(retina.pixelsPerPoint == 2 && plain.pixelsPerPoint == 1)
        // Native picture of the Retina display: 3840 × 2160 pixels. The crossing is in points either way.
        let t = try #require(target(retina, [retina, plain], 3845, 1080, 3840, 2160))
        #expect(t.screen.id == 2 && t.y == 540)
        #expect(EdgeCrossingResolver.pixel(t.x, t.y, on: t.screen, width: 1920, height: 1080) == (1, 540))
        let back = try #require(target(plain, [retina, plain], -2, 540, 1920, 1080))
        #expect(EdgeCrossingResolver.pixel(back.x, back.y, on: back.screen, width: 3840, height: 2160) == (3838, 1080))
    }

    /// Scale: a 3024 × 1964 pt display shown as a 1920 × 1080 picture. A round trip lands back on the same row.
    @Test func scalePictureRoundTrip() throws {
        let laptop = screen(1, 0, 0, 3024, 1964, ppp: 200), monitor = screen(2, 3024, 0, 1920, 1080)
        let screens = [laptop, monitor]
        let out = try #require(target(laptop, screens, 1925, 540, 1920, 1080))
        #expect(out.screen.id == 2 && out.x == 3025 && out.y == 982) // 540 × 1964 ÷ 1080
        let onMonitor = EdgeCrossingResolver.pixel(out.x, out.y, on: out.screen, width: 1920, height: 1080)
        #expect(onMonitor == (1, 982))
        let back = try #require(target(monitor, screens, -2, Double(onMonitor.1), 1920, 1080))
        #expect(back.screen.id == 1 && back.x == 3023 && back.y == 982)
        let onLaptop = EdgeCrossingResolver.pixel(back.x, back.y, on: back.screen, width: 1920, height: 1080)
        #expect(onLaptop == (1919, 540))
        // Below the monitor's bottom the laptop's right edge is a wall.
        #expect(target(laptop, screens, 1925, 1070, 1920, 1080) == nil)
        // `pixel` stays inside the picture.
        #expect(EdgeCrossingResolver.pixel(-50, 99_999, on: monitor, width: 1920, height: 1080) == (0, 1079))
        #expect(EdgeCrossingResolver.pixel(0, 0, on: screen(9, 0, 0, 0, 0), width: 10, height: 10) == (0, 0))
    }

    // MARK: Menu commands

    @Test func neighbourForMenuCommands() {
        func n(_ s: ScreenInfo, _ d: EdgeCrossingResolver.Direction) -> UInt32? {
            EdgeCrossingResolver.neighbor(of: s, in: Self.four, direction: d)?.id
        }
        #expect(n(main, .right) == 3) // a gap is no wall for a menu command
        #expect(n(main, .left) == 2)
        #expect(n(main, .up) == 4)
        #expect(n(main, .down) == nil)
        #expect(n(Self.four[1], .right) == 1)
        #expect(n(Self.four[3], .down) == 1)
        #expect(n(Self.four[3], .right) == 3) // Portrait reaches up beside Top
        #expect(n(Self.four[2], .left) == 1) // Main and Top are both 40 pt away; Main is level with it
        // The overlapping neighbour wins over a nearer one that's off to the side.
        let a = screen(1, 0, 0, 1000, 1000), offset = screen(2, 1000, 2000, 500, 500), level = screen(3, 3000, 0, 500, 500)
        #expect(EdgeCrossingResolver.neighbor(of: a, in: [a, offset, level], direction: .right)?.id == 3)
    }

    // MARK: Map

    @Test func placeKeepsTheArrangement() throws {
        let area = CGSize(width: 669, height: 376)
        let r = DisplayMapLayout.place(Self.four, in: area, labelHeight: 0)
        let main = try #require(r[1]), left = try #require(r[2]), portrait = try #require(r[3]), top = try #require(r[4])
        let scale = main.width / 1920
        #expect(abs(left.maxX - main.minX) < 0.01) // Left touches Main's left edge
        #expect(abs((left.minY - main.minY) - 30 * scale) < 0.01) // a little lower
        #expect(abs((portrait.minX - main.maxX) - 40 * scale) < 0.01) // the 40-point gap
        #expect(abs(top.maxY - main.minY) < 0.01) // Top sits on Main
        #expect(abs(portrait.height / portrait.width - 1920.0 / 1080) < 0.001)
        #expect(abs(left.width / main.width - 1680.0 / 1920) < 0.001)
        for rect in r.values { #expect(CGRect(origin: .zero, size: area).contains(rect)) }
        // Margins and the label row are kept free.
        let labelled = DisplayMapLayout.place(Self.four, in: area)
        let union = labelled.values.reduce(CGRect.null) { $0.union($1) }
        #expect(union.minX >= 16 - 0.01 && union.minY >= 16 - 0.01 && union.maxY <= area.height - 16 - 18 + 0.01)
        #expect(DisplayMapLayout.place([], in: area).isEmpty)
        #expect(DisplayMapLayout.place(Self.four, in: CGSize(width: 20, height: 20)).isEmpty)
    }

    @Test func hitTest() throws {
        let r = DisplayMapLayout.place(Self.four, in: CGSize(width: 669, height: 376), labelHeight: 0)
        for (id, rect) in r {
            #expect(DisplayMapLayout.hitTest(CGPoint(x: rect.midX, y: rect.midY), in: r) == id)
        }
        let main = try #require(r[1]), portrait = try #require(r[3])
        #expect(DisplayMapLayout.hitTest(CGPoint(x: (main.maxX + portrait.minX) / 2, y: main.midY), in: r) == nil)
        #expect(DisplayMapLayout.hitTest(CGPoint(x: -10, y: -10), in: r) == nil)
        #expect(DisplayMapLayout.hitTest(.zero, in: [:]) == nil)
        // A shared edge resolves to the lower id, so the answer never flips.
        let shared = [UInt32(7): CGRect(x: 0, y: 0, width: 10, height: 10), 5: CGRect(x: 0, y: 0, width: 10, height: 10)]
        #expect(DisplayMapLayout.hitTest(CGPoint(x: 5, y: 5), in: shared) == 5)
    }

    // MARK: Screens

    @Test func screenBasics() {
        #expect(Self.four[1].middle == (-840, 555))
        #expect(Self.four[3].middle == (960, -540))
        #expect(ScreenInfo(id: 7, name: "", frame: .zero, isMain: false).name == "Screen 7")
        #expect(ScreenInfo(id: 7, name: "", frame: .zero, isMain: false, pixelsPerPoint100: 0).pixelsPerPoint == 0.01)
    }

    @Test func rememberedScreenPerHostFingerprint() throws {
        let suite = "darko.tests.screens.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        RememberedScreen(Self.four[2]).store(fingerprint: hostFP.uppercased(), in: defaults)
        #expect(RememberedScreen.storageKey(fingerprint: " " + hostFP) == "darko.screen.\(hostFP)")
        #expect(RememberedScreen.stored(fingerprint: otherFP, in: defaults) == nil)
        let stored = RememberedScreen.stored(fingerprint: hostFP, in: defaults)
        #expect(RememberedScreen.resolve(stored, in: Self.four)?.id == 3)
        // Renumbered after a restart: found by name and place.
        let renumbered = Self.four.map { ScreenInfo(id: $0.id + 10, name: $0.name, frame: $0.frame, isMain: $0.isMain) }
        #expect(RememberedScreen.resolve(stored, in: renumbered)?.id == 13)
        // Moved: found by name.
        let moved = [main, ScreenInfo(id: 9, name: "Portrait", frame: CGRect(x: 1920, y: 0, width: 1080, height: 1920),
                                      isMain: false)]
        #expect(RememberedScreen.resolve(stored, in: moved)?.id == 9)
        // Gone: main; nothing remembered: main; no main: the first.
        #expect(RememberedScreen.resolve(stored, in: [Self.four[0], Self.four[1]])?.id == 1)
        #expect(RememberedScreen.resolve(nil, in: Self.four)?.id == 1)
        #expect(RememberedScreen.resolve(nil, in: [Self.four[1], Self.four[3]])?.id == 2)
        #expect(RememberedScreen.resolve(nil, in: []) == nil)
    }
}
