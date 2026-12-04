// darko-display (MIT). Milestone 3, Picture in Picture's frame path (M3 blueprint §2.1): `PiPFrameFeeder` with an
// injected renderer side in place of the PiP layer's. The copy is the canvas's pixels exactly, tagged sRGB and shown
// at once, on a strictly increasing clock; its pool stays at three buffers; the Mac's cursor lands where it is; a
// renderer that isn't taking frames gets none; a new grid starts afresh; and App Lock's gate holds synchronously —
// past the lease's deadline every push is refused and the PiP window erased, once. The `async` erase returns only once
// the renderer's removing flush has finished (a gated flush in place of the renderer's).
import CoreMedia
import CoreVideo
@testable import DarkoDisplay
import DarkoCore
import Foundation
import GlassActCore
import IOSurface
import os
import Testing

@Suite("Picture in Picture frames")
struct PiPFrameFeederTests {
    // MARK: Pixels

    @Test("The sample buffer holds the canvas's pixels exactly, tagged sRGB and shown at once")
    func copiesPixelsExactly() throws {
        let sink = FeederSink()
        let feeder = sink.feeder()
        let surface = Self.surface(width: 33, height: 17) { x, y in
            (UInt8(truncatingIfNeeded: x * 7), UInt8(truncatingIfNeeded: y * 11), UInt8(truncatingIfNeeded: (x + y) * 3),
             255)
        }
        #expect(feeder.push(surface) == .enqueued)
        let sample = try #require(sink.samples.last)
        let dims = CMVideoFormatDescriptionGetDimensions(try #require(CMSampleBufferGetFormatDescription(sample)))
        #expect(dims.width == 33 && dims.height == 17)
        for y in 0..<17 {
            for x in 0..<33 {
                let expected: [UInt8] = [UInt8(truncatingIfNeeded: x * 7), UInt8(truncatingIfNeeded: y * 11),
                                         UInt8(truncatingIfNeeded: (x + y) * 3), 255]
                let got = Self.pixel(sample, x: x, y: y)
                guard got == expected else {
                    Issue.record("pixel (\(x), \(y)): \(got), expected \(expected)")
                    return
                }
            }
        }

        let buffer = try #require(CMSampleBufferGetImageBuffer(sample))
        #expect(CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) as? String
                == kCVImageBufferTransferFunction_sRGB as String)
        #expect(CVBufferCopyAttachment(buffer, kCVImageBufferColorPrimariesKey, nil) as? String
                == kCVImageBufferColorPrimaries_ITU_R_709_2 as String)
        #expect(CVBufferCopyAttachment(buffer, kCVImageBufferCGColorSpaceKey, nil) != nil)
        let attachments = try #require(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false))
            as NSArray
        let first = try #require(attachments.firstObject as? NSDictionary)
        #expect(first[kCMSampleAttachmentKey_DisplayImmediately] as? Bool == true)
    }

    @Test("Presentation times only go forward")
    func presentationTimesIncrease() {
        let sink = FeederSink()
        sink.keep = 2 // as a renderer does; holding every frame would run the pool dry (`.busy`)
        let feeder = sink.feeder()
        let surface = Self.solid(width: 16, height: 16)
        for _ in 0..<20 { feeder.push(surface) }
        #expect(sink.times.count == 20)
        for (a, b) in zip(sink.times, sink.times.dropFirst()) {
            #expect(CMTimeCompare(b, a) > 0, "\(a.seconds) then \(b.seconds)")
        }
    }

    @Test("Every pool buffer still with the renderer: busy, nothing more allocated")
    func busyAtTheAllocationThreshold() {
        let sink = FeederSink() // holds every frame
        let feeder = sink.feeder()
        let surface = Self.solid(width: 16, height: 16)
        var outcomes: [PiPPushOutcome] = []
        for _ in 0..<8 { outcomes.append(feeder.push(surface)) }
        #expect(outcomes.contains(.busy), "\(outcomes)")
        #expect(sink.surfaceIDs.count <= 4, "\(sink.surfaceIDs.count) buffers")
    }

    @Test("A hundred pushes use at most three pool buffers while the renderer holds two")
    func poolStaysSmall() {
        let sink = FeederSink()
        sink.keep = 2 // the renderer's queued frame and the one it shows
        let feeder = sink.feeder()
        let surface = Self.solid(width: 64, height: 48)
        var outcomes: [PiPPushOutcome: Int] = [:]
        for _ in 0..<100 { outcomes[feeder.push(surface), default: 0] += 1 }
        #expect(outcomes[.enqueued] == 100, "\(outcomes)")
        #expect(sink.surfaceIDs.count <= 3, "\(sink.surfaceIDs.count) buffers")
    }

    // MARK: The cursor

    @Test("The cursor is blended in with its top-left (hotspot taken off) where it says")
    func cursorAtItsSpot() throws {
        let sink = FeederSink()
        let feeder = sink.feeder()
        feeder.setCursor(PiPCursor(sprite: Self.redSprite(4, 4), x: 10, y: 6, visible: true))
        #expect(feeder.push(Self.solid(width: 32, height: 32)) == .enqueued)
        let sample = try #require(sink.samples.last)
        let red: [UInt8] = [0, 0, 255, 255], black: [UInt8] = [0, 0, 0, 255]
        #expect(Self.pixel(sample, x: 10, y: 6) == red)
        #expect(Self.pixel(sample, x: 13, y: 9) == red)
        #expect(Self.pixel(sample, x: 9, y: 6) == black)
        #expect(Self.pixel(sample, x: 14, y: 6) == black)
        #expect(Self.pixel(sample, x: 10, y: 10) == black)

        // Hidden: the picture alone.
        feeder.setCursor(.hidden)
        #expect(feeder.push(Self.solid(width: 32, height: 32)) == .enqueued)
        #expect(Self.pixel(try #require(sink.samples.last), x: 10, y: 6) == black)
    }

    @Test("Halved for a very large canvas: the picture and the cursor's spot both")
    func downscaleHalvesPictureAndCursor() throws {
        let sink = FeederSink()
        let feeder = sink.feeder()
        feeder.setCadence(PiPPolicy.Cadence(fps: 0, downscaleByTwo: true))
        feeder.setCursor(PiPCursor(sprite: Self.redSprite(8, 8), x: 20, y: 12, visible: true))
        #expect(feeder.push(Self.solid(width: 64, height: 32)) == .enqueued)
        let sample = try #require(sink.samples.last)
        let dims = CMVideoFormatDescriptionGetDimensions(try #require(CMSampleBufferGetFormatDescription(sample)))
        #expect(dims.width == 32 && dims.height == 16)
        #expect(Self.pixel(sample, x: 11, y: 7) == [0, 0, 255, 255])
        #expect(Self.pixel(sample, x: 2, y: 2) == [0, 0, 0, 255])
    }

    // MARK: The renderer

    @Test("Nothing is handed over while the renderer isn't taking frames")
    func dropsWhenNotReady() {
        let sink = FeederSink()
        let feeder = sink.feeder()
        sink.ready = false
        #expect(feeder.push(Self.solid(width: 16, height: 16)) == .notReady)
        #expect(sink.samples.isEmpty)
        #expect(sink.flushes.isEmpty)
        sink.ready = true
        #expect(feeder.push(Self.solid(width: 16, height: 16)) == .enqueued)
    }

    @Test("A renderer that needs a flush gets one (keeping its image)")
    func flushesWhenTheRendererAsks() {
        let sink = FeederSink()
        let feeder = sink.feeder()
        sink.result = .needsFlush
        #expect(feeder.push(Self.solid(width: 16, height: 16)) == .failed)
        #expect(sink.flushes == [false])
    }

    @Test("At most the cadence's frames a second")
    func throttlesToTheCadence() {
        let clock = TestClock()
        let sink = FeederSink()
        let feeder = sink.feeder(now: { clock.now })
        feeder.setCadence(PiPPolicy.Cadence(fps: 10))
        let surface = Self.solid(width: 16, height: 16)
        #expect(feeder.push(surface) == .enqueued)
        clock.advance(0.05)
        #expect(feeder.push(surface) == .throttled)
        clock.advance(0.035) // 85 ms: within the 20 % allowance of 100 ms
        #expect(feeder.push(surface) == .enqueued)
    }

    @Test("A new grid starts afresh: the new size, and no throttle carried over")
    func resetOnGridChange() throws {
        let clock = TestClock()
        let sink = FeederSink()
        let feeder = sink.feeder(now: { clock.now })
        feeder.setCadence(PiPPolicy.Cadence(fps: 10))
        #expect(feeder.push(Self.solid(width: 32, height: 32)) == .enqueued)
        feeder.reset(grid: TileGrid(width: 64, height: 48))
        #expect(feeder.push(Self.solid(width: 64, height: 48)) == .enqueued)
        let sample = try #require(sink.samples.last)
        let dims = CMVideoFormatDescriptionGetDimensions(try #require(CMSampleBufferGetFormatDescription(sample)))
        #expect(dims.width == 64 && dims.height == 48)
    }

    // MARK: App Lock's gate

    @Test("Past the lease's deadline every push is refused at once, and the PiP window erased once")
    func deadlineBlocksSynchronously() {
        let clock = TestClock()
        let sink = FeederSink()
        let feeder = sink.feeder(now: { clock.now })
        let surface = Self.solid(width: 16, height: 16)
        feeder.setBlockAfter(clock.now.addingTimeInterval(5))
        #expect(feeder.push(surface) == .enqueued)
        #expect(!feeder.isRefusing)

        clock.advance(5)
        #expect(feeder.isRefusing)
        #expect(feeder.push(surface) == .refused)
        #expect(sink.flushes == [true])
        #expect(feeder.push(surface) == .refused)
        #expect(sink.flushes == [true], "erased once per deadline")
        #expect(sink.samples.count == 1)

        feeder.setBlockAfter(nil) // back in front
        #expect(feeder.push(surface) == .enqueued)
    }

    @Test("Locked: nothing is read or handed over; the erase is the caller's flush")
    func lockedRefusesAndFlushErases() {
        let sink = FeederSink()
        let feeder = sink.feeder()
        let surface = Self.solid(width: 16, height: 16)
        feeder.setLocked(true)
        #expect(feeder.push(surface) == .refused)
        #expect(sink.samples.isEmpty)
        #expect(sink.flushes.isEmpty)
        feeder.flushAndRemoveImage()
        #expect(sink.flushes == [true])
        feeder.setLocked(false)
        #expect(feeder.push(surface) == .enqueued)
    }

    @Test("The async erase returns only once the renderer has taken the image away")
    func asyncEraseWaitsForTheRenderer() async {
        let sink = FeederSink()
        let gate = RemovalGate()
        sink.removals = gate
        let feeder = sink.feeder()
        #expect(feeder.push(Self.solid(width: 16, height: 16)) == .enqueued)
        feeder.setLocked(true)

        let erasing = Task {
            await feeder.flushAndRemoveImage()
            gate.log.record("returned")
        }
        // The flush reached the renderer (under the feeder's lock) and the erase waits on it.
        await gate.waitUntilIssued(1)
        #expect(sink.flushes == [true])
        for _ in 0..<20 { await Task.yield() }
        #expect(gate.log.events.isEmpty, "returned while the renderer still shows the image")
        #expect(feeder.push(Self.solid(width: 16, height: 16)) == .refused)

        gate.open()
        await erasing.value
        #expect(gate.log.events == ["removed 1", "returned"])
        #expect(sink.samples.count == 1, "nothing landed after the erase")
    }

    @Test("The plain erase doesn't wait: it flushes under the lock and leaves the renderer to it")
    func syncEraseDoesNotWait() async {
        let sink = FeederSink()
        let gate = RemovalGate()
        sink.removals = gate
        let feeder = sink.feeder()
        let erase: (PiPFrameFeeder) -> Void = { $0.flushAndRemoveImage() } // the sync form, as App Lock's lock calls it
        erase(feeder)
        #expect(sink.flushes == [true])
        #expect(gate.issued == 1)
        #expect(gate.log.events.isEmpty, "the renderer is still at it")
        gate.open()
        await gate.waitUntilRemoved(1)
        #expect(gate.log.events == ["removed 1"])
    }

    @Test("PiP background pump timer runs on its background queue without tripping Swift 6 MainActor isolation")
    @MainActor
    func backgroundPumpTimerRunsOffMainThread() async {
        let queue = DispatchQueue(label: "darko.tests.pip.pump")
        let signal = TestSignal()
        let onMain = OSAllocatedUnfairLock(initialState: true)
        let timer = PiPQueueBox.makeBackgroundPumpTimer(queue: queue, fps: 120) {
            onMain.withLock { $0 = Thread.isMainThread }
            signal.fire()
        }
        timer.resume()
        await signal.wait()
        timer.cancel()
        #expect(!onMain.withLock { $0 })
    }

    // MARK: Helpers

    /// A BGRA surface, each pixel from `pixel(x, y)` as (B, G, R, A).
    static func surface(width: Int, height: Int,
                        pixel: (Int, Int) -> (UInt8, UInt8, UInt8, UInt8)) -> IOSurface {
        let surface = IOSurface(properties: [.width: width, .height: height, .bytesPerElement: 4,
                                             .pixelFormat: kCVPixelFormatType_32BGRA])!
        _ = surface.lock(options: [], seed: nil)
        let base = surface.baseAddress, row = surface.bytesPerRow
        for y in 0..<height {
            for x in 0..<width {
                let (b, g, r, a) = pixel(x, y)
                let p = base + y * row + x * 4
                p.storeBytes(of: b, as: UInt8.self)
                (p + 1).storeBytes(of: g, as: UInt8.self)
                (p + 2).storeBytes(of: r, as: UInt8.self)
                (p + 3).storeBytes(of: a, as: UInt8.self)
            }
        }
        _ = surface.unlock(options: [], seed: nil)
        return surface
    }

    /// Opaque black.
    static func solid(width: Int, height: Int) -> IOSurface {
        surface(width: width, height: height) { _, _ in (0, 0, 0, 255) }
    }

    /// An opaque red sprite.
    static func redSprite(_ width: Int, _ height: Int) -> PiPSprite {
        let sprite = PiPSprite(width: width, height: height)
        for i in 0..<(width * height) {
            let p = sprite.pixels + i * 4
            p.storeBytes(of: UInt8(0), as: UInt8.self)
            (p + 1).storeBytes(of: UInt8(0), as: UInt8.self)
            (p + 2).storeBytes(of: UInt8(255), as: UInt8.self)
            (p + 3).storeBytes(of: UInt8(255), as: UInt8.self)
        }
        return sprite
    }

    /// (B, G, R, A) at (x, y) of the sample's image.
    static func pixel(_ sample: CMSampleBuffer, x: Int, y: Int) -> [UInt8] {
        guard let buffer = CMSampleBufferGetImageBuffer(sample),
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return [] }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return [] }
        let p = (base + y * CVPixelBufferGetBytesPerRow(buffer) + x * 4).assumingMemoryBound(to: UInt8.self)
        return [p[0], p[1], p[2], p[3]]
    }
}

