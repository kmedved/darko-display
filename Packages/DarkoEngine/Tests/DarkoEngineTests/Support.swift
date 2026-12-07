import Foundation
import os
import GlassActWire
import GlassActCore
import GlassActTransport
import DarkoAudioWire
import DarkoCore
import DarkoHostEngine
import DarkoViewerEngine

// MARK: - Randomness and frames (the shapes of vendor/glassact's CoreTests support)

struct SplitMix64 {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// A tightly packed BGRA frame.
struct TestFrame {
    let width: Int
    let height: Int
    var bytes: [UInt8]

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        bytes = [UInt8](repeating: 0, count: width * height * 4)
    }

    mutating func fillRandom(_ rng: inout SplitMix64) {
        for i in stride(from: 0, to: bytes.count, by: 8) {
            var v = rng.next()
            for j in i..<min(i + 8, bytes.count) {
                bytes[j] = UInt8(truncatingIfNeeded: v)
                v >>= 8
            }
        }
    }

    mutating func fillRect(x: Int, y: Int, w: Int, h: Int, _ rng: inout SplitMix64) {
        for row in y..<min(y + h, height) {
            var i = (row * width + x) * 4
            let end = (row * width + min(x + w, width)) * 4
            while i < end {
                var v = rng.next()
                for _ in 0..<8 where i < end {
                    bytes[i] = UInt8(truncatingIfNeeded: v)
                    v >>= 8
                    i += 1
                }
            }
        }
    }

    /// A vertical gradient: a lossy paint of it would differ from the lossless one.
    mutating func fillGradient() {
        for i in 0..<bytes.count {
            bytes[i] = (i & 3) == 3 ? 0xFF : UInt8((i / (width * 4)) & 0xFF)
        }
    }

    func encode(host: HostEngine, dirtyRects: [DirtyRect]?, nowUS: UInt64) {
        bytes.withUnsafeBytes { raw in
            host.encodeTick(frame: raw, bytesPerRow: width * 4, dirtyRects: dirtyRects, captureTimestampUS: nowUS,
                            nowUS: nowUS)
        }
    }
}

// MARK: - Video encoders

/// The mock codec, recording the bitrate caps it is given.
final class RecordingEncoder: VideoRegionEncoder {
    let inner: MockVideoEncoder
    private(set) var bitrateCaps: [Int?] = []

    init(codecID: UInt8 = MockVideoEncoder.mockCodecID) {
        inner = MockVideoEncoder(codecID: codecID)
    }

    var codecID: UInt8 { inner.codecID }
    func start(width: Int, height: Int,
               onFrame: @escaping (_ data: [UInt8], _ sync: Bool, _ config: [UInt8]?) -> Void) -> Bool {
        inner.start(width: width, height: height, onFrame: onFrame)
    }
    func encode(bgra: UnsafeRawBufferPointer, forceSync: Bool, timeUS: UInt64) {
        inner.encode(bgra: bgra, forceSync: forceSync, timeUS: timeUS)
    }
    func setBitrateCap(_ bitsPerSecond: Int?) { bitrateCaps.append(bitsPerSecond) }
    func stop() { inner.stop() }
}

/// The encoders a pair's host made (engine queue).
final class EncoderLog: @unchecked Sendable {
    var made: [RecordingEncoder] = []
}

// MARK: - The in-memory pair

/// A HostEngine and a ViewerEngine on one `InProcLink`, confined to `queue` (every call through `queue.sync`), as
/// vendor/glassact's `DarkoHarness`: nothing starts until `start()`, so a session can `configure` / `attach` first.
/// Records the control messages each side receives, in order.
final class DarkoPair: @unchecked Sendable {
    static let box = DirtyRect(x: 64, y: 64, width: 384, height: 384)

