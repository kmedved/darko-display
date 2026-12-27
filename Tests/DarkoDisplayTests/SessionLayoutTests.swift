// darko-display (MIT). The session's layouts at the Duo's, the iPhone's and the iPad's sizes: what
// sits where relative to the fold, the cover's freeze, and the size of every target.
import DarkoCore
@testable import DarkoDisplay
import DuoDerived
import GlassActCore
import SillPosture
import SwiftUI
import Testing
import UIKit

@MainActor
@Suite("Session layouts", .serialized)
struct SessionLayoutTests {
    // MARK: The live picture

    @Test("One canvas lives through every layout, always in the window, and goes with the session")
    func theCanvasLivesThroughEveryLayout() async throws {
        let (model, presentation) = Fixtures.session(layout: .duoFlatLandscape)
        model.setLocked(false)
        model.host = "192.0.2.1"
        model.connect()
        let controller = try #require(model.controller)
        model.phase = .inSession
        controller.onGeometryChanged?(TileGrid(width: 1920, height: 1080))
        let r = Rendered(SessionContainer(presentation: presentation), size: Fixtures.laptopSize)
        defer { r.close() }
        await r.settle()
        let canvas = try #require(presentation.canvas)
        #expect(canvas.window === r.window)

        for layout: ClientLayout in [.duoLaptop(fold: Fixtures.laptopFold), .duoCover, .duoFlatPortrait, .phonePortrait,
                                     .phoneLandscape, .duoBook(fold: Fixtures.bookFold), .pad] {
            presentation.layoutChanged(to: layout)
            await r.settle()
            #expect(presentation.canvas === canvas, "\(layout)")
            #expect(canvas.window === r.window && canvas.bounds.width > 0 && canvas.bounds.height > 0, "\(layout)")
        }

        model.disconnect()
        await r.settle()
        #expect(presentation.canvas == nil && canvas.superview == nil)
    }

    // MARK: The Duo half open

    @Test("Laptop: the picture above the fold, the deck below it, nothing interactive in it")
    func laptopKeepsTheFoldClear() async throws {
        let fold = Fixtures.laptopFold
        let (_, presentation) = Fixtures.session(layout: .duoLaptop(fold: fold))
        let r = Rendered(SessionContainer(presentation: presentation, canvasOverride: Fixtures.canvas),
                         size: Fixtures.laptopSize)
        defer { r.close() }
        await r.settle()
        let probes = r.probes

        let picture = try #require(r.probe("darko.picture"), "probes: \(probes)")
        #expect(picture.frame.maxY <= fold.minY + 0.5)
        #expect(picture.frame.height > 0)

        for id in ["darko.trackpad", "darko.clickColumn", "darko.band"] {
            let p = try #require(r.probe(id), "\(id) missing; probes: \(probes)")
            #expect(p.frame.minY >= fold.maxY - 0.5, "\(id) at \(p.frame) is above the fold's bottom")
        }
        let controls = probes.filter { $0.id.hasPrefix("darko.control.") }
        #expect(!controls.isEmpty, "probes: \(probes)")
        for c in controls {
            #expect(c.frame.minY >= fold.maxY - 0.5, "\(c.id) at \(c.frame) is not below the fold")
        }
        for p in probes where p.interactive {
            #expect(!p.frame.overlaps(fold), "\(p.id) at \(p.frame) overlaps the fold \(fold)")
        }
        for p in probes where p.interactive && p.id != "darko.picture" {
            #expect(p.frame.width >= 44 - 0.5 && p.frame.height >= 44 - 0.5, "\(p.id) is \(p.frame.size)")
        }
    }

    @Test("Book: every control clears the fold, one capsule per page")
    func bookControlsClearTheFold() async throws {
        let fold = Fixtures.bookFold
        let (_, presentation) = Fixtures.session(layout: .duoBook(fold: fold))
        let r = Rendered(SessionContainer(presentation: presentation, canvasOverride: Fixtures.canvas),
                         size: Fixtures.bookSize)
        defer { r.close() }
        await r.settle()
        let controls = r.probes.filter { $0.id.hasPrefix("darko.control.") }
        #expect(controls.count >= 6, "probes: \(r.probes)")
        for c in controls {
            #expect(!c.frame.overlaps(fold), "\(c.id) at \(c.frame) overlaps the fold \(fold)")
            #expect(c.frame.width >= 44 - 0.5 && c.frame.height >= 44 - 0.5, "\(c.id) is \(c.frame.size)")
        }
        #expect(controls.contains { $0.frame.maxX <= fold.minX }, "nothing on the left page")
        #expect(controls.contains { $0.frame.minX >= fold.maxX }, "nothing on the right page")
    }

    // MARK: The cover

