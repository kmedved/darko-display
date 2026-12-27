// darko-display (MIT). Picture in Picture's side of the canvas's present path (`PiPQueueBox`): with the GPU composite a
// display-link present's frame lands in a later queue turn, and is teed then.
@testable import DarkoDisplay
import Foundation
import GlassActCore
import GlassActSession
import IOSurface
import Testing

@Suite("Picture in Picture's queue box")
struct PiPQueueBoxTests {
    static func box(feeder: PiPFrameFeeder) -> PiPQueueBox {
        let box = PiPQueueBox(presenter: SurfacePresenter(grid: TileGrid(width: 64, height: 64)), generation: 0)
        box.feeder = feeder
        return box
    }

    @Test("A landed frame is teed while the tee is on and feeding allowed, for the current presenter only")
    func teesOnlyTheCurrentPresentersFramesWhileOn() {
        let sink = FeederSink()
        let box = Self.box(feeder: sink.feeder())
        let a = PiPFrameFeederTests.solid(width: 64, height: 64)
        let b = PiPFrameFeederTests.solid(width: 64, height: 64)
        let c = PiPFrameFeederTests.solid(width: 64, height: 64)

        box.landed(a, generation: 0)
        #expect(sink.samples.isEmpty, "the tee is off")
        #expect(box.lastSurface === a, "still the picture's last frame (the pump's first push)")

        box.tee = true
        box.landed(b, generation: 0)
        #expect(sink.samples.count == 1, "teed")
        #expect(box.lastSurface === b)

        // The canvas replaced its presenter (or stopped): a pass begun before lands nowhere here.
        box.generation = 1
        box.landed(c, generation: 0)
        #expect(sink.samples.count == 1, "an old presenter's frame isn't teed")
        #expect(box.lastSurface === b, "nor is it the last surface")

        box.feedAllowed = false // App Lock pauses the picture, or Strict Lossless hides it
        box.landed(c, generation: 1)
        #expect(sink.samples.count == 1, "nothing fed while it isn't allowed")
        #expect(box.lastSurface === c)

        box.feedAllowed = true
        box.landed(nil, generation: 1) // a failed GPU pass, or nothing to show
        #expect(sink.samples.count == 1 && box.lastSurface === c)
    }

    @Test("The pump waits while a display-link present is still landing, then pushes the picture")
    func pumpWaitsOutALandingPresent() {
        let sink = FeederSink()
        let box = Self.box(feeder: sink.feeder())
        let controller = ViewerController(host: "127.0.0.1", port: 9, fingerprint: "", identity: nil)
        let shown = PiPFrameFeederTests.solid(width: 64, height: 64)
        box.landed(shown, generation: 0)
        box.pumpStarted()

        box.linkPresentStarted() // a GPU pass begun as the pump started
        #expect(box.linkPresents == 1)
        controller.queue.sync { box.pumpTick(engine: controller.engine) }
        #expect(sink.samples.isEmpty, "the pump waits for the display link's landing")

        box.landed(nil, generation: 0)
        #expect(box.linkPresents == 0)
        controller.queue.sync { box.pumpTick(engine: controller.engine) }
        #expect(sink.samples.count == 1, "the pump's first tick pushes the current picture")
    }

    @Test("Landings balance starts, and never take the count below zero")
    func landingsBalanceStarts() {
        let box = Self.box(feeder: FeederSink().feeder())
        box.landed(nil, generation: 0)
        #expect(box.linkPresents == 0)
        box.linkPresentStarted()
        box.linkPresentStarted()
        box.landed(nil, generation: 0)
        #expect(box.linkPresents == 1)
        box.landed(nil, generation: 0)
        #expect(box.linkPresents == 0)
    }

    @Test("A still picture retries an unaccepted frame and sends a changed cursor")
    func retriesStillFrames() {
        let sink = FeederSink()
        let feeder = sink.feeder()
        let box = Self.box(feeder: feeder)
        box.tee = true
        sink.ready = false
        box.landed(PiPFrameFeederTests.solid(width: 64, height: 64), generation: 0)
        #expect(sink.samples.isEmpty)

        sink.ready = true
        box.teeStillFrame()
        #expect(sink.samples.count == 1)
        box.teeStillFrame()
        #expect(sink.samples.count == 1)

        let cursor = PiPCursor(sprite: PiPSprite(width: 2, height: 2), x: 10, y: 20, visible: true)
        feeder.setCursor(cursor)
        box.teeStillFrame()
        #expect(sink.samples.count == 2)
        feeder.setCursor(cursor)
        box.teeStillFrame()
        #expect(sink.samples.count == 2)
    }
}