    let queue: DispatchQueue
    let link: InProcLink
    /// The Host's engine: the first, or the last in-session rebuild's (`rebuildHost`).
    private(set) var host: HostEngine
    let viewer: ViewerEngine
    let encoders = EncoderLog()
    var frame: TestFrame
    private(set) var hostReceived: [ControlMessage] = []
    private(set) var viewerReceived: [ControlMessage] = []
    private var hostDeframer = ControlDeframer()
    private var viewerDeframer = ControlDeframer()
    /// While set, control bytes toward that side wait here, in order (a stalled direction of the reliable stream);
    /// `releaseToHost` / `releaseToViewer` hand them over in one read, as QUIC does with a backlog.
    var holdsToHost = false
    var holdsToViewer = false
    /// When the Host's transport takes each control read in (the engine's `arrivedUS`): nil, the link's now. A test
    /// whose Host session judges arrivals on its own lease clock sets that clock here.
    var hostArrivals: (@Sendable () -> UInt64)?
    private var heldToHost = Data()
    private var heldToViewer = Data()

    var now: UInt64 { link.nowUS }

    /// A Viewer that takes HEVC-id streams (the mock's frames under HEVC's id, Glass Act Wave 10A's tests) and shows
    /// the reduced-HEVC bit (`WireCaps.videoReducedHEVC`) when `reducedHEVC`: a flat picture for any frame.
    static func hevcDecoders(reducedHEVC: Bool) -> ViewerVideoDecoders {
        ViewerVideoDecoders(caps: WireCaps.videoHEVC | (reducedHEVC ? WireCaps.videoReducedHEVC : 0)) { _ in FlatDecoder() }
    }

    final class FlatDecoder: VideoRegionDecoder {
        private var buffer: [UInt8] = []
        private var width = 0
        func start(codec: UInt8, config: [UInt8], width: Int, height: Int) -> Bool {
            self.width = width
            buffer = [UInt8](repeating: 0x40, count: width * height * 4)
            return true
        }
        func decode(_ data: [UInt8], sync: Bool,
                    onPixels: (_ pixels: UnsafeRawBufferPointer, _ bytesPerRow: Int) -> Void) -> Bool {
            buffer.withUnsafeBytes { onPixels($0, width * 4) }
            return true
        }
        func stop() {}
    }

    /// The mock codec's decoders, as a Viewer app's `ViewerVideoDecoders`.
    static let mockDecoders = ViewerVideoDecoders(caps: WireCaps.bit(forVideoCodec: MockVideoEncoder.mockCodecID)) {
        $0 == MockVideoEncoder.mockCodecID ? MockVideoDecoder() : nil
    }

    /// `wrap`: the Host app's `wrapEncoder` seam, applied to each video encoder. `viewerDecoders`: what the Viewer
    /// dials with (default: the mock codec when `video`).
    init(queue: DispatchQueue, width: Int, height: Int, video: Bool,
         viewerDecoders: ViewerVideoDecoders? = nil, hostCodecs: [UInt8] = [MockVideoEncoder.mockCodecID],
         av1FromGlassAct: Bool = false,
         wrap: ((any VideoRegionEncoder) -> any VideoRegionEncoder)? = nil) {
        self.queue = queue
        frame = TestFrame(width: width, height: height)
        link = InProcLink()
        let log = encoders
        host = HostEngine(width: width, height: height, transport: link.a,
                          videoEncoderFactory: video ? { codec in
                              let encoder = RecordingEncoder(codecID: codec)
                              log.made.append(encoder)
                              return wrap?(encoder) ?? encoder
                          } : nil,
                          videoCodecPreference: hostCodecs, videoAV1FromGlassAct: av1FromGlassAct)
        viewer = ViewerEngine(transport: link.b, videoDecoders: viewerDecoders ?? (video ? Self.mockDecoders : nil))
        link.a.onControl = { [weak self] data in
            guard let self else { return }
            if self.holdsToHost {
                self.heldToHost.append(data)
            } else {
                self.deliverToHost(data)
            }
        }
        link.b.onControl = { [weak self] data in
            guard let self else { return }
            if self.holdsToViewer {
                self.heldToViewer.append(data)
            } else {
                self.deliverToViewer(data)
            }
        }
        link.b.onDatagram = { [weak self] data in
            guard let self else { return }
            self.viewer.handleDatagram(data, nowUS: self.link.nowUS)
        }
        link.b.onVideo = { [weak self] data in
            guard let self else { return }
            self.viewer.handleVideo(data, nowUS: self.link.nowUS)
        }
    }

