// darko-display (MIT). This device as the Mac's microphone: where Stop Mic and "Your Mac is listening" sit, everything
// that turns it off, and that nothing turns it on again. And the picture as one large trackpad.
import DarkoCore
@testable import DarkoDisplay
import DuoDerived
import GlassActCore
import SwiftUI
import Testing
import UIKit

/// A microphone that hears nothing until the test says so.
@MainActor
private final class FakeMicrophone: RemoteMicCapturing {
    private(set) var starts = 0
    private(set) var stops = 0
    var refusal: MicrophoneProblem?
    /// When set, `start()` suspends until resumed (simulating a permission prompt or slow capture open).
    var holdStart: (() async -> Void)?
    private(set) var say: @Sendable ([Data]) -> Void = { _ in }
    private(set) var lose: @MainActor (RemoteMicPolicy.Event) -> Void = { _ in }

    func start(onPackets: @escaping @Sendable ([Data]) -> Void,
               onLost: @escaping @MainActor (RemoteMicPolicy.Event) -> Void) async throws -> Data {
        starts += 1
        if let holdStart { await holdStart() }
        if let refusal { throw refusal }
        (say, lose) = (onPackets, onLost)
        return Data([1, 2, 3])
    }

    func stop() { stops += 1 }
    func closed() async {}
}

@MainActor
private func until(_ condition: () -> Bool) async -> Bool {
    for _ in 0 ..< 200 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    return condition()
}

@MainActor
@Suite("Remote mic", .serialized)
struct RemoteMicTests {
    private static let ready: DarkoRemoteMicFlags = [.driverInstalled, .canUse]