/// The renderer's side, recorded.
final class FeederSink: @unchecked Sendable {
    var ready = true
    var result = PiPEnqueueResult.enqueued
    /// How many of the latest samples the "renderer" holds on to.
    var keep = Int.max
    /// Set: each removing flush is still taking the image away until the test opens the gate. Nil: done at once.
    var removals: RemovalGate?
    private(set) var samples: [CMSampleBuffer] = []
    private(set) var times: [CMTime] = []
    private(set) var surfaceIDs = Set<IOSurfaceID>()
    private(set) var flushes: [Bool] = []

    func feeder(now: @escaping () -> Date = Date.init) -> PiPFrameFeeder {
        PiPFrameFeeder(enqueue: { [self] in enqueue($0) }, isReady: { [self] in ready },
                       flush: { [self] in flush(removingImage: $0) }, now: now)
    }

    private func flush(removingImage: Bool) -> Task<Void, Never>? {
        flushes.append(removingImage)
        return removingImage ? removals?.issue() : nil
    }

    private func enqueue(_ sample: sending CMSampleBuffer) -> PiPEnqueueResult {
        guard result == .enqueued else { return result }
        times.append(CMSampleBufferGetPresentationTimeStamp(sample))
        if let buffer = CMSampleBufferGetImageBuffer(sample),
           let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() {
            surfaceIDs.insert(IOSurfaceGetID(surface))
        }
        samples.append(sample)
        if samples.count > keep { samples.removeFirst(samples.count - keep) }
        return .enqueued
    }
}