    /// What waited toward the Host (`holdsToHost`), in one read; the direction flows again. `arrivedUS`: when the
    /// Host's transport took it in (the engine's `arrivedUS`; default the link's now), as a Host whose engine queue
    /// gets to it later than it arrived.
    func releaseToHost(arrivedUS: UInt64? = nil) {
        holdsToHost = false
        let data = heldToHost
        heldToHost = Data()
        if !data.isEmpty { deliverToHost(data, arrivedUS: arrivedUS) }
    }

    /// What waited toward the Viewer (`holdsToViewer`), in one read; the direction flows again.
    func releaseToViewer() {
        holdsToViewer = false
        let data = heldToViewer
        heldToViewer = Data()
        if !data.isEmpty { deliverToViewer(data) }
    }

    private func deliverToHost(_ data: Data, arrivedUS: UInt64? = nil) {
        hostDeframer.append(data)
        while let event = hostDeframer.next() {
            if case .message(let m) = event { hostReceived.append(m) }
        }
        host.handleControl(data, nowUS: arrivedUS ?? hostArrivals?() ?? link.nowUS)
    }

    private func deliverToViewer(_ data: Data) {
        viewerDeframer.append(data)
        while let event = viewerDeframer.next() {
            if case .message(let m) = event { viewerReceived.append(m) }
        }
        viewer.handleControl(data, nowUS: link.nowUS)
    }

    /// The Host's in-session rebuild (§4.10), as the Host app's: a new engine at `width` × `height` on the same link,
    /// continuing the last one's session and frame numbering, set up by `configure` (the session's `configure`, say),
    /// then started: its HELLO goes, and the next `run` delivers it. No video. Queue-confined.
    func rebuildHost(width: Int, height: Int, configure: (HostEngine) -> Void) {
        let previous = host
        let engine = HostEngine(width: width, height: height, transport: link.a,
                                startFrameSeq: previous.currentFrameSeq)
        engine.continueSession(from: previous)
        host = engine
        frame = TestFrame(width: width, height: height)
        configure(engine)
        engine.start(nowUS: now)
    }

    /// The host's HELLO, and the handshake (control latency is 0 on this link).
    func start() {
        host.start(nowUS: 0)
        run(untilUS: 300_000)
    }

    /// Virtual time in 1 ms steps, ticking both engines.
    func run(untilUS: UInt64) {
        var t = now
        while t < untilUS {
            t = min(t + 1_000, untilUS)
            link.advance(toUS: t)
            viewer.tick(nowUS: link.nowUS)
            host.tick(nowUS: link.nowUS)
        }
    }

    func run(forMS ms: Int) { run(untilUS: now + UInt64(ms) * 1_000) }

    func encodeFrame(dirtyRects: [DirtyRect]? = nil) {
        frame.encode(host: host, dirtyRects: dirtyRects, nowUS: now)
    }

    /// Changes the 384² box every 20 ms (36 tiles: a region forms when video is allowed).
    func churn(_ rng: inout SplitMix64, ticks: Int) {
        let box = Self.box
        for _ in 0..<ticks {
            frame.fillRect(x: box.x, y: box.y, w: box.width, h: box.height, &rng)
            encodeFrame(dirtyRects: [box])
            run(untilUS: now + 20_000)
        }
    }

    func canvasMatchesFrame() -> Bool {
        guard viewer.overlayVisibleTileCount == 0 else { return false }
        return viewer.withCanvas { canvas in
            frame.bytes.withUnsafeBytes { expected in
                canvas.count == expected.count && memcmp(canvas.baseAddress, expected.baseAddress, expected.count) == 0
            }
        } ?? false
    }