    @Test("Cover: the strip shows, and no geometry is asked for")
    func coverFreezesGeometry() async throws {
        let (model, presentation) = Fixtures.session(layout: .duoCover)
        let r = Rendered(SessionContainer(presentation: presentation, canvasOverride: Fixtures.canvas),
                         size: Fixtures.coverSize)
        defer { r.close() }
        await r.settle()

        let strip = try #require(r.probe("darko.coverStrip"), "probes: \(r.probes)")
        let display = CGRect(origin: .zero, size: Fixtures.coverSize)
        #expect(strip.frame.width >= 44 && strip.frame.height >= 44)
        #expect(display.contains(strip.frame), "strip at \(strip.frame)")
        #expect(presentation.coverGeometry.display == Fixtures.coverSize)

        // Frozen: nothing to send, whatever the pane does.
        #expect(model.geometryFrozen)
        #expect(model.currentGeometryRequest == nil)
        model.paneSettled(CGSize(width: 300, height: 300))
        #expect(model.geometryGuard.lastSent == nil)

        // Unfolding restores the inner presentation and lifts the freeze.
        presentation.layoutChanged(to: .duoFlatPortrait)
        #expect(!model.geometryFrozen)
        #expect(model.currentGeometryRequest != nil)
    }

    @Test("Folding shut freezes geometry and releases held input")
    func foldingShutFreezes() async throws {
        let (model, presentation) = Fixtures.session(layout: .duoLaptop(fold: Fixtures.laptopFold))
        #expect(!model.geometryFrozen)
        // A click button held on the deck and ⌘ latched on the band, all going to the Mac.
        let sink = RecordingSink()
        model.inputGate.open(to: sink)
        presentation.trackpad.setCanvas(width: 1920, height: 1080)
        presentation.trackpad.hostPointer(x: 960, y: 540)
        presentation.trackpad.pressButton(0, time: 1)
        presentation.keyboard.tapModifier(.command)
        #expect(presentation.trackpad.heldButtons == [0])
        #expect(presentation.keyboard.latch(of: .command) != .off)
        #expect(sink.buttonDowns.count == 1)

        presentation.layoutChanged(to: .duoCover)
        // Nothing stays down on a Mac the user can no longer reach: the button goes up, the latch goes.
        #expect(presentation.trackpad.heldButtons.isEmpty)
        #expect(presentation.keyboard.latch(of: .command) == .off)
        #expect(sink.events.contains { $0.kind == InputKind.buttonUp }, "\(sink.events)")
        #expect(model.geometryFrozen)
        #expect(model.currentGeometryRequest == nil)
        presentation.layoutChanged(to: .duoLaptop(fold: Fixtures.laptopFold))
        #expect(!model.geometryFrozen)
    }

    // MARK: Phone and pad

    @Test("Phone portrait: the picture is aspect-fit and every target is at least 44 pt")
    func phonePortraitTargets() async throws {
        let (model, presentation) = Fixtures.session(layout: .phonePortrait)
        #expect(model.view == .fit)
        let r = Rendered(SessionContainer(presentation: presentation, canvasOverride: Fixtures.canvas),
                         size: Fixtures.phonePortraitSize)
        defer { r.close() }
        await r.settle()
        try expectAspectFit(r, width: Fixtures.phonePortraitSize.width)
        for id in ["darko.trackpad", "darko.clickColumn", "darko.band"] {
            #expect(r.probe(id) != nil, "\(id) missing; probes: \(r.probes)")
        }
        try expectTargets(r)
    }

    @Test("Phone portrait: the controls sit below the status bar, the deck above the home indicator")
    func phonePortraitClearsTheStatusBar() async throws {
        let (_, presentation) = Fixtures.session(layout: .phonePortrait)
        // An iPhone's status bar with the Dynamic Island (59 pt), and its home indicator (34 pt).
        let r = Rendered(SessionContainer(presentation: presentation, canvasOverride: Fixtures.canvas),
                         size: Fixtures.phonePortraitSize,
                         safeArea: UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0))
        defer { r.close() }
        await r.settle()
        let insets = r.host.view.safeAreaInsets
        #expect(insets.top >= 59, "safe area \(insets)")