/// A clock the tests move.
final class TestClock: @unchecked Sendable {
    var now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

/// What happened, in order, from any thread.
final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []

    var events: [String] { lock.withLock { list } }

    func record(_ event: String) { lock.withLock { list.append(event) } }
}

/// A one-shot signal a test waits on, fired from any thread; a wait after the fire returns at once.
final class TestSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    var hasFired: Bool { lock.withLock { fired } }

    func fire() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            fired = true
            defer { self.waiting = [] }
            return self.waiting
        }
        for c in waiting { c.resume() }
    }

    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let now = lock.withLock { () -> Bool in
                if fired { return true }
                waiting.append(c)
                return false
            }
            if now { c.resume() }
        }
    }
}

/// The renderer's removing flushes, held: each one issued is still taking the image away until the test opens the
/// gate, then logs "removed n" (n counting from 1) as it finishes. A test can wait for the n-th to be issued or done.
final class RemovalGate: @unchecked Sendable {
    let log: EventLog
    private let opened = TestSignal()
    private let lock = NSLock()
    private var count = 0
    private var issuedSignals: [Int: TestSignal] = [:]
    private var removedSignals: [Int: TestSignal] = [:]

    init(log: EventLog = EventLog()) { self.log = log }

    /// How many removing flushes were issued.
    var issued: Int { lock.withLock { count } }

    /// The sink's side: one removing flush; the task ends once the gate is open and it has logged.
    func issue() -> Task<Void, Never> {
        let (n, issuedNow, removed) = lock.withLock { () -> (Int, TestSignal, TestSignal) in
            count += 1
            return (count, Self.signal(count, in: &issuedSignals), Self.signal(count, in: &removedSignals))
        }
        issuedNow.fire()
        return Task { [opened, log] in
            await opened.wait()
            log.record("removed \(n)")
            removed.fire()
        }
    }

    /// Every removing flush held finishes, and any issued later finishes at once.
    func open() { opened.fire() }

    func waitUntilIssued(_ n: Int) async {
        await lock.withLock { Self.signal(n, in: &issuedSignals) }.wait()
    }

    func waitUntilRemoved(_ n: Int) async {
        await lock.withLock { Self.signal(n, in: &removedSignals) }.wait()
    }

    private static func signal(_ n: Int, in signals: inout [Int: TestSignal]) -> TestSignal {
        if let s = signals[n] { return s }
        let s = TestSignal()
        signals[n] = s
        return s
    }
}