    @discardableResult
    func settle(maxSimMS: Int = 60_000) -> Bool {
        var sinceEncodeMS = 16
        for _ in 0..<maxSimMS {
            if sinceEncodeMS >= 16 {
                encodeFrame()
                sinceEncodeMS = 0
                if host.openBatchCount == 0 && host.stats.lastTickQualifiedTiles == 0
                    && host.activeVideoRegionCount == 0 && host.pendingRepaintTiles == 0
                    && !host.keyframeInFlight
                    && link.pendingDatagramCount == 0 && link.pendingVideoCount == 0 {
                    return true
                }
            }
            run(untilUS: now + 1_000)
            sinceEncodeMS += 1
        }
        return false
    }

    /// The `DARKO_EXT` sub-ops the host received, in order.
    var darkoSubsToHost: [UInt8] {
        hostReceived.compactMap { if case .darkoExtension(let sub, _) = $0 { sub } else { nil } }
    }

    /// Where the first HELLO_OK is among the messages the host received.
    var helloOKIndex: Int? {
        hostReceived.firstIndex { if case .helloOK = $0 { true } else { false } }
    }

    func indexOfDarkoSub(_ sub: UInt8) -> Int? {
        hostReceived.firstIndex { if case .darkoExtension(let s, _) = $0 { s == sub } else { false } }
    }
}

// MARK: - Stand-ins for the transport and the output

/// The darko stream (`0xDA`) and the bulk stream (`0xDB`), kept apart. Droppable sends see a fake backlog
/// (`backlogFull`); the packet path is settable.
final class TestDarkoStream: DarkoStreamTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [Data] = []
    private var bulkChunks: [Data] = []
    private var droppedChunks = 0
    private var onReset: @Sendable () -> Void = {}
    private var onBulkReset: @Sendable () -> Void = {}
    private var path = PacketPathInfo.directUDP
    private var full = false
    /// Where the bytes go too (the Viewer's end of the stream). Set before anything is sent.
    let forward: (@Sendable (Data) -> Void)?
    /// Where the bulk stream's bytes go too.
    let bulkForward: (@Sendable (Data) -> Void)?

    init(forward: (@Sendable (Data) -> Void)? = nil, bulkForward: (@Sendable (Data) -> Void)? = nil) {
        self.forward = forward
        self.bulkForward = bulkForward
    }

    func sendDarkoStream(_ data: Data) {
        lock.lock()
        chunks.append(data)
        lock.unlock()
        forward?(data)
    }

    @discardableResult
    func sendDarkoStream(_ data: Data, maxUnsentBytes: Int) -> Bool {
        lock.lock()
        if full {
            droppedChunks += 1
            lock.unlock()
            return false
        }
        chunks.append(data)
        lock.unlock()
        forward?(data)
        return true
    }

    func setOnDarkoStreamReset(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        onReset = handler
        lock.unlock()
    }

    func sendDarkoBulkStream(_ data: Data) {
        lock.lock()
        bulkChunks.append(data)
        lock.unlock()
        bulkForward?(data)
    }

    func setOnDarkoBulkStreamReset(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        onBulkReset = handler
        lock.unlock()
    }

    var pathInfo: PacketPathInfo {
        get {
            lock.lock()
            defer { lock.unlock() }
            return path
        }
        set {
            lock.lock()
            path = newValue
            lock.unlock()
        }
    }

    /// The stream's backlog is past every cap: droppable sends are refused.
    var backlogFull: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return full
        }
        set {
            lock.lock()
            full = newValue
            lock.unlock()
        }
    }

    /// The stream broke (as `QUICTransport` reports it).
    func reset() {
        lock.lock()
        let handler = onReset
        lock.unlock()
        handler()
    }

    /// The bulk stream broke.
    func resetBulk() {
        lock.lock()
        let handler = onBulkReset
        lock.unlock()
        handler()
    }

    var sent: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return chunks
    }

    var bulkSent: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return bulkChunks
    }

    /// Droppable sends refused for the backlog.
    var dropped: Int {
        lock.lock()
        defer { lock.unlock() }
        return droppedChunks
    }

    /// Everything sent, deframed.
    var messages: [AudioStreamMessage] {
        var deframer = AudioStreamDeframer()
        var out: [AudioStreamMessage] = []
        for chunk in sent {
            deframer.append(chunk)
            while let event = deframer.next() {
                if case .message(let m) = event { out.append(m) }
            }
        }
        return out
    }

    /// The bulk stream's `OVERVIEW_THUMB` chunks, deframed.
    var thumbChunks: [OverviewThumbChunk] {
        var deframer = DarkoStreamDeframer()
        var out: [OverviewThumbChunk] = []
        for chunk in bulkSent {
            deframer.append(chunk)
            while let (type, body) = deframer.next() {
                if type == DarkoStreamType.overviewThumb.rawValue, let c = OverviewThumbChunk.decode(body: body) {
                    out.append(c)
                }
            }
        }
        return out
    }
}

