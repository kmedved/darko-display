// darko-display (MIT). Milestone 2 in the iOS app: the relay library links, the first dial asks for exactly the
// session's picture pane (Carbon A.3), a scroll follows the finger 1:1 on a 2× display, the lock lets the screen sleep
// (Carbon B.7), edge crossing between the Mac's screens, the input lease's pause lifts what the deck holds, a saved
// Mac's next address is dialed at once on the first pass (Carbon #6), and the path is chosen again only when the
// network's interfaces change.
import CoreGraphics
import DarkoCore
@testable import DarkoDisplay
import DarkoRelay
import DarkoSync
import DuoDerived
import Foundation
import GlassActWire
import SwiftUI
import Testing
import UIKit

@MainActor
@Suite("Milestone 2", .serialized)
struct Milestone2Tests {
    static let fp = String(repeating: "cd", count: 32)
    static let lan = HostAddress(kind: .lan, host: "192.168.1.30")
    static let tailscale = HostAddress(kind: .tailscale, host: "100.101.102.104")

    // MARK: The relay

    @Test("DarkoRelay links: the ICE library reports its version")
    func relayLibraryLinks() {
        let version = darkoICEVersion()
        #expect(version.hasPrefix("DarkoICE"), "\(version)")
    }

    @Test("The path is chosen again only when the interfaces change while connected or dialing")
    func networkChangeNeedsNewPath() {
        let wifi = NetworkSnapshot(status: .satisfied, interfaces: [.wifi])
        let cellular = NetworkSnapshot(status: .satisfied, interfaces: [.cellular])
        let offline = NetworkSnapshot(status: .unsatisfied, interfaces: [])
        #expect(SessionModel.networkChangeNeedsNewPath(route: .direct(.lan), dialing: false, from: wifi, to: cellular))
        #expect(SessionModel.networkChangeNeedsNewPath(route: nil, dialing: true, from: wifi, to: cellular))
        #expect(!SessionModel.networkChangeNeedsNewPath(route: .relay, dialing: false, from: wifi, to: wifi))
        #expect(!SessionModel.networkChangeNeedsNewPath(route: nil, dialing: false, from: wifi, to: cellular))
        // Offline: nothing to dial until a network is back.
        #expect(!SessionModel.networkChangeNeedsNewPath(route: .relay, dialing: false, from: wifi, to: offline))
    }

    // MARK: The first dial's pane (Carbon A.3)