        let controls = r.probes.filter { $0.id.hasPrefix("darko.control.") }
        #expect(!controls.isEmpty, "probes: \(r.probes)")
        for c in controls {
            #expect(c.frame.minY >= insets.top - 0.5, "\(c.id) at \(c.frame) is under the status bar (\(insets.top) pt)")
        }
        let picture = try #require(r.probe("darko.picture"), "probes: \(r.probes)")
        #expect(picture.frame.minY >= insets.top - 0.5, "picture at \(picture.frame)")
        let bottom = Fixtures.phonePortraitSize.height - insets.bottom
        for id in ["darko.trackpad", "darko.clickColumn", "darko.band"] {
            let p = try #require(r.probe(id), "\(id) missing; probes: \(r.probes)")
            #expect(p.frame.maxY <= bottom + 0.5, "\(id) at \(p.frame) is under the home indicator")
        }
        try expectTargets(r)
    }

    @Test("The safe-area insets come from the frames, and a reader's report never lowers them")
    func safeAreaInsetsFromFrames() {
        let full = CGRect(x: 0, y: 0, width: 402, height: 874)
        let safe = CGRect(x: 0, y: 62, width: 402, height: 874 - 62 - 34)
        let e = SessionContainer.insets(safe: safe, full: full, reported: [EdgeInsets()])
        #expect(e.top == 62 && e.bottom == 34 && e.leading == 0 && e.trailing == 0)
        // A full-screen reader reports none; one that does report counts.
        let reported = SessionContainer.insets(safe: full, full: full,
                                               reported: [EdgeInsets(top: 59, leading: 0, bottom: 34, trailing: 0)])
        #expect(reported.top == 59 && reported.bottom == 34)
    }

    @Test("iPad: the picture is aspect-fit and every target is at least 44 pt")
    func padTargets() async throws {
        let (_, presentation) = Fixtures.session(layout: .pad)
        let r = Rendered(SessionContainer(presentation: presentation, canvasOverride: Fixtures.canvas),
                         size: Fixtures.padSize)
        defer { r.close() }
        await r.settle()
        let picture = try expectAspectFit(r, width: Fixtures.padSize.width)
        // The whole width, centred vertically.
        #expect(abs(picture.width - Fixtures.padSize.width) <= 1)
        #expect(abs(picture.midY - Fixtures.padSize.height / 2) <= 1)
        #expect(r.probe("darko.trackpad") == nil)
        try expectTargets(r)
    }

    @Test("iPad: Hide Controls puts the capsule away for a 44 pt pill in the corner, which brings it back")
    func padHidesTheControls() async throws {
        let (_, presentation) = Fixtures.session(layout: .pad)
        // Under the tests the capsule never hides by itself (UI tests and layout tests look for it).
        #expect(!presentation.controlsAutoHide.enabled)
        let r = Rendered(SessionContainer(presentation: presentation, canvasOverride: Fixtures.canvas),
                         size: Fixtures.padSize)
        defer { r.close() }
        await r.settle()
        let hide = try #require(r.probe("darko.control.hideControls"), "probes: \(r.probes)")
        #expect(hide.frame.width >= 44 - 0.5 && hide.frame.height >= 44 - 0.5)
        #expect(r.probe("darko.control.showControls") == nil)

        presentation.controlsAutoHide.hideNow()
        for _ in 0..<25 where r.probe("darko.control.source") != nil || r.probe("darko.control.showControls") == nil {
            await r.settle(1)
        }
        #expect(r.probe("darko.control.source") == nil, "probes: \(r.probes)")
        let pill = try #require(r.probe("darko.control.showControls"), "probes: \(r.probes)")
        #expect(pill.frame.width >= 44 - 0.5 && pill.frame.height >= 44 - 0.5)
        #expect(pill.frame.maxX <= Fixtures.padSize.width + 0.5 && pill.frame.minY >= -0.5)
        #expect(pill.frame.midX > Fixtures.padSize.width / 2, "at the top corner: \(pill.frame)")

        presentation.controlsAutoHide.show()
        for _ in 0..<25 where r.probe("darko.control.showControls") != nil || r.probe("darko.control.source") == nil {
            await r.settle(1)
        }
        #expect(r.probe("darko.control.source") != nil)
        #expect(r.probe("darko.control.showControls") == nil)
    }

    @discardableResult
    private func expectAspectFit<C: View>(_ r: Rendered<C>, width: CGFloat) throws -> CGRect {
        let picture = try #require(r.probe("darko.picture"), "probes: \(r.probes)").frame
        let aspect = Fixtures.canvas.width / Fixtures.canvas.height
        #expect(abs(picture.width / picture.height - aspect) < 0.01, "picture \(picture)")
        #expect(abs(picture.width - width) <= 1 || picture.width < width, "picture \(picture)")
        #expect(picture.minX >= -0.5 && picture.maxX <= width + 0.5, "picture \(picture)")
        return picture
    }

    private func expectTargets<C: View>(_ r: Rendered<C>) throws {
        let targets = r.probes.filter { $0.interactive && $0.id != "darko.picture" }
        #expect(targets.count >= 8, "probes: \(r.probes)")
        for t in targets {
            #expect(t.frame.width >= 44 - 0.5 && t.frame.height >= 44 - 0.5, "\(t.id) is \(t.frame.size)")
        }
    }
}
