// darko-display (MIT). Picture in Picture's frame path: the canvas's composited IOSurface (BGRA, sRGB) is copied into a
// pool buffer of the feeder's own (the presenter reuses its surfaces for later presents), the Mac's cursor is blended
// in, and the copy goes to the PiP layer's video renderer as a sample buffer shown at once.
//
// Threads: `push`, `reset` and the conversion state belong to the canvas's engine queue (`controller.queue`), the
// queue that presents, so a surface is read before any later present writes it: in the queue turn that produced it, or
// with the GPU composite in the turn its pass's landing takes, ahead of the next present (`PiPQueueBox.landed`). The
// gate (App Lock, the lease deadline), the cursor and the cadence are behind `lock` and written on main. A push checks
// the gate before it reads the surface and again, under the lock, as it enqueues; `flushAndRemoveImage()` flushes under
// the same lock, so a frame copied while App Lock locked can never land after the flush that erased the PiP window. Its
// `async` form returns only once the renderer has taken the image away (AVKit's restore waits on it).
//
// iOS 27 SDK: `AVSampleBufferVideoRenderer`'s own `enqueue`, `flush` and `isReadyForMoreMediaData` are deprecated for
// Swift, so it is driven through `AVSampleBufferRenderSynchronizer.sampleBufferReceiver(adding:)`.
import Accelerate
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import DarkoCore
import Foundation
import GlassActCore
import IOSurface

/// What the renderer did with one sample buffer.
enum PiPEnqueueResult: Equatable, Sendable {
    case enqueued
    /// Cancelled by a flush: nothing to do.
    case dropped
    /// The renderer needs a flush before it decodes again (or failed): the feeder flushes it.
    case needsFlush
}

/// What became of one `push`.
enum PiPPushOutcome: Equatable, Sendable {
    case enqueued
    /// App Lock is locked or the lease deadline has passed: nothing was read from the surface.
    case refused
    /// Sooner than the cadence allows.
    case throttled
    /// The renderer isn't taking frames now.
    case notReady
    /// Every pool buffer is still with the renderer (the allocation threshold).
    case busy
    case failed
}

/// A cursor sprite, premultiplied BGRA (32-bit little-endian, alpha first), already at canvas-pixel size.
final class PiPSprite: @unchecked Sendable {
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let pixels: UnsafeMutableRawPointer

    /// Transparent.
    init(width: Int, height: Int) {
        self.width = max(1, width)
        self.height = max(1, height)
        bytesPerRow = self.width * 4
        pixels = .allocate(byteCount: bytesPerRow * self.height, alignment: 16)
        pixels.initializeMemory(as: UInt8.self, repeating: 0, count: bytesPerRow * self.height)
    }

    /// `image` drawn at `width`×`height`.
    convenience init?(image: CGImage, width: Int, height: Int) {
        self.init(width: width, height: height)
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: pixels, width: self.width, height: self.height, bitsPerComponent: 8,
                                  bytesPerRow: bytesPerRow, space: space, bitmapInfo: info) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: self.width, height: self.height))
    }

    /// Half the size (the 2:1 downscale of very large canvases).
    func halved() -> PiPSprite {
        let half = PiPSprite(width: (width + 1) / 2, height: (height + 1) / 2)
        var src = vImage_Buffer(data: pixels, height: vImagePixelCount(height), width: vImagePixelCount(width),
                                rowBytes: bytesPerRow)
        var dst = vImage_Buffer(data: half.pixels, height: vImagePixelCount(half.height),
                                width: vImagePixelCount(half.width), rowBytes: half.bytesPerRow)
        _ = vImageScale_ARGB8888(&src, &dst, nil, vImage_Flags(kvImageNoFlags))
        return half
    }

    deinit { pixels.deallocate() }
}

/// Where the Mac's cursor is in the canvas, in canvas pixels, its hotspot already taken off.
struct PiPCursor: Equatable, Sendable {
    var sprite: PiPSprite?
    /// The sprite's top-left corner.
    var x: Int
    var y: Int
    var visible: Bool