    /// In front and unlocked, with a Mac that takes this device's microphone and has an agent at work.
    private func session(_ layout: ClientLayout, _ flags: DarkoRemoteMicFlags = ready,
                         mode: DarkoRemoteMicMode = .ask, name: String = #function)
        -> (model: SessionModel, presentation: SessionPresentationModel, microphone: FakeMicrophone) {
        let microphone = FakeMicrophone()
        let model = Fixtures.rig("\(name)\(layout.kind)", microphone: microphone).model
        let presentation = SessionPresentationModel(model: model, layout: layout)
        model.setLocked(false)
        model.applyFake(host: .init(
            features: [.agentControl, .humanText, .remoteMic],
            agentStatus: DarkoAgentStatus(flags: [.active, .allowControl, .canStop], label: "claude"),
            remoteMicCaps: DarkoRemoteMicCaps(flags: flags, mode: mode)))
        return (model, presentation, microphone)
    }

    private static let layouts: [(ClientLayout, CGSize)] = [
        (.phonePortrait, Fixtures.phonePortraitSize), (.pad, Fixtures.padSize),
        (.phoneLandscape, CGSize(width: 874, height: 402)), (.duoCover, Fixtures.coverSize),
        (.duoLaptop(fold: Fixtures.laptopFold), Fixtures.laptopSize),
        (.duoBook(fold: Fixtures.bookFold), Fixtures.bookSize),
    ]

    @Test("Your Mac is listening, then Stop Mic: 44 pt targets clear of the fold, the controls and Stop Agent, everywhere")
    func pillsInEveryLayout() async throws {
        for (layout, size) in Self.layouts {
            let (model, presentation, _) = session(layout)
            let r = Rendered(SessionContainer(presentation: presentation, canvasOverride: Fixtures.canvas), size: size)
            defer { r.close() }
            await r.settle()
            #expect(r.probe("darko.macListeningBanner") == nil && r.probe("darko.stopMic") == nil, "nobody listens")

            func check(_ ids: [String], targets: [String]) throws {
                let agent = try #require(r.probe("darko.stopAgent")).frame
                let fold: CGRect? = switch layout {
                case let .duoLaptop(fold), let .duoBook(fold): fold
                default: nil
                }
                for id in ids {
                    guard let frame = r.probe(id)?.frame else {
                        Issue.record("\(id) missing in \(layout.kind): \(r.probes)")
                        continue
                    }
                    if targets.contains(id) {
                        #expect(frame.width >= 43.5 && frame.height >= 43.5, "\(id) is \(frame.size) in \(layout.kind)")
                    }
                    #expect(CGRect(origin: .zero, size: size).insetBy(dx: -0.5, dy: -0.5).contains(frame),
                            "\(id) at \(frame) in \(layout.kind)")
                    #expect(frame.minY >= agent.maxY - 0.5, "\(id) at \(frame) under Stop Agent at \(agent) in \(layout.kind)")
                    if let fold { #expect(!frame.overlaps(fold), "\(id) at \(frame) over the fold in \(layout.kind)") }
                    for p in r.probes where p.id.hasPrefix("darko.control.") {
                        #expect(!frame.overlaps(p.frame), "\(id) at \(frame) over \(p) in \(layout.kind)")
                    }
                }
            }
            model.applyFake(remoteMicCaps: DarkoRemoteMicCaps(flags: Self.ready.union(.listeningNow), mode: .ask))
            await r.settle()
            let buttons = ["darko.useMic", "darko.macListeningBanner.dismiss"]
            try check(["darko.macListeningBanner"] + buttons, targets: buttons)

            model.remoteMic.start()
            #expect(await until { model.remoteMic.state == .live })
            #expect(await until { r.probe("darko.macListeningBanner") == nil }, "faded out in \(layout.kind)")
            await r.settle()
            #expect(r.probe("darko.stopAgent") != nil)
            try check(["darko.stopMic"], targets: ["darko.stopMic"])
            model.remoteMic.stop()
            #expect(await until { r.probe("darko.stopMic") == nil })
            #expect(r.probe("darko.macListeningBanner") == nil, "answered")
        }
    }

    @Test("The deck's mic: a tap composes, a hold is the Mac's microphone, and a tap then stops it")
    func deckMic() async {
        let (model, presentation, microphone) = session(.phonePortrait)
        presentation.deckMicTapped()
        #expect(presentation.composing && !model.remoteMic.isOn)
        presentation.setComposing(false)
        presentation.deckMicHeld()
        #expect(model.remoteMic.state == .starting && model.darko.isPlaybackMuted, "quiet before it opens")
        #expect(await until { model.remoteMic.state == .live } && microphone.starts == 1)
        presentation.deckMicTapped()
        #expect(!model.remoteMic.isOn && !presentation.composing && microphone.stops == 1 && !model.darko.audioMuted)
        #expect(model.remoteMic.notice == nil)
    }

    @Test("Everything that ends it ends it for good, closes the microphone and gives the Mac's sound back as it was")
    func autoOff() async {
        let events: [(String, (SessionModel, FakeMicrophone) -> Void)] = [
            ("appLock", { model, _ in model.setLocked(true); model.setLocked(false) }),
            ("background", { model, _ in model.didEnterBackground(); model.willEnterForeground(locked: false) }),
            ("covered", { model, _ in model.sceneCovered(); model.willEnterForeground(locked: false) }),
            ("dictation", { model, _ in model.dictation.start(); model.dictation.cancel() }),
            ("disconnect", { model, _ in model.disconnect() }),
            ("macLocked", { model, _ in
                model.darko.onLockState?(DarkoLockState(epoch: 1, state: .locked, canUnlock: false))
                model.applyFake(remoteMicState: .locked)
            }),
            ("viewOnly", { model, _ in model.applyFake(remoteMicState: .notAllowed) }),
            ("lease", { model, _ in model.applyFake(remoteMicState: .leaseExpired) }),
            ("interruption", { _, microphone in microphone.lose(.audioInterrupted) }),
            ("route", { _, microphone in microphone.lose(.audioRouteChanged) }),
        ]
        for (i, (name, event)) in events.enumerated() {
            let listening = Self.ready.union(.listeningNow)
            let (model, _, microphone) = session(.phonePortrait, listening, mode: .always, name: name)
            // A live dial behind the fake answers, so a disconnect is one.
            model.host = "192.0.2.7"
            model.connect()
            model.phase = .inSession
            model.setAudioMuted(i % 2 == 0)
            model.remoteMic.start()
            #expect(await until { model.remoteMic.state == .live }, "\(name)")
            #expect(model.darko.isPlaybackMuted)
            if name == "route" { model.darko.audioMuted = true }
            // Both sides let the Mac start it: not after this.
            model.macMayStartMic = true
            event(model, microphone)
            #expect(!model.remoteMic.isOn && microphone.stops == 1, "\(name)")
            #expect(model.darko.isPlaybackMuted == (i % 2 == 0 || name == "route"), "\(name)")
            model.applyFake(remoteMicCaps: DarkoRemoteMicCaps(flags: Self.ready, mode: .always))
            model.applyFake(remoteMicCaps: DarkoRemoteMicCaps(flags: listening, mode: .always))
            try? await Task.sleep(for: .milliseconds(30))
            #expect(!model.remoteMic.isOn && microphone.starts == 1, "\(name): never again by itself")
            #expect(model.remoteMic.asks, "\(name): a tap away")
            model.disconnect()
        }
    }

    @Test("The Mac turns it on only with both settings on, in front and unlocked")
    func always() async {
        let listening = DarkoRemoteMicCaps(flags: Self.ready.union(.listeningNow), mode: .always)
        let (model, _, microphone) = session(.pad, mode: .always)
        #expect(!model.macMayStartMic, "off by default")
        model.applyFake(remoteMicCaps: listening)
        #expect(!model.remoteMic.isOn && model.remoteMic.asks, "asks instead")
        model.applyFake(remoteMicCaps: DarkoRemoteMicCaps(flags: Self.ready, mode: .always))
        model.macMayStartMic = true
        model.setLocked(true)
        model.applyFake(remoteMicCaps: listening)
        #expect(!model.remoteMic.isOn && !model.remoteMic.asks)
        model.setLocked(false)
        model.applyFake(remoteMicCaps: listening)
        #expect(await until { model.remoteMic.state == .live } && microphone.starts == 1)
        model.remoteMic.stop()
        // Disconnecting after a manual stop while Always is listening must never reopen capture.
        model.host = "192.0.2.7"
        model.connect()
        model.phase = .inSession
        model.disconnect()
        try? await Task.sleep(for: .milliseconds(30))
        #expect(!model.remoteMic.isOn && microphone.starts == 1)
    }

    @Test("Always consent stays live across windows and revalidates before transmitting")
    func alwaysConsentStaysLiveAndRevalidates() async {
        let rig = Fixtures.rig()
        let microphone = FakeMicrophone()
        let services = SessionModel.Services(loadsIdentity: false, browsesNearby: false, keepsIdleDirectLinks: false,
                                             startsControllers: false, defaults: rig.defaults,
                                             knownHosts: rig.knownHosts, monitorsNetwork: false, vault: rig.vault,
                                             livePictureInPicture: false, pipHub: PiPHub(), microphone: microphone)
        let windowA = rig.model
        let windowB = SessionModel(directory: rig.model.directory, services: services)
        windowA.macMayStartMic = true
        #expect(windowB.macMayStartMic)
        windowA.macMayStartMic = false
        #expect(!windowB.macMayStartMic, "revoking consent in one window updates another immediately")

        // If Always changes to Ask while capture/permission is awaiting, automatic start aborts without sending START.
        var releaseStart: CheckedContinuation<Void, Never>?
        microphone.holdStart = { await withCheckedContinuation { releaseStart = $0 } }
        let listening = DarkoRemoteMicCaps(flags: Self.ready.union(.listeningNow), mode: .always)
        let ask = DarkoRemoteMicCaps(flags: Self.ready.union(.listeningNow), mode: .ask)
        let engine = RemoteMicEngine(capture: microphone)
        var currentCaps = listening
        var allowed = true
        var startsSent = 0
        var muted = false
        engine.session = .init(
            conditions: {
                RemoteMicConditions(connected: true, negotiated: true, caps: currentCaps, foreground: true, unlocked: true)
            },
            macMayStart: { allowed },
            sendStart: { _ in startsSent += 1; return true },
            sendAudio: { _ in true },
            sendStop: { _ in true },
            muteMac: { muted = $0 },
            stopDictation: {},
            dictationClosed: {})
        engine.capsArrived(listening)
        #expect(await until { releaseStart != nil })
        #expect(engine.state == .starting && muted)
        // Mode drops from Always to Ask (and user revokes consent) before capture finishes opening.
        currentCaps = ask
        allowed = false
        engine.capsArrived(ask)
        releaseStart?.resume()
        #expect(await until { engine.state == .off })
        #expect(startsSent == 0 && !muted && microphone.stops == 1)
    }

    @Test("Refused, it says why and nothing opens; a microphone that can't open says so too")
    func refusals() async {
        let (model, _, microphone) = session(.pad, .canUse)
        model.remoteMic.start()
        #expect(!model.remoteMic.isOn && model.remoteMic.notice?.contains("Darko Microphone") == true)
        #expect(microphone.starts == 0 && !model.darko.audioMuted)
        model.applyFake(remoteMicCaps: DarkoRemoteMicCaps(flags: Self.ready, mode: .ask))
        microphone.refusal = MicrophoneProblem(text: "No microphone.")
        model.remoteMic.start()
        #expect(await until { !model.remoteMic.isOn } && model.remoteMic.notice == "No microphone.")
        #expect(!model.darko.audioMuted)
    }

    @Test("Nothing is sent before the Mac says yes, nor after a stop; what wasn't sent still counts")
    func sendsOnlyWhileLive() async {
        let microphone = FakeMicrophone(), engine = RemoteMicEngine(capture: microphone)
        var started: [DarkoRemoteMicStart] = [], sent: [DarkoRemoteMicAudio] = [], stopped: [DarkoRemoteMicStop] = []
        var gateOpen = true
        engine.session = .init(
            conditions: {
                RemoteMicConditions(connected: true, negotiated: true,
                                    caps: DarkoRemoteMicCaps(flags: Self.ready, mode: .ask), foreground: true, unlocked: true)
            },
            macMayStart: { false }, sendStart: { started.append($0); return true },
            sendAudio: { if gateOpen { sent.append($0) }; return gateOpen }, sendStop: { stopped.append($0); return true },
            muteMac: { _ in }, stopDictation: {}, dictationClosed: {})
        engine.start()
        #expect(await until { started.count == 1 })
        #expect(started[0].cookie == [1, 2, 3] && started[0].sessionID != 0)
        let two = [Data([1]), Data([2])]
        microphone.say(two)
        try? await Task.sleep(for: .milliseconds(20))
        #expect(sent.isEmpty && engine.state == .starting)
        engine.stateArrived(DarkoRemoteMicState(seq: 1, sessionID: started[0].sessionID &+ 1, status: .active))
        #expect(engine.state == .starting, "another session's answer")
        engine.stateArrived(DarkoRemoteMicState(seq: 1, sessionID: started[0].sessionID, status: .active))
        for open in [true, false, true] {
            gateOpen = open
            microphone.say(two)
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(sent.map(\.seq) == [0, 4] && sent.allSatisfy { $0.packets == [[1], [2]] })
        engine.end(.audioInterrupted)
        microphone.say(two)
        try? await Task.sleep(for: .milliseconds(20))
        #expect(sent.count == 2 && stopped == [DarkoRemoteMicStop(sessionID: started[0].sessionID, reason: .interruption)])
        #expect(engine.notice != nil)
    }
}

/// A finger (or a pointer's click) the test moves.
@MainActor
private final class FakeTouch: UITouch {
    private var point: CGPoint
    private let kind: UITouch.TouchType

    init(_ point: CGPoint, _ kind: UITouch.TouchType = .direct) {
        self.point = point
        self.kind = kind
        super.init()
    }

    func move(to point: CGPoint) { self.point = point }
    override var type: UITouch.TouchType { kind }
    override var timestamp: TimeInterval { CACurrentMediaTime() }
    override func location(in view: UIView?) -> CGPoint { point }
}

@MainActor
@Suite("Whole-screen touchpad", .serialized)
struct WholeScreenTouchpadTests {
    /// The canvas of an unstarted dial at 960 × 540 for a 1920 × 1080 Mac, its session's trackpad, and what reaches the
    /// Mac.
    private func canvas(_ name: String = #function) throws
        -> (view: CanvasView, presentation: SessionPresentationModel, sink: RecordingSink, model: SessionModel) {
        let (model, presentation) = Fixtures.session(layout: .pad, name: name)
        model.setLocked(false)
        model.host = "192.0.2.7"
        model.connect()
        let sink = RecordingSink()
        model.inputGate.open(to: sink)
        let grid = TileGrid(width: 1920, height: 1080)
        let view = CanvasView(controller: try #require(model.controller), grid: grid, sink: model.inputGate,
                              touch: presentation.touch)
        view.frame = CGRect(x: 0, y: 0, width: 960, height: 540)
        view.layoutIfNeeded()
        presentation.trackpad.setCanvas(width: 1920, height: 1080)
        presentation.trackpad.hostPointer(x: 500, y: 500)
        return (view, presentation, sink, model)
    }

    @Test("Off by default, kept, and never on the cover")
    func setting() {
        let rig = Fixtures.rig()
        #expect(!rig.model.wholeScreenTouchpad)
        let presentation = SessionPresentationModel(model: rig.model, layout: .phonePortrait)
        #expect(presentation.wholeScreenTouchpad == nil)
        rig.model.wholeScreenTouchpad = true
        #expect(presentation.wholeScreenTouchpad === presentation.trackpad)
        #expect(rig.defaults.bool(forKey: SessionModel.wholeScreenTouchpadKey))
        presentation.layoutChanged(to: .duoCover)
        #expect(presentation.wholeScreenTouchpad == nil)
    }

    @Test("A real Host move takes over immediately and a late echo leaves the next tap there")
    func hostMoveTakesOverBeforeAnEcho() throws {
        let (view, presentation, sink, _) = try canvas()
        let pad = presentation.trackpad
        pad.onPointer = { [weak view] x, y in view?.showLocalPointer(x: x, y: y) }
        view.onHostCursor = { [weak pad] x, y in pad?.hostPointer(x: x, y: y) }
        pad.move(dx: 10, dy: 0, dt: 10)
        #expect(pad.pixel == (520, 500))

        view.hostCursorReported(x: 600, y: 650, visible: true)
        #expect(pad.pixel == (600, 650))
        view.hostCursorReported(x: 520, y: 500, visible: true)
        pad.tap(button: 0, at: .zero, time: 1)
        #expect(sink.buttonDowns.last?.x == 600 && sink.buttonDowns.last?.y == 650)
    }

    @Test("The toggle is in the Connection sheet, a 44 pt target")
    func toggleShows() async throws {
        let r = Rendered(ConnectionInfo(model: Fixtures.model()), size: CGSize(width: 402, height: 700))
        defer { r.close() }
        await r.settle()
        #expect(try #require(r.probe("darko.touchpadModeToggle")).frame.height >= 43.5)
    }

    @Test("Fingers work the pointer from where it is: move, click, right click, scroll and drag")
    func fingersWorkTheTrackpad() throws {
        let (view, presentation, sink, model) = try canvas()
        defer { model.disconnect() }
        #expect(!(view.hitTest(CGPoint(x: 100, y: 100), with: nil) is PictureTouchpad))
        view.touchpad = presentation.trackpad
        let pad = try #require(view.hitTest(CGPoint(x: 100, y: 100), with: nil) as? PictureTouchpad)
        // (Hovers, and the system's own recognizers for the pointer, aren't for fingers.)
        let on = (view.gestureRecognizers ?? []).filter {
            $0.isEnabled && $0.allowedTouchTypes.contains(0) && !($0 is UIHoverGestureRecognizer)
                && !String(describing: type(of: $0)).hasPrefix("_")
        }
        #expect(on.count == 1 && on.first is UIPinchGestureRecognizer, "only the pinch still sees fingers: \(on)")
        view.deadBand = CGRect(x: 400, y: 0, width: 40, height: 540)
        #expect(!(view.hitTest(CGPoint(x: 420, y: 100), with: nil) is PictureTouchpad), "the fold")

        func began(_ touches: FakeTouch...) { pad.touchesBegan(Set(touches), with: nil) }
        func ended(_ touches: FakeTouch...) { pad.touchesEnded(Set(touches), with: nil) }
        func moved(_ touches: FakeTouch..., by d: CGPoint) {
            for t in touches {
                let p = t.location(in: nil)
                t.move(to: CGPoint(x: p.x + d.x, y: p.y + d.y))
            }
            pad.touchesMoved(Set(touches), with: nil)
        }

        // One finger, far from the pointer: it moves on from (500, 500), not to the finger.
        let finger = FakeTouch(CGPoint(x: 100, y: 100))
        began(finger)
        moved(finger, by: CGPoint(x: 10, y: 0))
        ended(finger)
        let move = try #require(sink.events.last)
        #expect(sink.events.count == 1 && move.kind == InputKind.move && move.y == 500 && (510 ... 580).contains(move.x))
        let at = presentation.trackpad.pixel

        // Two fingers down and up: a right click where the pointer is. Then two that move: a scroll.
        let a = FakeTouch(CGPoint(x: 200, y: 200)), b = FakeTouch(CGPoint(x: 260, y: 200))
        began(a, b)
        ended(a, b)
        #expect(sink.buttonDowns.map(\.b) == [1] && sink.buttonDowns.allSatisfy { $0.x == at.0 && $0.y == at.1 })
        began(a, b)
        moved(a, b, by: CGPoint(x: 0, y: 30))
        #expect(sink.events.last?.kind == InputKind.scrollPoints)
        pad.touchesCancelled([a, b], with: nil)

        // A tap clicks; a finger back down at once and moving drags, until it lifts.
        let tap = FakeTouch(CGPoint(x: 700, y: 400)), drag = FakeTouch(CGPoint(x: 700, y: 400))
        began(tap)
        ended(tap)
        #expect(sink.buttonDowns.last?.b == 0 && sink.events.last?.kind == InputKind.buttonUp)
        let clicks = sink.buttonDowns.count
        began(drag)
        moved(drag, by: CGPoint(x: 6, y: 0))
        #expect(presentation.trackpad.dragging && sink.buttonDowns.count == clicks + 1)
        moved(drag, by: CGPoint(x: 6, y: 0))
        #expect(sink.events.last?.kind == InputKind.move)
        // Turned off mid-drag: the Mac's button comes up, and fingers touch the picture again.
        view.touchpad = nil
        #expect(!presentation.trackpad.dragging && sink.events.contains { $0.kind == InputKind.buttonUp && $0.x > at.0 })
        #expect(!(view.hitTest(CGPoint(x: 100, y: 100), with: nil) is PictureTouchpad))
        #expect((view.gestureRecognizers ?? []).allSatisfy { $0.isEnabled })
    }

    @Test("A mouse over the picture still points at what is under it, and a pinch takes the fingers from the Mac")
    func mouseAndPinch() throws {
        let (view, presentation, sink, model) = try canvas()
        defer { model.disconnect() }
        view.touchpad = presentation.trackpad
        let pad = try #require(view.hitTest(CGPoint(x: 100, y: 100), with: nil) as? PictureTouchpad)
        let click = FakeTouch(CGPoint(x: 480, y: 270), .indirectPointer)
        pad.touchesBegan([click], with: nil)
        pad.touchesEnded([click], with: nil)
        #expect(sink.buttonDowns.count == 1 && sink.buttonDowns[0].x == 960 && sink.buttonDowns[0].y == 540)

        let a = FakeTouch(CGPoint(x: 200, y: 200)), b = FakeTouch(CGPoint(x: 260, y: 200))
        pad.touchesBegan([a, b], with: nil)
        pad.yieldTouches()
        let before = sink.events.count
        a.move(to: CGPoint(x: 100, y: 100))
        pad.touchesMoved([a], with: nil)
        pad.touchesEnded([a, b], with: nil)
        #expect(sink.events.count == before, "neither a scroll nor a right click")
        pad.touchesBegan([a], with: nil)
        a.move(to: CGPoint(x: 130, y: 100))
        pad.touchesMoved([a], with: nil)
        #expect(sink.events.count == before + 1, "the next finger is the Mac's again")
    }
}