    @Test("The connect screen's pane estimate is the session's picture pane (iPhone, status bar and home indicator)")
    func estimatedPaneMatchesThePictureSlot() async throws {
        let (_, presentation) = Fixtures.session(layout: .phonePortrait)
        let r = Rendered(SessionContainer(presentation: presentation, canvasOverride: Fixtures.canvas),
                         size: Fixtures.phonePortraitSize,
                         safeArea: UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0))
        defer { r.close() }
        await r.settle()
        let slot = try #require(r.probe("darko.pictureSlot"), "probes: \(r.probes)")
        let i = r.host.view.safeAreaInsets
        let estimate = RootRouter.estimatedPane(layout: .phonePortrait, size: Fixtures.phonePortraitSize,
                                                insets: EdgeInsets(top: i.top, leading: i.left, bottom: i.bottom,
                                                                   trailing: i.right),
                                                showsDeck: presentation.showsDeck)
        #expect(abs(estimate.width - slot.frame.width) <= 1, "estimate \(estimate), slot \(slot.frame)")
        #expect(abs(estimate.height - slot.frame.height) <= 1, "estimate \(estimate), slot \(slot.frame)")
    }

    @Test("The pane estimate in the other layouts: the laptop's top half, the side column, the whole display")
    func estimatedPaneInOtherLayouts() {
        let laptop = RootRouter.estimatedPane(layout: .duoLaptop(fold: Fixtures.laptopFold),
                                              size: Fixtures.laptopSize)
        #expect(laptop == CGSize(width: Fixtures.laptopSize.width, height: Fixtures.laptopFold.minY))
        #expect(RootRouter.estimatedPane(layout: .pad, size: Fixtures.padSize) == Fixtures.padSize)
        let sideways = CGSize(width: 874, height: 402)
        let landscape = RootRouter.estimatedPane(layout: .phoneLandscape, size: sideways,
                                                 insets: EdgeInsets(top: 0, leading: 59, bottom: 21, trailing: 59))
        #expect(landscape.height == sideways.height)
        #expect(landscape.width == sideways.width - (SessionControls.barHeight + 12) - 59 - 59)
    }

    // MARK: Scrolling

    @Test("A scroll on a 2× display moves the Mac's content as far as the finger moved")
    func scrollFollowsTheFingerOnA2xDisplay() {
        let sink = RecordingSink()
        let touch = DirectTouchEngine(sink: sink)
        // Fit to Screen at 2 pixels per Mac point, the 2400-pixel picture shown 400 points wide (6 pixels a point).
        touch.setCanvas(width: 2400, height: 1600)
        touch.beginScroll(at: (1200, 800))
        let pixelsPerPoint: CGFloat = 2400 / 400
        touch.scroll(dx: 0, dy: CanvasView.scrollDelta(10, pixelsPerPoint: pixelsPerPoint, canvasPxPerMacPt: 2))
        let scrolls = sink.events.filter { $0.kind == InputKind.scrollPoints }
        // 10 points on this screen are 60 picture pixels, 30 Mac points: the content moves 10 points here.
        #expect(scrolls.map(\.b) == [30], "\(sink.events)")
        // A canvas with no ratio yet scrolls in picture pixels.
        #expect(CanvasView.scrollDelta(10, pixelsPerPoint: 3, canvasPxPerMacPt: 0) == 30)
    }

    @Test("Wave 13B: the touch's and the deck's kind 8 is Glass Act's PhasedScroll, bit for bit")
    func phasedScrollMatchesGlassActWire() {
        #expect(InputKind.phasedScroll == GlassActWire.PhasedScroll.kind)
        #expect(DuoDerived.ScrollPhase.allCases.map(\.rawValue) == WireScrollPhase.allCases.map(\.rawValue))
        #expect(DuoDerived.MomentumPhase.allCases.map(\.rawValue) == WireMomentumPhase.allCases.map(\.rawValue))
        let deltas: [(Int16, Int16)] = [(0, 0), (1, 2), (-1, -2), (.max, .min), (.min, .max), (-300, 4567)]
        for (phase, wirePhase) in zip(DuoDerived.ScrollPhase.allCases, WireScrollPhase.allCases) {
            for (momentum, wireMomentum) in zip(DuoDerived.MomentumPhase.allCases, WireMomentumPhase.allCases) {
                for (dx, dy) in deltas {
                    let ours = DuoDerived.PhasedScroll(dx: dx, dy: dy, phase: phase, momentum: momentum)
                    let wire = GlassActWire.PhasedScroll(dx: dx, dy: dy, phase: wirePhase, momentum: wireMomentum)
                    #expect(ours.a == Int(wire.a) && ours.b == Int(wire.b), "\(ours) \(wire)")
                    // As the Host reads what the session sends (`ViewerController` clamps to Int32, a no-op here).
                    #expect(GlassActWire.PhasedScroll(a: Int32(ours.a), b: Int32(ours.b)) == wire)
                }
            }
        }
        // The touch engine's gesture, end to end, decodes on the Host as began → changed → ended → the glide's.
        let sink = RecordingSink()
        let touch = DirectTouchEngine(sink: sink)
        touch.sendsScrollPhases = true
        touch.beginScroll(at: (10, 20))
        touch.scroll(dx: 3, dy: -4)
        touch.scroll(dx: 1, dy: 0)
        touch.endScroll()
        touch.glide(dx: 0, dy: 6)
        touch.endGlide()
        let decoded = sink.events.filter { $0.kind == GlassActWire.PhasedScroll.kind }
            .map { GlassActWire.PhasedScroll(a: Int32($0.a), b: Int32($0.b)) }
        #expect(decoded == [
            GlassActWire.PhasedScroll(dx: 3, dy: -4, phase: .began, momentum: .none),
            GlassActWire.PhasedScroll(dx: 1, dy: 0, phase: .changed, momentum: .none),
            GlassActWire.PhasedScroll(dx: 0, dy: 0, phase: .ended, momentum: .none),
            GlassActWire.PhasedScroll(dx: 0, dy: 6, phase: .none, momentum: .began),
            GlassActWire.PhasedScroll(dx: 0, dy: 0, phase: .none, momentum: .ended),
        ])
        var host = ScrollGestureState()
        decoded.forEach { host.note($0) }
        #expect(!host.isOpen, "nothing left open on the Mac")
    }

    // MARK: Keeping awake (Carbon B.7)

    @Test("Behind the lock the screen may sleep: a return past the relock, in the app's order (the lock first)")
    func lockLetsTheScreenSleep() {
        let suite = "darko.tests.m2.lockLetsTheScreenSleep"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        var now = Date(timeIntervalSinceReferenceDate: 2_000_000)
        let lock = AppLock(defaults: defaults, authenticator: RefusingAuthenticator(), now: { now },
                           passedForPicture: true)
        #expect(lock.required)
        #expect(!lock.locked)
        let shared = SharedAppLock(lock: lock)
        shared.requestMenuRebuild = {}
        // The production window: the shared lock, then its session, fed by `WindowState` as `SessionWindow` feeds it.
        let state = WindowState(directory: HostDirectoryModel(backend: nil), appLock: shared,
                                makeModel: { _ in Fixtures.model("lockLetsTheScreenSleep") })
        let model = state.model
        defer { state.closed() }
        state.opened(phase: .active)
        model.setLocked(lock.locked) // RootRouter's first report of the lock (its `initial` onChange)
        #expect(!model.locked)
        model.holdsAwake = true
        #expect(UIApplication.shared.isIdleTimerDisabled)

        // Home, past the relock, and back: the scene's phases in their order, each heard by the lock first, so the
        // session comes back already locked.
        state.scenePhaseChanged(from: .active, to: .inactive)
        state.scenePhaseChanged(from: .inactive, to: .background)
        #expect(lock.backgroundedAt != nil)
        now += RelockInterval.default.seconds + 1
        state.scenePhaseChanged(from: .background, to: .inactive)
        state.scenePhaseChanged(from: .inactive, to: .active)
        #expect(lock.locked)
        #expect(model.locked)
        #expect(!model.holdsAwake)
        #expect(!UIApplication.shared.isIdleTimerDisabled)
        #expect(!model.inputGate.isOpen)

        // Opening with no picture doesn't keep it awake again (RootRouter forwards the lock's opening).
        model.setLocked(false)
        #expect(!model.holdsAwake)
    }

    // MARK: The Mac's screens

    @Test("All Screens stops refreshing behind the app lock, and starts again as it opens while still open")
    func overviewRefreshStopsBehindTheLock() async {
        let model = Fixtures.model()
        model.setLocked(false)
        let screens = model.multiScreen
        screens.displayListArrived([
            WireDisplay(displayID: 1, name: "Built-in", x: 0, y: 0, width: 1512, height: 982, pixelsPerPoint100: 200,
                        isMain: true, isShown: true),
            WireDisplay(displayID: 2, name: "Studio Display", x: 1512, y: 0, width: 2560, height: 1440,
                        isMain: false, isShown: false),
        ])
        var requests = 0, cancels = 0, lists = 0
        screens.supportsOverview = { true }
        screens.requestOverview = { _ in
            requests += 1
            return true
        }
        screens.cancelOverview = { cancels += 1 }
        screens.selectDisplay = { id, _ in
            if id == 0 { lists += 1 }
            return true
        }

        screens.openOverview()
        #expect(screens.refreshing)
        #expect(lists == 1)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(requests == 1, "the first snapshot at once")

        // Locked: the refresh stops and the Mac's outstanding snapshot is cancelled; All Screens stays open beneath.
        model.setLocked(true)
        #expect(screens.appLocked)
        #expect(!screens.refreshing)
        #expect(cancels == 1)
        #expect(screens.showsOverview)
        let asked = requests
        try? await Task.sleep(for: .milliseconds(100))
        #expect(requests == asked)

        // Open again, All Screens still up: the list and the snapshots again.
        model.setLocked(false)
        #expect(!screens.appLocked)
        #expect(screens.refreshing)
        #expect(lists == 2)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(requests == asked + 1)

        // Closed behind the lock: nothing starts as it opens. Opened behind it: nothing until it opens.
        model.setLocked(true)
        screens.closeOverview()
        model.setLocked(false)
        #expect(!screens.refreshing)
        model.setLocked(true)
        screens.openOverview()
        #expect(screens.showsOverview)
        #expect(!screens.refreshing)
        model.setLocked(false)
        #expect(screens.refreshing)
        screens.closeOverview()
        #expect(!screens.refreshing)
    }

    @Test("The screen list leaves out the stage display and keeps the Mac's arrangement")
    func screensFromTheDisplayList() {
        let displays = [
            WireDisplay(displayID: 1, name: "Built-in", x: 0, y: 0, width: 1512, height: 982, pixelsPerPoint100: 200,
                        isMain: true, isShown: true),
            WireDisplay(displayID: 2, name: "Studio Display", x: 1512, y: -200, width: 2560, height: 1440,
                        isMain: false, isShown: false),
            WireDisplay(displayID: 9, name: "Darko Stage", x: 5000, y: 0, width: 1280, height: 800,
                        isMain: false, isShown: false),
        ]
        let screens = MultiScreenModel.screens(from: displays, stageDisplayID: 9)
        #expect(screens.map(\.id) == [1, 2])
        #expect(screens[1].frame == CGRect(x: 1512, y: -200, width: 2560, height: 1440))
        #expect(screens[0].isMain && screens[0].isShown && screens[0].pixelsPerPoint100 == 200)
        #expect(MultiScreenModel.screens(from: displays, stageDisplayID: 0).count == 3)
    }

    @Test("Edge crossing: a push past the right edge shows the screen there, and the deck carries on")
    func edgeCrossing() async throws {
        let multi = MultiScreenModel()
        multi.fake(displays: 2)
        #expect(multi.offersAllScreens)
        multi.edgeCrossingAvailable = { true }
        let sink = RecordingSink()
        let pad = TrackpadEngine(sink: sink)
        pad.setCanvas(width: 3840, height: 2160)
        pad.onPushPastEdge = { [weak multi] x, y, w, h in
            multi?.pushPastEdge(x: x, y: y, width: w, height: h) ?? false
        }
        multi.onSwitchEnded = { [weak pad] point in pad?.switchEnded(at: point) }
        var slides: [(dx: Int, dy: Int)] = []
        multi.onCrossingSlide = { dx, dy in slides.append((dx, dy)) }

        // The left edge of the first screen is a wall: nothing is asked for.
        pad.adopt(x: 5, y: 1000)
        pad.move(dx: -200, dy: 0, dt: 0.05)
        #expect(!pad.switching && !multi.crossing)

        // Its right edge touches the second screen.
        pad.adopt(x: 3830, y: 1000)
        pad.move(dx: 200, dy: 0, dt: 0.05)
        #expect(pad.switching)
        #expect(multi.crossing)
        try await Task.sleep(for: .milliseconds(150))
        #expect(multi.shownScreenID == 2)
        #expect(!multi.crossing)
        #expect(!pad.switching, "the deck carries on once the Host has answered")
        #expect(slides.count == 1 && slides.first?.dx == 1 && slides.first?.dy == 0)
    }

    // MARK: The input lease

    @Test("The input lease's pause lifts the deck's buttons and the band's modifiers")
    func leasePauseReleasesHeldInput() {
        let (model, presentation) = Fixtures.session(layout: .phonePortrait)
        let sink = RecordingSink()
        model.inputGate.open(to: sink)
        defer { model.inputGate.close() }
        let pad = presentation.trackpad
        pad.setCanvas(width: 1600, height: 1000)
        pad.hostPointer(x: 300, y: 300)
        pad.pressButton(0, time: 1)
        presentation.keyboard.tapModifier(.command)
        #expect(pad.heldButtons == [0])
        #expect(presentation.keyboard.latch(of: .command) != .off)

        model.darko.onInputLeasePaused?(.leaseExpired)
        #expect(pad.heldButtons.isEmpty)
        #expect(presentation.keyboard.latch(of: .command) == .off)
        #expect(sink.events.contains { $0.kind == InputKind.buttonUp }, "\(sink.events)")
    }

    // MARK: Saved addresses (Carbon #6)

    @Test("A saved Mac's next address is dialed at once on the first pass, without spending a redial")
    func firstPassRotatesAtOnce() async throws {
        let model = Fixtures.model()
        model.setLocked(false)
        var hosts: [String] = []
        model.dialHook = { host, _ in
            hosts.append(host)
            return true
        }
        model.connect(to: HostRecordV1(fp: Self.fp, name: "Studio", addrs: [Self.lan, Self.tailscale],
                                       editedAt: Date()))
        #expect(hosts == [Self.lan.host])
        model.dialFailed(code: nil, presentedKey: nil, wasInSession: false, reason: "timed out")
        try await Task.sleep(for: .milliseconds(150))
        #expect(hosts == [Self.lan.host, Self.tailscale.host], "the Tailscale address at once, not after a back-off")
        #expect(model.reconnectAttempts == 0)

        // A full pass found nothing: from here the redials back off.
        model.dialFailed(code: nil, presentedKey: nil, wasInSession: false, reason: "timed out")
        try await Task.sleep(for: .milliseconds(150))
        #expect(hosts.count == 2)
        #expect(model.reconnectAttempts == 1)
        model.cancel()
    }
}