    static let hidden = PiPCursor(sprite: nil, x: 0, y: 0, visible: false)

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sprite === rhs.sprite && lhs.x == rhs.x && lhs.y == rhs.y && lhs.visible == rhs.visible
    }
}

/// Main thread (`CanvasView.updateCursorLayer()`): the cursor's sprite at canvas size, drawn again only when the
/// image or its size changes.
struct PiPCursorSprites {
    private var image: CGImage?
    private var width = 0
    private var height = 0
    private var sprite: PiPSprite?

    mutating func sprite(for image: CGImage, width: Int, height: Int) -> PiPSprite? {
        guard width > 0, height > 0, width <= 512, height <= 512 else { return nil }
        if let sprite, self.image === image, self.width == width, self.height == height { return sprite }
        self.image = image
        self.width = width
        self.height = height
        sprite = PiPSprite(image: image, width: width, height: height)
        return sprite
    }
}

final class PiPFrameFeeder: @unchecked Sendable {
    /// The renderer's side, injectable for tests: enqueue one sample buffer (handed over: the feeder keeps no
    /// reference), whether it takes frames now, flush (removing the displayed image or not). Queued frames are dropped
    /// before a flush returns; a removing flush hands back the task that ends once the image is gone (nil: gone).
    typealias Enqueue = (sending CMSampleBuffer) -> PiPEnqueueResult
    typealias Flush = (_ removingDisplayedImage: Bool) -> Task<Void, Never>?

    private let enqueueSink: Enqueue
    private let isReadySink: () -> Bool
    private let flushSink: Flush
    private let now: () -> Date

    // MARK: Gate, cursor, cadence (any thread, under `lock`)

    private let lock = NSLock()
    private var locked = false
    private var blockAfter: Date?
    /// The deadline's own erase was done (once per deadline).
    private var deadlineErased = false
    private var cursor = PiPCursor.hidden
    private var requestedFrame: UInt64 = 0
    private var enqueuedFrame: UInt64 = 0
    private var minInterval: TimeInterval = 0
    private var downscale = false

    // MARK: Conversion (the engine queue)

    private var sources: [ObjectIdentifier: (surface: IOSurface, buffer: CVPixelBuffer)] = [:]
    private var pool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0
    private var format: CMVideoFormatDescription?
    private var scaleTemp: UnsafeMutableRawPointer?
    private var scaleTempSize = 0
    private var lastPTS = CMTime.invalid
    private var lastPushAt: Date?
    private var halfSprite: (of: ObjectIdentifier, sprite: PiPSprite)?

    private static let poolThreshold = 4
    /// Immutable once made.
    private nonisolated(unsafe) static let auxAttributes = [kCVPixelBufferPoolAllocationThresholdKey as String: poolThreshold] as CFDictionary
    /// `SurfacePresenter.tagSRGB`'s colour, said the CoreVideo way: an untagged picture is oversaturated on P3 screens.
    nonisolated(unsafe) static let colorAttachments: CFDictionary = {
        var d: [String: Any] = [kCVImageBufferColorPrimariesKey as String: kCVImageBufferColorPrimaries_ITU_R_709_2,
                                kCVImageBufferTransferFunctionKey as String: kCVImageBufferTransferFunction_sRGB]
        if let space = CGColorSpace(name: CGColorSpace.sRGB) { d[kCVImageBufferCGColorSpaceKey as String] = space }
        return d as CFDictionary
    }()

    /// Tests: an injected renderer side and clock.
    init(enqueue: @escaping Enqueue, isReady: @escaping () -> Bool, flush: @escaping Flush,
         now: @escaping () -> Date = Date.init) {
        enqueueSink = enqueue
        isReadySink = isReady
        flushSink = flush
        self.now = now
    }

    /// The PiP layer's renderer (`AVSampleBufferDisplayLayer.sampleBufferRenderer`), any thread.
    convenience init(renderer: AVSampleBufferVideoRenderer) {
        let link = PiPRendererLink(renderer: renderer)
        self.init(enqueue: { link.enqueue($0) }, isReady: { link.isReady }, flush: { link.flush(removingImage: $0) })
    }

    deinit { scaleTemp?.deallocate() }

    // MARK: Main thread

