import CoreGraphics
import Foundation
import os
import Testing
import GlassActWire
import GlassActCore
import GlassActSession
import GlassActTransport
import DarkoAudioHost
import DarkoAudioWire
import DarkoCore
@testable import DarkoHostEngine
@testable import DarkoViewerEngine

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
    let host: HostEngine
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

    /// A Viewer that takes HEVC-id streams (the mock's frames under HEVC's id) and shows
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

    /// `viewerDecoders`: what the Viewer dials with (default: the mock codec when `video`).
    init(queue: DispatchQueue, width: Int, height: Int, video: Bool,
         viewerDecoders: ViewerVideoDecoders? = nil, hostCodecs: [UInt8] = [MockVideoEncoder.mockCodecID],
         av1FromGlassAct: Bool = false) {
        self.queue = queue
        frame = TestFrame(width: width, height: height)
        link = InProcLink()
        let log = encoders
        host = HostEngine(width: width, height: height, transport: link.a,
                          videoEncoderFactory: video ? { codec in
                              let encoder = RecordingEncoder(codecID: codec)
                              log.made.append(encoder)
                              return encoder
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

    /// The `DARKO_EXT` sub-ops each side received, in order.
    var darkoSubsToHost: [UInt8] { hostReceived.compactMap(Self.darkoSub) }
    var darkoSubsToViewer: [UInt8] { viewerReceived.compactMap(Self.darkoSub) }

    private static func darkoSub(_ message: ControlMessage) -> UInt8? {
        if case .darkoExtension(let sub, _) = message { sub } else { nil }
    }

    /// Where the first HELLO_OK is among the messages the host received.
    var helloOKIndex: Int? {
        hostReceived.firstIndex { if case .helloOK = $0 { true } else { false } }
    }

    func indexOfDarkoSub(_ sub: UInt8) -> Int? { hostReceived.firstIndex { Self.darkoSub($0) == sub } }
}

// MARK: - Stand-ins for the transport and the output

/// The darko stream (`0xDA`) and the bulk stream (`0xDB`), kept apart. Droppable sends see a fake backlog
/// (`backlogFull`); the packet path is settable.
final class TestDarkoStream: DarkoStreamTransport, Sendable {
    private struct State {
        var sent: [Data] = []
        var bulkSent: [Data] = []
        var dropped = 0
        var onReset: @Sendable () -> Void = {}
        var onBulkReset: @Sendable () -> Void = {}
        var path = PacketPathInfo.directUDP
        var backlogFull = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    /// Where the bytes go too (the Viewer's end of the stream), and the bulk stream's.
    private let forward: (@Sendable (Data) -> Void)?
    private let bulkForward: (@Sendable (Data) -> Void)?

    init(forward: (@Sendable (Data) -> Void)? = nil, bulkForward: (@Sendable (Data) -> Void)? = nil) {
        self.forward = forward
        self.bulkForward = bulkForward
    }

    func sendDarkoStream(_ data: Data) {
        state.withLock { $0.sent.append(data) }
        forward?(data)
    }

    @discardableResult
    func sendDarkoStream(_ data: Data, maxUnsentBytes: Int) -> Bool {
        let full = state.withLock { s in
            if s.backlogFull { s.dropped += 1 }
            return s.backlogFull
        }
        if !full { sendDarkoStream(data) }
        return !full
    }

    func sendDarkoBulkStream(_ data: Data) {
        state.withLock { $0.bulkSent.append(data) }
        bulkForward?(data)
    }

    func setOnDarkoStreamReset(_ handler: @escaping @Sendable () -> Void) { state.withLock { $0.onReset = handler } }
    func setOnDarkoBulkStreamReset(_ handler: @escaping @Sendable () -> Void) {
        state.withLock { $0.onBulkReset = handler }
    }

    var pathInfo: PacketPathInfo {
        get { state.withLock { $0.path } }
        set { state.withLock { $0.path = newValue } }
    }
    /// The stream's backlog is past every cap: droppable sends are refused.
    var backlogFull: Bool {
        get { state.withLock { $0.backlogFull } }
        set { state.withLock { $0.backlogFull = newValue } }
    }

    /// The stream broke (as `QUICTransport` reports it), and the bulk stream.
    func reset() { state.withLock { $0.onReset }() }
    func resetBulk() { state.withLock { $0.onBulkReset }() }

    var sent: [Data] { state.withLock { $0.sent } }
    var bulkSent: [Data] { state.withLock { $0.bulkSent } }
    /// Droppable sends refused for the backlog.
    var dropped: Int { state.withLock { $0.dropped } }

    private static func frames(_ chunks: [Data]) -> [(type: UInt8, body: Data)] {
        var deframer = DarkoStreamDeframer()
        for chunk in chunks { deframer.append(chunk) }
        return deframer.drain()
    }

    /// Everything sent, deframed.
    var messages: [AudioStreamMessage] { Self.frames(sent).compactMap { AudioStreamMessage.parseBody(type: $0.type, $0.body) } }
    /// The bulk stream's `OVERVIEW_THUMB` chunks and `MENU_TREE`s, deframed.
    var thumbChunks: [OverviewThumbChunk] { Self.frames(bulkSent).compactMap { OverviewThumbChunk.decode(tlv: $0) } }
    var bulkTrees: [DarkoMenuBarTree] {
        Self.frames(bulkSent).compactMap {
            $0.type == DarkoStreamType.menuTree.rawValue ? DarkoMenuBarTree.decode(body: $0.body) : nil
        }
    }
    var bulkAppLists: [DarkoAppList] {
        Self.frames(bulkSent).compactMap {
            $0.type == DarkoStreamType.appList.rawValue ? DarkoAppList.decode(body: $0.body) : nil
        }
    }
}

private extension OverviewThumbChunk {
    static func decode(tlv: (type: UInt8, body: Data)) -> OverviewThumbChunk? {
        tlv.type == DarkoStreamType.overviewThumb.rawValue ? decode(body: tlv.body) : nil
    }
}

/// The Viewer's output, recording what it is given.
final class RecordingPlayback: DarkoAudioPlayback, Sendable {
    enum Event: Equatable, Sendable {
        case started(away: Bool), ended, muted(Bool), foreground(Bool), picture(Int), message(AudioStreamMessage)
        case away(Bool), refresh(Double), rtt(Int?), pictureInPicture(active: Bool, paused: Bool)
        case appLocked(Bool)
    }
    @MainActor var onRouteMuted: (() -> Void)?
    private let log = Log<Event>()

    init() {}

    var events: [Event] { log.all }
    var messages: [AudioStreamMessage] { events.compactMap { if case .message(let m) = $0 { m } else { nil } } }
    var packets: [AudioPacketsMessage] { messages.compactMap(\.packets) }

    func sessionStarted(away: Bool) { log.append(.started(away: away)) }
    func sessionEnded() { log.append(.ended) }
    func setMuted(_ on: Bool) { log.append(.muted(on)) }
    func setSceneForeground(_ on: Bool) { log.append(.foreground(on)) }
    func setPictureInPicture(active: Bool, paused: Bool) { log.append(.pictureInPicture(active: active, paused: paused)) }
    func setAppLocked(_ locked: Bool) { log.append(.appLocked(locked)) }
    func setAway(_ on: Bool) { log.append(.away(on)) }
    func setRefresh(_ seconds: Double) { log.append(.refresh(seconds)) }
    func rtt(median ms: Int?) { log.append(.rtt(ms)) }
    func picturePresented(captureTimestampsUS: [UInt64], presentedUS: UInt64) { log.append(.picture(captureTimestampsUS.count)) }
    func receive(_ message: AudioStreamMessage, arrivalUS: UInt64?) { log.append(.message(message)) }
}

extension AudioStreamMessage {
    var format: AudioFormatMessage? { if case .format(let f) = self { f } else { nil } }
    var packets: AudioPacketsMessage? { if case .packets(let p) = self { p } else { nil } }
}

/// The Mac's sound, made up: a steady tone in 10 ms chunks on the Host clock, from a timer on the pipeline's queue.
final class ToneSource: AudioSource, @unchecked Sendable {   // confined to `queue` once started
    var onPCM: (@Sendable (PCMChunk) -> Void)?
    var onStopped: (@Sendable (String) -> Void)?
    private let queue: DispatchQueue
    private let timer: any DispatchSourceTimer
    private static let samples = (0..<960).map { Float(0.03 * sin(2 * .pi * 500 * Double($0 / 2) / 48_000)) }

    init(queue: DispatchQueue) {
        self.queue = queue
        timer = DispatchSource.makeTimerSource(queue: queue)
    }

    func start() async throws {
        var next = HostClock.now()
        timer.setEventHandler { [weak self] in
            while next + 0.01 <= HostClock.now() {
                self?.onPCM?(PCMChunk(samples: Self.samples, channels: 2, sampleRate: 48_000, hostTime: next))
                next += 0.01
            }
        }
        timer.schedule(deadline: .now(), repeating: 0.01)
        timer.resume()
    }

    func stop() async {
        timer.cancel()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in queue.async { c.resume() } }
    }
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
    /// Short debounces.
    static var forTests: DarkoHostSession.Options {
        DarkoHostSession.Options(stateDebounceSeconds: 0.08, statePollSeconds: 0.02, captureTargetDebounceSeconds: 0)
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

/// Real time only (no engines to run).
@MainActor
func waitFor(timeout: Double = 10, _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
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

/// What happened, in order, from any thread.
final class Log<T: Sendable>: Sendable {
    private let entries = OSAllocatedUnfairLock<[T]>(initialState: [])

    func append(_ entry: T) { entries.withLock { $0.append(entry) } }
    var all: [T] { entries.withLock { $0 } }
}

extension Log<String> {
    func lines(with part: String) -> [String] { all.filter { $0.contains(part) } }
}

/// Holds its waiters back until `open()` (main).
@MainActor
final class Gate {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    private(set) var waiters = 0

    func wait() async {
        guard !isOpen else { return }
        waiters += 1
        await withCheckedContinuation { continuations.append($0) }
    }

    func open() {
        isOpen = true
        let waiting = continuations
        continuations = []
        for c in waiting { c.resume() }
    }
}

/// What a handler reads as it stands then, from either queue.
final class Flag: Sendable {
    private let state: OSAllocatedUnfairLock<Bool>

    var value: Bool {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }

    init(_ value: Bool) { state = OSAllocatedUnfairLock(initialState: value) }
}

// MARK: - The rig

struct TestInput: Equatable, Sendable {
    var kind: Int
    var x: Int
    var y: Int
    var a: Int
    var b: Int
}

/// One Host session and one Viewer session on a `DarkoPair` (no video), the darko and bulk streams forwarded to the
/// Viewer, the lease on a shared virtual clock (it never ages unless the test moves it; its heartbeat by hand), what
/// reached the Mac recorded.
@MainActor
final class Rig {
    /// Short timers; the lease's heartbeat by hand (`heartbeat()`).
    static var options: DarkoHostSession.Options {
        var o = DarkoHostSession.Options.forTests
        o.inputLeaseAutoHeartbeat = false
        o.lockPollSeconds = 0.05
        o.secureInputPollSeconds = 0.05
        o.overviewChunkIntervalSeconds = 0.02
        return o
    }

    let queue: DispatchQueue
    let pair: DarkoPair
    let stream: TestDarkoStream
    let host: DarkoHostSession
    let viewer: DarkoViewerSession
    let playback = RecordingPlayback()
    let clock = LeaseClock()
    let hostLog = Log<String>()
    let viewerLog = Log<String>()
    /// When each bulk TLV went.
    let bulkTimes = Log<Date>()
    let initialRateLimit: RateLimit
    private let configure: @Sendable (HostEngine) -> Void

    private let realInputs = Log<TestInput>()
    private let syntheticInputs = Log<(input: TestInput, generation: UInt16?)>()
    /// What reached the Mac: the engine's `onInput`, and the session's synthetic releases with the lease generation in
    /// force as each was injected.
    var real: [TestInput] { realInputs.all }
    var synthetic: [TestInput] { syntheticInputs.all.map(\.input) }
    var releaseGenerations: [UInt16?] { syntheticInputs.all.map(\.generation) }

    /// What the Viewer session reported, in order.
    private(set) var trees: [DarkoMenuBarTree] = []
    private(set) var results: [DarkoMenuBarResult] = []
    private(set) var overviewStates: [DarkoOverviewState] = []
    private(set) var thumbs: [OverviewThumbAssembler.Thumbnail] = []
    private(set) var curtainStates: [DarkoCurtainState] = []
    private(set) var unlockResults: [DarkoUnlockResult] = []
    private(set) var pauses: [ViewerInputPauseReason] = []
    private(set) var appLists: [DarkoAppList] = []
    private(set) var launchResults: [DarkoAppLaunchResult] = []
    private(set) var textResults: [DarkoHumanTextResult] = []
    /// The Host's gate each time the Viewer's reopened.
    private(set) var resumedOn: [HostInputLeaseGate?] = []

    /// `arrivalsOnClock`: the Host judges each arrival as stamped, on the lease clock (the pair's control reads arrive
    /// on it). `sendControl`: the lease queue's direct send. `displayMode`: the Host's display modes (none known).
    /// `isSecureInput`: whether a password field has the Mac's keyboard (never).
    init(_ label: String, options: DarkoHostSession.Options = Rig.options, viewerFeatures: DarkoFeatures = .all,
         audio: Bool = false, peer: DarkoPeer = DarkoPeer(),
         capturer: any OverviewCapturing = FakeCapturer(displays: [], imageBytes: 0), path: PacketPathInfo = .directUDP,
         linkRTT: DarkoHostSession.LinkRTTLookup? = nil, arrivalsOnClock: Bool = false,
         sendControl: (@Sendable (Data) -> Void)? = nil,
         displayMode: @escaping DarkoHostSession.DisplayModeLookup = { _ in nil },
         isSecureInput: @escaping DarkoHostSession.SecureInputLookup = { false },
         makeAudioSource: DarkoHostSession.AudioSourceMaker? = nil,
         fileDropFolder: URL = DarkoHostSession.receivedFilesFolder) {
        let queue = DispatchQueue(label: "test.engine.\(label)")
        let clock = clock, viewerLog = viewerLog, hostLog = hostLog, bulkTimes = bulkTimes
        let realInputs = realInputs, syntheticInputs = syntheticInputs
        let viewer = DarkoViewerSession(fidelityMode: .hybridAuto, audioEnabled: audio, features: viewerFeatures,
                                        playback: playback, leaseClock: { clock.nowUS })
        viewer.onLog = { viewerLog.append($0) }
        let stream = TestDarkoStream(forward: { [weak viewer] data in
            viewer?.receiveDarkoStream(data, arrivalUS: MonotonicClock.nowUS)
        }, bulkForward: { [weak viewer] data in
            bulkTimes.append(Date())
            viewer?.receiveDarkoBulkStream(data)
        })
        stream.pathInfo = path
        let pair = queue.sync { DarkoPair(queue: queue, width: 256, height: 256, video: false) }
        let host = DarkoHostSession(encodeQueue: queue, options: options, makeAudioSource: makeAudioSource,
                                    clock: { clock.nowUS }, arrivalsOnClock: arrivalsOnClock,
                                    overviewCapturer: capturer, screenRecordingAllowed: { true },
                                    displayMode: displayMode, isSecureInput: isSecureInput, fileDropFolder: fileDropFolder)
        host.onLog = { hostLog.append($0) }
        host.sessionBegan(darkoStream: stream, peer: peer)
        configure = { [weak host] engine in
            engine.onInput = { kind, x, y, a, b in realInputs.append(TestInput(kind: kind, x: x, y: y, a: a, b: b)) }
            host?.configure(engine: engine, darkoStream: stream, linkRTT: linkRTT, sendControl: sendControl,
                            injectSyntheticRelease: { kind, x, y, a, b in
                                syntheticInputs.append((TestInput(kind: Int(kind), x: Int(x), y: Int(y), a: Int(a),
                                                                  b: Int(b)), host?.inputLeaseStatus?.generation))
                            }) { _ in }
        }
        initialRateLimit = queue.sync { pair.host.rateLimit }
        self.queue = queue
        self.pair = pair
        self.stream = stream
        self.host = host
        self.viewer = viewer
        viewer.onMenuBarTree = { [weak self] in self?.trees.append($0) }
        viewer.onMenuBarResult = { [weak self] in self?.results.append($0) }
        viewer.onOverviewState = { [weak self] in self?.overviewStates.append($0) }
        viewer.onOverviewThumb = { [weak self] in self?.thumbs.append($0) }
        viewer.onCurtainState = { [weak self] in self?.curtainStates.append($0) }
        viewer.onUnlockResult = { [weak self] in self?.unlockResults.append($0) }
        viewer.onAppList = { [weak self] in self?.appLists.append($0) }
        viewer.onAppLaunchResult = { [weak self] in self?.launchResults.append($0) }
        viewer.onHumanTextResult = { [weak self] in self?.textResults.append($0) }
        viewer.onInputLeasePaused = { [weak self] in self?.pauses.append($0) }
        viewer.onInputLeaseResumed = { [weak self] in self?.resumedOn.append(self?.host.inputLeaseStatus) }
        onQueue { [configure] pair in
            if arrivalsOnClock { pair.hostArrivals = { clock.nowUS } }
            configure(pair.host)
        }
        viewer.attach(engine: pair.viewer, queue: queue)
    }

    /// `body` on the engines' queue.
    @discardableResult
    func onQueue<R: Sendable>(_ body: @Sendable (DarkoPair) -> R) -> R {
        let pair = pair
        return queue.sync { body(pair) }
    }

    /// The handshake; then (`pictureShown`) the headless Viewer's first picture of the grid, the static desktop the
    /// lease's checkpoint then stands for.
    func start(pictureShown: Bool = true) {
        onQueue { $0.start() }
        if pictureShown { viewer.pictureReady() }
    }

    /// Starts, waits for both sides to agree on the features and, with the lease in force, opens its gate.
    func startAndOpen() async throws {
        start()
        try #require(await until {
            self.host.viewerHello != nil && self.viewer.hostExtHello != nil
                && self.viewer.activeFeatures == self.host.activeFeatures
        }, "EXT_HELLO both ways")
        try await openLease()
    }

    /// With the lease in force: the first lease, then a second (the unchanged desktop's checkpoint), the resync and
    /// its ack, so the Viewer's gate opens and the Host admits its stamps. Nothing without the lease.
    func openLease() async throws {
        guard viewer.activeFeatures.contains(.inputLease) else { return }
        try #require(await until { self.viewer.inputLeaseCounters.leasesReceived >= 1 }, "INPUT_LEASE after EXT_HELLO")
        heartbeat()
        try #require(await until { self.isOpen }, "the lease gate open")
    }

    /// The Viewer's gate is open and the Host admits its stamps.
    var isOpen: Bool { viewer.inputLeaseOpen && host.inputLeaseStatus?.awaitingResync == false }
    /// INPUT the Host's gate refused, whatever the reason.
    var refused: Int { host.inputDropReasons.values.reduce(0, +) }

    /// Runs the pair (virtual time) and the main queue (real time) until `condition` holds or `timeout` passes.
    func until(timeout: Double = 15, _ condition: @MainActor () -> Bool) async -> Bool {
        await waitUntil(pair, timeout: timeout, condition)
    }

    /// Runs the pair and the main queue for `seconds`.
    func idle(_ seconds: Double) async { _ = await until(timeout: seconds) { false } }

    /// The pair's virtual time, on its queue only: nothing on main runs.
    func runQueueOnly(ms: Int) { onQueue { $0.run(forMS: ms) } }

    func end() {
        viewer.detach()
        host.sessionEnded()
    }

    /// One heartbeat now: the held-input watchdog, then `INPUT_LEASE`.
    func heartbeat() {
        let host = host
        queue.sync { host.heartbeatInputLease() }
    }

    /// One input as `ViewerController` sends it: the session's verdict and stamp here, the send on the engines' queue.
    /// False when dropped.
    @discardableResult
    func send(_ kind: UInt8, x: Int = 0, y: Int = 0, a: Int = 0, b: Int = 0) -> Bool {
        let action = viewer.prepareInput(kind: kind, x: Int32(x), y: Int32(y), a: Int32(a), b: Int32(b))
        if case .drop = action { return false }
        queue.async { [pair] in
            if case let .allowWithPrefixExtension(sub, body) = action {
                pair.viewer.sendInput(kind: kind, x: x, y: y, a: a, b: b, afterDarkoExtension: sub, body: body)
            } else {
                pair.viewer.sendInput(kind: kind, x: x, y: y, a: a, b: b)
            }
        }
        return true
    }

    /// One `DARKO_EXT` straight from the Viewer's engine, past the session's feature checks.
    func sendRaw(_ message: DarkoExtMessage) {
        onQueue { $0.viewer.sendDarkoExtension(sub: message.sub, body: message.encodePayload()) }
    }

    /// How many `DARKO_EXT` of this sub-op each side received.
    func toViewer(_ sub: UInt8) -> Int { onQueue { $0.darkoSubsToViewer.count { $0 == sub } } }
    func toHost(_ sub: UInt8) -> Int { onQueue { $0.darkoSubsToHost.count { $0 == sub } } }

    /// The Viewer → Host direction stalls (what the Viewer sends waits on the link, in order), and flows again: what
    /// waited arrives in one read, taken in by the Host's transport at `arrivedUS` (default now).
    func holdViewerSends() { onQueue { $0.holdsToHost = true } }
    func releaseViewerSends(arrivedUS: UInt64? = nil) { onQueue { $0.releaseToHost(arrivedUS: arrivedUS) } }
    /// The Host → Viewer direction, likewise: the whole backlog in one read, as QUIC hands it over after a blackout.
    func holdHostSends() { onQueue { $0.holdsToViewer = true } }
    func releaseHostSends() { onQueue { $0.releaseToViewer() } }

    /// A total blackout: everything sent either way vanishes while on.
    func silence(_ on: Bool) {
        onQueue {
            $0.link.silenceAToB = on
            $0.link.silenceBToA = on
        }
    }

    /// A RESIZE as the Host's engine hands it to the Host app (the session sees it first).
    func resizeRequested(mode: UInt8, width: Int, height: Int) {
        onQueue { $0.host.onResizeRequested?(Int(mode), width, height, 2) }
    }

    /// The Host's in-session rebuild: a new engine on the same connection (`configure` again).
    func rebuild(width: Int, height: Int) {
        queue.sync { [queue, configure] in
            configure(DarkoPair(queue: queue, width: width, height: height, video: false).host)
        }
    }
}

/// All Screens' snapshots, made up: each display's image is a pattern of `imageBytes` bytes.
final class FakeCapturer: OverviewCapturing, Sendable {
    private struct State {
        var displays: [UInt32]
        var imageBytes: Int
        var excluded: [Set<UInt32>] = []
        var excludedWindows: [Set<CGWindowID>] = []
        var captures = 0
    }
    private let state: OSAllocatedUnfairLock<State>

    init(displays: [UInt32], imageBytes: Int) {
        state = OSAllocatedUnfairLock(initialState: State(displays: displays, imageBytes: imageBytes))
    }

    var imageBytes: Int {
        get { state.withLock { $0.imageBytes } }
        set { state.withLock { $0.imageBytes = newValue } }
    }

    var excludedSets: [Set<UInt32>] { state.withLock { $0.excluded } }
    /// The windows each capture left out.
    var excludedWindowSets: [Set<CGWindowID>] { state.withLock { $0.excludedWindows } }
    var captureCount: Int { state.withLock { $0.captures } }

    static func image(displayID: UInt32, bytes: Int) -> Data {
        Data((0..<bytes).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(displayID) &* 7) })
    }

    func displayIDs(excluding excluded: Set<UInt32>) async throws -> [UInt32] {
        state.withLock { s in
            s.excluded.append(excluded)
            return s.displays.filter { !excluded.contains($0) }
        }
    }

    func capture(displayID: UInt32, maxSide: Int, quality: Double,
                 excludingWindows excludedWindows: Set<CGWindowID>) async throws -> OverviewCapture {
        let bytes = try state.withLock { s -> Int in
            guard s.displays.contains(displayID) else { throw OverviewCaptureError.noSuchDisplay(displayID) }
            s.captures += 1
            s.excludedWindows.append(excludedWindows)
            return s.imageBytes
        }
        return OverviewCapture(image: Self.image(displayID: displayID, bytes: bytes), width: 320, height: 200,
                               capturedAtUS: 1)
    }
}
