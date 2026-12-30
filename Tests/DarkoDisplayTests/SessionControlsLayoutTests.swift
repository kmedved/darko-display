// darko-display (MIT). Single Window's switcher, the 2× button, the left-handed deck, Stop Agent and Compose & Send:
// where each sits in every layout, and what the session model does with them.
import DarkoCore
@testable import DarkoDisplay
import DuoDerived
import GlassActCore
import GlassActWire
import SwiftUI
import Testing
import UIKit

@MainActor
@Suite("Session controls", .serialized)
struct SessionControlsLayoutTests {
    private static let layouts: [(layout: ClientLayout, size: CGSize)] = [
        (.phonePortrait, Fixtures.phonePortraitSize), (.pad, Fixtures.padSize),
        (.duoLaptop(fold: Fixtures.laptopFold), Fixtures.laptopSize), (.duoBook(fold: Fixtures.bookFold), Fixtures.bookSize),
    ]

    /// A Host that offers every session control.
    private static let host = SessionModel.FakeHost(features: [.agentControl, .appLaunch, .humanText])

    private func render(_ presentation: SessionPresentationModel, _ size: CGSize) async
        -> Rendered<SessionContainer> {
        let r = Rendered(SessionContainer(presentation: presentation, canvasOverride: Fixtures.canvas), size: size)
        await r.settle()
        return r
    }

    /// Every one of `ids` shows, is a 44 pt target, lies on the display and keeps clear of the layout's fold.
    private func expectTargets<C: View>(_ ids: [String], in r: Rendered<C>, layout: ClientLayout, size: CGSize) {
        let fold: CGRect? = switch layout {
        case let .duoLaptop(fold), let .duoBook(fold): fold
        default: nil
        }
        for id in ids {
            guard let p = r.probe(id) else {
                Issue.record("\(id) missing in \(layout.kind); probes: \(r.probes)")
                continue
            }
            #expect(p.frame.width >= 44 - 0.5 && p.frame.height >= 44 - 0.5, "\(id) is \(p.frame.size) in \(layout.kind)")
            #expect(CGRect(origin: .zero, size: size).insetBy(dx: -0.5, dy: -0.5).contains(p.frame),
                    "\(id) at \(p.frame) in \(layout.kind)")
            if let fold { #expect(!p.frame.overlaps(fold), "\(id) at \(p.frame) overlaps the fold in \(layout.kind)") }
        }
    }

    // MARK: The deck

    @Test("Left-handed: the click buttons and the mic change sides, in the phone's deck and the laptop pose's")
    func leftHandedDeckFlips() async throws {
        for (layout, size) in Self.layouts where layout == .phonePortrait || layout.isLaptop {
            let rig = Fixtures.rig("leftHanded\(layout.kind)")
            #expect(!rig.model.leftHandedDeck)
            rig.model.applyFake(host: Self.host)
            let presentation = SessionPresentationModel(model: rig.model, layout: layout)
            let r = await render(presentation, size)
            defer { r.close() }
            let ids = ["darko.clickColumn", "darko.trackpad", "darko.deckMic"]
            expectTargets(ids, in: r, layout: layout, size: size)
            var clicks = try #require(r.probe("darko.clickColumn")).frame, pad = try #require(r.probe("darko.trackpad")).frame
            var mic = try #require(r.probe("darko.deckMic")).frame
            #expect(clicks.maxX <= pad.minX && abs(mic.maxX - pad.maxX) <= 1 && abs(mic.minY - pad.minY) <= 1)

            rig.model.leftHandedDeck = true
            await r.settle()
            expectTargets(ids, in: r, layout: layout, size: size)
            clicks = try #require(r.probe("darko.clickColumn")).frame
            pad = try #require(r.probe("darko.trackpad")).frame
            mic = try #require(r.probe("darko.deckMic")).frame
            #expect(clicks.minX > pad.minX && pad.maxX <= clicks.minX)
            #expect(abs(mic.minX - pad.minX) <= 1 && abs(mic.minY - pad.minY) <= 1)
            #expect(rig.defaults.bool(forKey: SessionModel.leftHandedDeckKey), "kept")
        }
    }