    /// App Lock: while locked nothing is read or enqueued. Locking doesn't erase by itself; the caller follows it
    /// with `flushAndRemoveImage()`.
    func setLocked(_ on: Bool) {
        lock.lock()
        locked = on
        lock.unlock()
    }

    /// App Lock's lease (`PiPPolicy.leaseDeadline`): from this time on every push is refused, the first refusal
    /// erasing the PiP window. Nil: no deadline.
    func setBlockAfter(_ deadline: Date?) {
        lock.lock()
        blockAfter = deadline
        deadlineErased = false
        lock.unlock()
    }

    /// Erases what the PiP layer shows and drops what is queued, at once; the image goes as the renderer gets to it
    /// (App Lock's lock, the device's, the lease).
    func flushAndRemoveImage() {
        startRemovingFlush()
    }

    /// The same erase, returning only once the renderer has taken the image away: AVKit's restore is answered after
    /// it, so the PiP window never animates a desktop frame back into a locked app. Lock first (`setLocked(true)`),
    /// or a new frame may show again after it.
    func flushAndRemoveImage() async {
        await startRemovingFlush()?.value
    }

    /// The cursor, from `CanvasView.updateCursorLayer()`.
    func setCursor(_ c: PiPCursor) {
        lock.withLock {
            guard cursor != c else { return }
            cursor = c
            requestedFrame &+= 1
        }
    }

    /// The current surface needs a sample, even if no more video arrives.
    func requestFrame() { lock.withLock { requestedFrame &+= 1 } }

    var needsStillFrame: Bool { lock.withLock { requestedFrame != enqueuedFrame } }

    /// `PiPPolicy.cadence(…)`: the most frames a second a push may make, and the 2:1 downscale.
    func setCadence(_ c: PiPPolicy.Cadence) {
        lock.lock()
        minInterval = c.fps > 0 ? 1 / Double(c.fps) : 0
        downscale = c.downscaleByTwo
        lock.unlock()
    }

    /// Whether pushes are refused now (App Lock, the lease).
    var isRefusing: Bool {
        lock.lock()
        defer { lock.unlock() }
        return refusing(at: now())
    }

    // MARK: Engine queue

    /// The canvas was reconfigured: the presenter's surfaces and the output size changed.
    func reset() {
        sources.removeAll()
        pool = nil
        poolWidth = 0
        poolHeight = 0
        format = nil
        halfSprite = nil
        lastPushAt = nil
    }

    /// One composited frame (`SurfacePresenter.Frame.surface`), on the engine queue as it lands, before any later present.
    @discardableResult
    func push(_ surface: IOSurface) -> PiPPushOutcome {
        lock.lock()
        requestedFrame &+= 1
        let request = requestedFrame
        let refused = refusing(at: now())
        let interval = minInterval
        let cursor = cursor
        let downscale = downscale
        if refused { eraseForDeadlineLocked() }
        lock.unlock()
        if refused { return .refused }

        let t = now()
        if interval > 0, let last = lastPushAt, t.timeIntervalSince(last) < interval * 0.8 { return .throttled }
        guard isReadySink() else { return .notReady }
        let made = makeFrame(from: surface, cursor: cursor, downscale: downscale)
        guard let buffer = made.buffer else { return made.busy ? .busy : .failed }
        guard let sample = makeSampleBuffer(buffer) else { return .failed }

        lock.lock()
        defer { lock.unlock() }
        if refusing(at: now()) {
            eraseForDeadlineLocked()
            return .refused
        }
        lastPushAt = t
        switch enqueueSink(sample) {
        case .enqueued:
            enqueuedFrame = request
            return .enqueued
        case .dropped: return .notReady
        case .needsFlush:
            _ = flushSink(false)
            return .failed
        }
    }

    // MARK: Private

    private func refusing(at t: Date) -> Bool {
        locked || blockAfter.map { t >= $0 } == true
    }

    /// The removing flush, under `lock` so no frame copied before it is enqueued after it; the wait for the image to
    /// go is the caller's, outside the lock.
    @discardableResult
    private func startRemovingFlush() -> Task<Void, Never>? {
        lock.withLock { flushSink(true) }
    }