/// The Viewer's output, recording what it is given.
final class RecordingPlayback: DarkoAudioPlayback, @unchecked Sendable {
    enum Event: Equatable {
        case started, ended, muted(Bool), foreground(Bool), picture(Int), message(AudioStreamMessage)
        case away(Bool), refresh(Double), streamFPS(Int), rtt(Int?), pictureInPicture(active: Bool, paused: Bool)
        case appLocked(Bool)
    }
    private let lock = NSLock()
    private var log: [Event] = []
    private var startedAway: [Bool] = []

    private func add(_ e: Event) {
        lock.lock()
        log.append(e)
        lock.unlock()
    }

    var events: [Event] {
        lock.lock()
        defer { lock.unlock() }
        return log
    }

    /// `away` of each `sessionStarted`.
    var startsAway: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return startedAway
    }

    var messages: [AudioStreamMessage] {
        events.compactMap { if case .message(let m) = $0 { m } else { nil } }
    }

    func sessionStarted(away: Bool) {
        lock.lock()
        startedAway.append(away)
        lock.unlock()
        add(.started)
    }
    func sessionEnded() { add(.ended) }
    func setMuted(_ on: Bool) { add(.muted(on)) }
    func setSceneForeground(_ on: Bool) { add(.foreground(on)) }
    func setPictureInPicture(active: Bool, paused: Bool) { add(.pictureInPicture(active: active, paused: paused)) }
    func setAppLocked(_ locked: Bool) { add(.appLocked(locked)) }
    func setAway(_ on: Bool) { add(.away(on)) }
    func setRefresh(_ seconds: Double) { add(.refresh(seconds)) }
    func setStreamFPS(_ fps: Int) { add(.streamFPS(fps)) }
    func rtt(median ms: Int?) { add(.rtt(ms)) }
    func picturePresented(captureTimestampsUS: [UInt64], presentedUS: UInt64) { add(.picture(captureTimestampsUS.count)) }
    func receive(_ message: AudioStreamMessage, arrivalUS: UInt64?) { add(.message(message)) }
}

/// What a test's `requestScaleChange` was asked for (main actor).
@MainActor
final class ScaleRequests {
    var requests: [Int?] = []
}

/// The Host's own capture state, as `HostControls.captureIsReduced` reports it (main actor).
@MainActor
final class HostCapture {
    var reduced = false
}

// MARK: - Waiting

extension DarkoHostSession.Options {
    /// Short debounces, the test tone, no lock monitor.
    static var forTests: DarkoHostSession.Options {
        DarkoHostSession.Options(stateDebounceSeconds: 0.08, statePollSeconds: 0.02, captureTargetDebounceSeconds: 0,
                                 testTone: true, watchesScreenLock: false)
    }
}

/// Lets every main-queue block queued so far run.
@MainActor
func drainMain() async {
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
        DispatchQueue.main.async { c.resume() }
    }
}

/// Runs the pair (virtual time) and the main queue (real time) until `condition` holds or `timeout` passes.
@MainActor
func waitUntil(_ pair: DarkoPair, timeout: Double = 15, stepMS: Int = 20,
               _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        pair.queue.sync { pair.run(forMS: stepMS) }
        await drainMain()
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

/// The lease's clock on both sides (monotonic µs), moved by the test.
final class LeaseClock: Sendable {
    private let now = OSAllocatedUnfairLock<UInt64>(initialState: 1_000_000)

    var nowUS: UInt64 { now.withLock { $0 } }

    func advance(ms: UInt64) {
        now.withLock { $0 += ms * 1000 }
    }
}