    @Test("No mic and no Compose on a Host that takes no composed text")
    func composeNeedsTheHost() async throws {
        let (_, presentation) = Fixtures.session(layout: .phonePortrait)
        let r = await render(presentation, Fixtures.phonePortraitSize)
        defer { r.close() }
        #expect(r.probe("darko.trackpad") != nil && r.probe("darko.deckMic") == nil)
        #expect(r.probe("darko.control.compose") == nil)
        #expect(r.probe("darko.control.zoom") != nil, "the 2× button is the picture's own")
    }

    // MARK: Single Window

    @Test("The switcher shows while a window is shared: Home, previous, next and the 2× button, all clear of the fold")
    func switcherInEveryLayout() async throws {
        for (layout, size) in Self.layouts {
            let (model, presentation) = Fixtures.session(layout: layout, name: "switcher\(layout.kind)")
            let r = await render(presentation, size)
            defer { r.close() }
            #expect(r.probe("darko.windowSwitcher") == nil, "a display is shared")
            let before = try #require(r.probe("darko.pictureSlot")).frame

            model.applyFake(windows: [(1, "Notes"), (2, "Safari"), (3, "Mail")])
            await r.settle()
            expectTargets(["darko.windowSwitcher", "darko.control.home", "darko.control.prevWindow",
                           "darko.control.nextWindow", "darko.control.windowName", "darko.control.zoom"],
                          in: r, layout: layout, size: size)
            let bar = try #require(r.probe("darko.windowSwitcher")).frame
            let picture = try #require(r.probe("darko.pictureSlot")).frame
            if layout == .phonePortrait {
                let deck = try #require(r.probe("darko.trackpad")).frame
                #expect(bar.minY >= picture.maxY - 0.5 && bar.maxY <= deck.minY + 0.5, "a row of its own")
                #expect(picture.height < before.height)
            } else if layout.isLaptop {
                #expect(bar.minY >= Fixtures.laptopFold.maxY && picture == before)
            } else {
                #expect(picture == before, "over the picture's foot")
                #expect(bar.midY > size.height / 2)
            }
        }
    }

    @Test("The laptop pose keeps a usable deck under the switcher and Compose & Send")
    func laptopDeckKeepsItsLeastHeight() async throws {
        let layout = ClientLayout.duoLaptop(fold: Fixtures.laptopFold)
        let (model, presentation) = Fixtures.session(layout: layout)
        model.applyFake(host: Self.host)
        model.applyFake(windows: [(1, "Notes"), (2, "Safari")])
        presentation.setComposing(true)
        let r = await render(presentation, Fixtures.laptopSize)
        defer { r.close() }
        expectTargets(["darko.compose.field", "darko.compose.send", "darko.windowSwitcher", "darko.clickColumn",
                       "darko.trackpad", "darko.band"], in: r, layout: layout, size: Fixtures.laptopSize)
        #expect(try #require(r.probe("darko.clickColumn")).frame.height >= ClickColumn.minHeight() - 0.5)
    }

    /// A session model with a dial's (unstarted) controller, in session.
    private func live(_ name: String, layout: ClientLayout) -> (SessionModel, SessionPresentationModel) {
        let (model, presentation) = Fixtures.session(layout: layout, name: name)
        model.setLocked(false)
        model.host = "192.0.2.7"
        model.connect()
        model.phase = .inSession
        return (model, presentation)
    }