    /// Under `lock`: past the deadline, erase the window once.
    private func eraseForDeadlineLocked() {
        guard !locked, blockAfter != nil, !deadlineErased else { return }
        deadlineErased = true
        _ = flushSink(true)
    }

    private func source(for surface: IOSurface) -> CVPixelBuffer? {
        let key = ObjectIdentifier(surface)
        if let s = sources[key], s.surface === surface { return s.buffer }
        var out: Unmanaged<CVPixelBuffer>?
        guard CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, surface, nil, &out)
                == kCVReturnSuccess, let buffer = out?.takeRetainedValue() else { return nil }
        if sources.count >= 4 { sources.removeAll() }
        sources[key] = (surface, buffer)
        return buffer
    }

    private func destination(width: Int, height: Int) -> (buffer: CVPixelBuffer?, busy: Bool) {
        if pool == nil || poolWidth != width || poolHeight != height {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                kCVBufferPropagatedAttachmentsKey as String: Self.colorAttachments,
            ]
            var made: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &made)
            pool = made
            poolWidth = width
            poolHeight = height
            format = nil
        }
        guard let pool else { return (nil, false) }
        var out: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, pool,
                                                                          Self.auxAttributes, &out)
        if status == kCVReturnWouldExceedAllocationThreshold { return (nil, true) }
        guard status == kCVReturnSuccess, let out else { return (nil, false) }
        CVBufferSetAttachments(out, Self.colorAttachments, .shouldPropagate)
        return (out, false)
    }

    private func makeFrame(from surface: IOSurface, cursor: PiPCursor,
                           downscale: Bool) -> (buffer: CVPixelBuffer?, busy: Bool) {
        guard let src = source(for: surface) else { return (nil, false) }
        let w = CVPixelBufferGetWidth(src), h = CVPixelBufferGetHeight(src)
        guard w > 0, h > 0 else { return (nil, false) }
        let half = downscale && w >= 2 && h >= 2
        let dw = half ? w / 2 : w, dh = half ? h / 2 : h
        let made = destination(width: dw, height: dh)
        guard let dst = made.buffer else { return made }

        guard CVPixelBufferLockBaseAddress(src, .readOnly) == kCVReturnSuccess else { return (nil, false) }
        defer { CVPixelBufferUnlockBaseAddress(src, .readOnly) }
        guard CVPixelBufferLockBaseAddress(dst, []) == kCVReturnSuccess else { return (nil, false) }
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }
        guard let s = CVPixelBufferGetBaseAddress(src), let d = CVPixelBufferGetBaseAddress(dst) else {
            return (nil, false)
        }
        let sRow = CVPixelBufferGetBytesPerRow(src), dRow = CVPixelBufferGetBytesPerRow(dst)
        if half {
            var sb = vImage_Buffer(data: s, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: sRow)
            var db = vImage_Buffer(data: d, height: vImagePixelCount(dh), width: vImagePixelCount(dw), rowBytes: dRow)
            let needed = vImageScale_ARGB8888(&sb, &db, nil, vImage_Flags(kvImageGetTempBufferSize))
            if needed > 0, needed > scaleTempSize {
                scaleTemp?.deallocate()
                scaleTemp = .allocate(byteCount: needed, alignment: 16)
                scaleTempSize = needed
            }
            guard vImageScale_ARGB8888(&sb, &db, scaleTemp, vImage_Flags(kvImageNoFlags)) == kvImageNoError else {
                return (nil, false)
            }
        } else if sRow == dRow {
            memcpy(d, s, sRow * h)
        } else {
            let n = min(w * 4, sRow, dRow)
            for y in 0..<h { memcpy(d + y * dRow, s + y * sRow, n) }
        }
        if cursor.visible, var sprite = cursor.sprite {
            var x = cursor.x, y = cursor.y
            if half {
                sprite = halved(sprite)
                x /= 2
                y /= 2
            }
            Self.blend(sprite, atX: x, y: y, into: d, width: dw, height: dh, rowBytes: dRow)
        }
        return (dst, false)
    }

    private func halved(_ sprite: PiPSprite) -> PiPSprite {
        let key = ObjectIdentifier(sprite)
        if let h = halfSprite, h.of == key { return h.sprite }
        let h = sprite.halved()
        halfSprite = (key, h)
        return h
    }

    /// Source-over of the premultiplied sprite onto the clipped rectangle it covers.
    static func blend(_ sprite: PiPSprite, atX x: Int, y: Int, into base: UnsafeMutableRawPointer,
                      width: Int, height: Int, rowBytes: Int) {
        let x0 = max(0, x), y0 = max(0, y)
        let x1 = min(width, x + sprite.width), y1 = min(height, y + sprite.height)
        guard x1 > x0, y1 > y0 else { return }
        let cw = vImagePixelCount(x1 - x0), ch = vImagePixelCount(y1 - y0)
        var top = vImage_Buffer(data: sprite.pixels + (y0 - y) * sprite.bytesPerRow + (x0 - x) * 4,
                                height: ch, width: cw, rowBytes: sprite.bytesPerRow)
        var bottom = vImage_Buffer(data: base + y0 * rowBytes + x0 * 4, height: ch, width: cw, rowBytes: rowBytes)
        var dest = bottom
        _ = vImagePremultipliedAlphaBlend_BGRA8888(&top, &bottom, &dest, vImage_Flags(kvImageNoFlags))
    }

    private func makeSampleBuffer(_ buffer: CVPixelBuffer) -> CMSampleBuffer? {
        if format == nil {
            var made: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                                                         formatDescriptionOut: &made)
            format = made
        }
        guard let format else { return nil }
        // The host clock, strictly increasing.
        var pts = CMClockGetTime(CMClockGetHostTimeClock())
        if lastPTS.isValid, CMTimeCompare(pts, lastPTS) <= 0 {
            pts = CMTimeAdd(lastPTS, CMTime(value: 1, timescale: 1_000_000_000))
        }
        lastPTS = pts
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var out: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                                                       formatDescription: format, sampleTiming: &timing,
                                                       sampleBufferOut: &out) == noErr,
              let sample = out else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}