    @Test("A file dragged onto the iPad picture is staged and offered to the session")
    func dropFileOnPicture() async throws {
        let (model, _) = live(#function, layout: .pad)
        defer { model.cancel() }
        model.applyFake(host: .init(features: [.fileDrop, .inputLease]))
        let file = URL.temporaryDirectory.appendingPathComponent("\(UUID()).txt")
        try Data("From Files".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let provider = try #require(NSItemProvider(contentsOf: file))
        let sender = model.fileDrop
        #expect(sender.sendDroppedFiles([provider]))
        #expect(sender.progress == .preparing)
        for _ in 0..<200 where sender.progress != nil { try await Task.sleep(for: .milliseconds(10)) }
        // This fixture has no network. Only after staging succeeds does sendFileOffer report the paused connection.
        guard case .notice(let message) = sender.receipts.first else {
            Issue.record("The file never reached the sender")
            return
        }
        #expect(message == "The connection paused. Send the file again.")
    }

    private static func window(_ id: UInt32, _ app: String) -> WireWindow {
        WireWindow(windowID: id, appName: app, title: "\(app) window", thumbFormat: WindowThumbFormat.none,
                   thumbWidth: 0, thumbHeight: 0, thumb: [])
    }

    @Test("Switching shuts input until the new window's picture, and a window closed meanwhile falls back")
    func switchingGuardsInput() throws {
        let (model, presentation) = live("switching", layout: .pad)
        defer { model.disconnect() }
        model.applyFake(windows: [(1, "Notes"), (2, "Safari"), (3, "Mail")])
        presentation.trackpad.setCanvas(width: 1920, height: 1080)
        model.inputGate.open(to: RecordingSink())
        presentation.trackpad.pressButton(0, time: 1)
        presentation.switchWindow(1)
        #expect(model.source == .window(id: 1) && model.sharedWindowApp == "Notes")
        #expect(presentation.trackpad.heldButtons.isEmpty, "nothing held goes along")
        #expect(!model.inputGate.isOpen && model.switcher.awaitingPictureForWindowID == 2)
        presentation.switchWindow(1)
        let grid = TileGrid(width: 1920, height: 1080)
        model.controller?.onGeometryChanged?(grid)
        model.controller?.onPictureReady?(grid)
        #expect(!model.inputGate.isOpen && model.switcher.awaitingPictureForWindowID == 3)
        // Mail has closed: the Mac answers with its windows and still shares Safari.
        model.applyFake(windowList: [Self.window(1, "Notes"), Self.window(2, "Safari")])
        #expect(model.source == .window(id: 2) && model.sharedWindowApp == "Safari")
        #expect(model.switcher.awaitingPictureForWindowID == nil && model.windowChoices == nil)
        #expect(model.inputGate.isOpen)
        #expect(model.picker.recents.map(\.id) == [2])
    }

    @Test("Home gives the window back and opens the picker; Cancel and Show Full Display return to the display")
    func homeGivesTheWindowBack() throws {
        for fullDisplay in [false, true] {
            let (model, _) = live("home\(fullDisplay)", layout: .pad)
            defer { model.disconnect() }
            model.chooseSource(.display(.physical(displayID: nil, sizing: .scaleToFit)))
            model.applyFake(windowList: [Self.window(1, "Notes"), Self.window(2, "Safari")])
            model.chooseSingleWindow()
            model.pickWindow(1)
            let grid = TileGrid(width: 1920, height: 1080)
            model.controller?.onGeometryChanged?(grid)
            model.controller?.onPictureReady?(grid)
            #expect(model.sharesWindow && model.switcher.currentID == 1)
            // The picker over a shared window: cancelled, the window stays.
            model.openWindowPicker()
            #expect(model.windowChoices?.count == 2)
            model.cancelWindowPicker()
            #expect(model.source == .window(id: 1) && model.windowChoices == nil)

            model.goHomeFromSingleWindow()
            #expect(!model.sharesWindow && model.switcher.currentID == nil && model.sharedWindowApp == nil)
            #expect(model.windowChoices?.count == 2 && model.picker.recents.map(\.id) == [1])
            if fullDisplay { model.showFullDisplay() } else { model.cancelWindowPicker() }
            #expect(model.source == .display(.physical(displayID: nil, sizing: .scaleToFit)) && model.windowChoices == nil)
        }
    }

    @Test("A window opens at 100 % of the pane on a phone, shown whole; leaving brings Follow Pointer back")
    func phoneWindowsFitThePane() throws {
        let (model, _) = live("paneFit", layout: .phonePortrait)
        defer { model.disconnect() }
        model.applyFake(windowAaCaps: DarkoWindowAaCaps(flags: [.accessibility]), state: nil, windowID: 9, app: "Mail")
        model.goHomeFromSingleWindow()
        model.showFullDisplay()
        model.chooseView(.followPointer)
        model.setWindowAa(nil)
        model.applyFake(windowList: [Self.window(1, "Notes"), Self.window(2, "Safari")])
        model.chooseSingleWindow()
        model.pickWindow(1)
        let grid = TileGrid(width: 1920, height: 1080)
        model.controller?.onGeometryChanged?(grid)
        model.controller?.onPictureReady?(grid)
        #expect(model.windowAa == 1.0 && model.view == .fit)
        #expect(model.windowPane == model.pane)
        // Between windows the person's own choice stands.
        model.setWindowAa(0.75)
        model.pickWindow(2)
        #expect(model.windowAa == 0.75 && model.view == .fit)
        model.goHomeFromSingleWindow()
        #expect(model.view == .followPointer)
    }

    @Test("On the cover a window is sized for the touchable area, and the display's geometry stays frozen")
    func coverWindowsFitTheTouchableArea() async throws {
        let (model, presentation) = live("coverFit", layout: .duoCover)
        defer { model.disconnect() }
        let touchable = CGRect(x: 0, y: 20, width: 372, height: 624)
        presentation.coverGeometryChanged(CoverGeometry(display: Fixtures.coverSize, touchable: touchable, keyboardTop: nil,
                                                        stripOnRight: true))
        #expect(model.windowPane == touchable.size)
        model.setWindowAa(nil)
        model.applyFake(windowList: [Self.window(1, "Notes")])
        model.chooseSingleWindow()
        model.pickWindow(1)
        let grid = TileGrid(width: 1920, height: 1080)
        model.controller?.onGeometryChanged?(grid)
        model.controller?.onPictureReady?(grid)
        #expect(model.windowAa == 1.0 && model.geometryFrozen && model.geometryGuard.lastSent == nil)
    }

    @Test("A launched app's window is the one shared; a launch without one says so and keeps the picker")
    func launchedWindowIsShared() async throws {
        let (model, _) = live("launch", layout: .pad)
        defer { model.disconnect() }
        model.chooseSingleWindow()
        model.applyFake(windowList: [Self.window(1, "Safari")])
        let notes = try #require(DarkoAppEntry(bundleID: "com.apple.Notes", name: "Notes"))
        model.launch(notes) // no Host behind this controller: nothing goes
        #expect(model.launchingApp == nil && model.launchProblem != nil)
        model.applyFake(launched: DarkoAppLaunchResult(token: 1, status: .ok, windowID: 5))
        #expect(!model.sharesWindow, "the send failed")
        let controller = try #require(model.controller)
        controller.queue.sync {
            let hello = DarkoExtMessage.extHello(DarkoExtHello(features: .appLaunch))
            controller.engine.onDarkoExtension?(hello.sub, hello.encodePayload())
        }
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        model.launch(notes)
        model.applyFake(launched: DarkoAppLaunchResult(token: 1, status: .ok, windowID: 5))
        #expect(!model.sharesWindow, "another launch's answer")
        model.applyFake(launched: DarkoAppLaunchResult(token: 2, status: .launchedNoWindow, appName: "Notes"))
        #expect(!model.sharesWindow && model.launchProblem?.contains("Notes") == true)
        model.launch(notes)
        let grid = TileGrid(width: 1920, height: 1080)
        controller.onGeometryChanged?(grid)
        model.applyFake(launched: DarkoAppLaunchResult(token: 3, status: .ok, windowID: 5, appName: "Notes",
                                                       windowTitle: "Ideas"))
        controller.onPictureReady?(grid)
        #expect(model.source == .window(id: 5) && model.sharedWindowApp == "Notes" && model.sharedWindowTitle == "Ideas")
        #expect(model.windowChoices == nil && model.switcher.currentID == 5 && model.picker.recents.map(\.id) == [5])
        model.pickWindow(1)
        controller.onGeometryChanged?(grid)
        controller.onPictureReady?(grid)
        model.pickWindow(5)
        #expect(model.switcher.awaitingPictureForWindowID == 5)
        controller.onGeometryChanged?(grid)
        controller.onPictureReady?(grid)
        // Chosen after the launch: the Mac shares that one, whatever it says of the launch.
        model.openWindowPicker()
        model.launch(notes)
        model.pickWindow(1)
        model.applyFake(launched: DarkoAppLaunchResult(token: 4, status: .ok, windowID: 7))
        controller.onGeometryChanged?(grid)
        controller.onPictureReady?(grid)
        #expect(model.source == .window(id: 1) && model.switcher.confirmedID == 1)
        // Cancelled here only: the Mac shares the window all the same, and this device says so.
        model.openWindowPicker()
        model.launch(notes)
        model.cancelWindowPicker()
        #expect(model.launchingApp == nil && model.source == .window(id: 1))
        controller.onGeometryChanged?(grid)
        model.applyFake(launched: DarkoAppLaunchResult(token: 5, status: .ok, windowID: 7, appName: "Notes"))
        controller.onPictureReady?(grid)
        #expect(model.source == .window(id: 7) && model.switcher.confirmedID == 7 && model.sharedWindowApp == "Notes")
    }

    // MARK: Stop Agent

    @Test("Stop Agent shows while an agent this person may stop drives, in every layout; stopped, a calm line")
    func stopAgentPill() async throws {
        let sizes = Self.layouts + [(.phoneLandscape, CGSize(width: 874, height: 402)), (.duoCover, Fixtures.coverSize)]
        for (layout, size) in sizes {
            let (model, presentation) = Fixtures.session(layout: layout, name: "agent\(layout.kind)")
            func show(_ flags: DarkoAgentFlags, _ r: Rendered<SessionContainer>) async {
                model.applyFake(host: .init(agentStatus: DarkoAgentStatus(flags: flags, label: "claude")))
                await r.settle(3)
            }
            let r = await render(presentation, size)
            defer { r.close() }
            #expect(r.probe("darko.stopAgent") == nil && r.probe("darko.agentPaused") == nil)
            await show([.active, .allowControl], r)
            #expect(r.probe("darko.stopAgent") == nil, "a View Only key can’t")
            await show([.active, .allowControl, .canStop], r)
            expectTargets(["darko.stopAgent"], in: r, layout: layout, size: size)
            let pill = try #require(r.probe("darko.stopAgent")).frame
            for p in r.probes where p.id.hasPrefix("darko.control.") {
                #expect(!pill.overlaps(p.frame), "\(p.id) at \(p.frame), the pill at \(pill) in \(layout.kind)")
            }
            model.controlAgent(.pause)
            await r.settle(3)
            #expect(model.agentStatus?.paused == true && r.probe("darko.stopAgent") == nil)
            expectTargets(["darko.agentPaused", "darko.resumeAgent"], in: r, layout: layout, size: size)
        }
    }

    // MARK: Compose & Send

    @Test("Compose & Send: 44 pt targets clear of the fold, opened by Compose or the deck's mic")
    func composeBarInEveryLayout() async throws {
        for (layout, size) in Self.layouts {
            let (model, presentation) = Fixtures.session(layout: layout, name: "compose\(layout.kind)")
            model.applyFake(host: Self.host)
            let r = await render(presentation, size)
            defer { r.close() }
            // (a narrow phone's controls scroll: it may start past the edge)
            #expect(try #require(r.probe("darko.control.compose")).frame.width >= 44 - 0.5)
            #expect(r.probe("darko.compose.field") == nil)
            presentation.deckMicTapped()
            for _ in 0 ..< 4 { await r.settle(4) }
            expectTargets(["darko.compose.field", "darko.compose.mic", "darko.compose.send", "darko.compose.close"], in: r,
                          layout: layout, size: size)
            #expect(presentation.composing && presentation.controlsCovered && model.dictation.state == .idle,
                    "the mic opens the field; Apple's dictation only when it is set to")
            presentation.setTyping(true)
            #expect(!presentation.composing, "one keyboard at a time")
        }
    }

    @Test("What was composed and sent is gone with the session and the app lock; a password field holds it back")
    func composeKeepsNothing() throws {
        let (model, presentation) = live("composeModel", layout: .phonePortrait)
        defer { model.disconnect() }
        model.applyFake(host: Self.host)
        presentation.setComposing(true)
        model.compose.draft = "Hello"
        #expect(model.sendComposed() && model.compose.draft.isEmpty && model.compose.history == ["Hello"])
        #expect(model.sendComposed() && model.compose.history == ["Hello"], "an empty Send is Return")

        var secure = Self.host
        secure.secureInput = true
        model.applyFake(host: secure)
        model.compose.draft = "next"
        #expect(model.composeDisabled == .secureField && !model.sendComposed() && model.compose.draft == "next")
        #expect(ComposeBar.notice(blocked: .secureField, failure: nil, dictation: nil)?.contains("password") == true)
        #expect(!model.sendComposed("Hello"), "nor one of the last again")

        model.setLocked(true)
        #expect(model.compose == ComposeTextState())
        model.setLocked(false)
        model.applyFake(host: Self.host)
        model.compose.draft = "again"
        #expect(model.sendComposed() && !model.compose.history.isEmpty)
        model.disconnect()
        #expect(model.compose == ComposeTextState())
    }
}