/// The real renderer side: a render synchronizer running on the host clock (the sample buffers' timeline) and the
/// renderer's iOS 27 receiver. Calls are serialized by the feeder's lock; the removing flush finishes in a task of its
/// own, handed back so a caller can wait for the image to be gone.
private final class PiPRendererLink: @unchecked Sendable {
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private let receiver: AVSampleBufferVideoRenderer.Receiver
    private let state = NSLock()
    private var needsFlush = false
    private var removingFlushes = 0

    init(renderer: AVSampleBufferVideoRenderer) {
        receiver = synchronizer.sampleBufferReceiver(adding: renderer)
        synchronizer.setRate(1, time: CMClockGetTime(CMClockGetHostTimeClock()))
    }

    /// No removing flush in flight, and no flush owed.
    var isReady: Bool {
        state.lock()
        defer { state.unlock() }
        return !needsFlush && removingFlushes == 0
    }

    func enqueue(_ sample: sending CMSampleBuffer) -> PiPEnqueueResult {
        switch receiver.enqueueImmediately(CMReadySampleBuffer(unsafeBuffer: sample)) {
        case .enqueued, .enqueuedWithDecodeFailures: return .enqueued
        case .cancelledDueToFlush: return .dropped
        case .cancelledDueToFlushRequiredToResume, .cancelledDueToError:
            markNeedsFlush()
            return .needsFlush
        @unknown default:
            markNeedsFlush()
            return .needsFlush
        }
    }

    /// Drops what is queued at once; removing the image too, the task that ends once it is gone.
    func flush(removingImage: Bool) -> Task<Void, Never>? {
        receiver.flush()
        state.lock()
        needsFlush = false
        if removingImage { removingFlushes += 1 }
        state.unlock()
        guard removingImage else { return nil }
        return Task { [self] in
            await receiver.flush(removingDisplayedImage: true)
            removingFlushDone()
        }
    }

    private func markNeedsFlush() {
        state.lock()
        needsFlush = true
        state.unlock()
    }

    private func removingFlushDone() {
        state.lock()
        removingFlushes -= 1
        state.unlock()
    }
}
