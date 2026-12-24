// darko-display (MIT). This device as the Mac's microphone (Use as Mac Mic): the microphone's sound, encoded on this
// device, goes to the Mac while it is on, and nowhere else. `RemoteMicPolicy` says when it may start and what ends it;
// ended, by anything at all, it never starts again by itself.
import AVFAudio
import DarkoAudioCodec
import DarkoAudioPlayout
import DarkoCore
import Foundation
import Observation
import Synchronization

/// The microphone, as `MonoAudioEncoder`'s packets.
@MainActor
protocol RemoteMicCapturing: AnyObject {
    /// Opens it, asking for permission the first time, and returns the codec's cookie. `onPackets` gets 20 ms at a time,
    /// on a queue of its own; `onLost`, the system taking the microphone or changing where it hears from.
    func start(onPackets: @escaping @Sendable ([Data]) -> Void,
               onLost: @escaping @MainActor (RemoteMicPolicy.Event) -> Void) async throws -> Data
    /// Closes it at once.
    func stop()
    /// Returns once a microphone closed has let go of the app's audio session.
    func closed() async
}

@MainActor @Observable
final class RemoteMicEngine {
    enum State: Equatable {
        case off
        /// The microphone opens, and the Mac is asked. Nothing is sent yet.
        case starting
        /// The Mac's apps hear this device.
        case live
    }

    /// What the engine needs of its session.
    struct Session {
        var conditions: () -> RemoteMicConditions
        /// The person lets the Mac start it.
        var macMayStart: () -> Bool
        var sendStart: (DarkoRemoteMicStart) -> Bool
        var sendAudio: (DarkoRemoteMicAudio) -> Bool
        var sendStop: (DarkoRemoteMicStop) -> Bool
        /// The Mac's sound here is muted while the microphone could hear it.
        var muteMac: (Bool) -> Void
        /// Stops dictation, and waits until it has let go of the microphone.
        var stopDictation: () -> Void
        var dictationClosed: () async -> Void
    }

    private(set) var state = State.off
    private(set) var policy = RemoteMicPolicy()
    /// Why it isn't on, or stopped by itself: shown for a while.
    private(set) var notice: String?
    /// The system asks the person for the microphone: the app isn't in front meanwhile, and that ends nothing.
    private(set) var askingPermission = false

    @ObservationIgnored var session: Session?
    @ObservationIgnored private let capture: any RemoteMicCapturing
    @ObservationIgnored private var opening: Task<Void, Never>?
    @ObservationIgnored private var noticeWork: Task<Void, Never>?
    @ObservationIgnored private var startSeq: UInt16 = 0
    /// The next packet's number.
    @ObservationIgnored private var packetSeq: UInt32 = 0

    static let noticeSeconds: TimeInterval = 6
    /// Longer than the Mac needs to switch its microphone.
    static let answerSeconds: TimeInterval = 5

    init(capture: any RemoteMicCapturing) { self.capture = capture }

    var isOn: Bool { state != .off }

    /// "Your Mac is listening" shows.
    var asks: Bool { session.map { policy.asks($0.conditions()) } ?? false }

    // MARK: Starting

    /// The person starts it.
    func start() {
        guard !isOn, let session else { return }
        session.stopDictation()
        let id = UInt32.random(in: 1 ... .max), conditions = session.conditions()
        if let refusal = policy.start(sessionID: id, conditions) {
            return say(Self.words(refusal, reason: conditions.caps?.reason ?? ""))
        }
        open(id, session, automatic: false)
    }

    /// The Mac starts it, where both sides' settings let it. Looked at whenever something it depends on changes.
    func startForMacIfAllowed() {
        guard !isOn, let session, policy.startForMac(sessionID: UInt32.random(in: 1 ... .max),
                                                     allowedHere: session.macMayStart(), session.conditions()) else {
            return
        }
        open(policy.sessionID, session, automatic: true)
    }

    /// Revalidates that an in-flight start may still open or transmit (`ignoreForeground`: returning from the system's
    /// microphone-permission sheet, which transiently covers the scene; a real background already ended the start).
    private func mayFinishOpening(_ session: Session, automatic: Bool, ignoreForeground: Bool) -> Bool {
        var conditions = session.conditions()
        if ignoreForeground { conditions.foreground = true }
        guard RemoteMicPolicy.refusal(conditions) == nil else { return false }
        if automatic {
            guard session.macMayStart(),
                  conditions.caps?.mode == .always,
                  conditions.caps?.listeningNow == true else { return false }
        }
        return true
    }

    private func abortPendingStart() {
        state = .off
        opening?.cancel()
        opening = nil
        capture.stop()
        session?.muteMac(false)
        policy.cancelPendingStart()
    }

    private func open(_ id: UInt32, _ session: Session, automatic: Bool) {
        state = .starting
        say(nil)
        session.muteMac(true)
        startSeq &+= 1
        packetSeq = 0
        let seq = startSeq
        opening = Task { [weak self, capture] in
            await session.dictationClosed()
            do {
                guard let self, !Task.isCancelled, self.state == .starting, self.policy.sessionID == id else { return }
                guard self.mayFinishOpening(session, automatic: automatic, ignoreForeground: false) else {
                    return self.abortPendingStart()
                }
                defer { self.askingPermission = false }
                let wasAskingPermission = AVAudioApplication.shared.recordPermission == .undetermined
                self.askingPermission = wasAskingPermission
                let cookie = try await capture.start(
                    onPackets: { [weak self] packets in
                        DispatchQueue.main.async { MainActor.assumeIsolated { self?.send(packets, session: id) } }
                    },
                    onLost: { [weak self] event in self?.end(event) })
                self.askingPermission = false
                guard !Task.isCancelled, self.state == .starting, self.policy.sessionID == id else {
                    capture.stop()
                    return
                }
                guard self.mayFinishOpening(session, automatic: automatic, ignoreForeground: wasAskingPermission) else {
                    return self.abortPendingStart()
                }
                guard let start = DarkoRemoteMicStart(seq: seq, sessionID: id, cookie: cookie), session.sendStart(start) else {
                    return self.fail("The Mac can’t be asked right now.")
                }
                try await Task.sleep(for: .seconds(Self.answerSeconds))
                if self.state == .starting, self.policy.sessionID == id { self.fail("The Mac didn’t answer.") }
            } catch {
                if !Task.isCancelled { self?.fail((error as? MicrophoneProblem)?.text ?? error.localizedDescription) }
            }
        }
    }

    /// The Mac answered a start, or ended the session.
    func stateArrived(_ answer: DarkoRemoteMicState) {
        guard isOn, answer.sessionID == policy.sessionID else { return }
        if answer.status == .active {
            opening?.cancel()
            state = .live
        } else {
            fail(Self.words(answer.status, note: answer.note))
        }
    }

    func capsArrived(_ caps: DarkoRemoteMicCaps?) {
        policy.capsArrived(caps)
        if caps != nil { startForMacIfAllowed() }
    }

    private func send(_ packets: [Data], session id: UInt32) {
        guard state == .live, id == policy.sessionID else { return }
        // Numbered whether or not they go: the Mac hears a gap as one.
        let seq = packetSeq
        packetSeq &+= UInt32(packets.count)
        guard let audio = DarkoRemoteMicAudio(sessionID: id, seq: seq, packets: packets.map { [UInt8]($0) }) else { return }
        _ = session?.sendAudio(audio)
    }

    // MARK: Ending

    func stop() { end(.stopTapped) }

    /// Waits until a microphone that was closed is free for something else.
    func microphoneClosed() async { await capture.closed() }

    /// The person closed "Your Mac is listening".
    func dismissAsk() { policy.dismissed() }

    /// Something ends it (nothing while it is off).
    func end(_ event: RemoteMicPolicy.Event) {
        guard let stop = policy.end(event) else { return }
        state = .off
        opening?.cancel()
        opening = nil
        capture.stop()
        session?.muteMac(false)
        if let reason = stop.tell { _ = session?.sendStop(DarkoRemoteMicStop(sessionID: stop.sessionID, reason: reason)) }
        say(Self.words(event))
    }

    private func fail(_ words: String) {
        end(.hostEnded)
        say(words)
    }

    private func say(_ words: String?) {
        noticeWork?.cancel()
        notice = words
        if words != nil { noticeWork = after(Self.noticeSeconds) { [weak self] in self?.notice = nil } }
    }

    // MARK: Words

    private static func words(_ refusal: RemoteMicRefusal, reason: String) -> String {
        switch refusal {
        case .notConnected: "Connect to a Mac first."
        case .notOffered: "This Mac can’t use this device’s microphone. Update Darko Host on it."
        case .background, .appLocked: "Open Darko first."
        case .macLocked: "The Mac is locked."
        case .dictating: "Dictation has the microphone."
        case .offOnHost: "Remote Mic is off in Darko Host on the Mac."
        case .driverMissing: words(.driverMissing, note: "")
        case .notAllowed: reason.isEmpty ? "This device may only watch this Mac." : reason
        }
    }

    private static func words(_ status: DarkoRemoteMicStatus, note: String) -> String {
        switch status {
        case .off, .active: "The Mac stopped using this microphone."
        case .driverMissing: "The Mac needs Darko Microphone: install it from Darko Host’s menu there."
        case .disabledOnHost: "Remote Mic is off in Darko Host on the Mac."
        case .notAllowed: "This device may only watch this Mac."
        case .locked: "Mic off: the Mac is locked."
        case .busyOtherMic: note.isEmpty ? "The Mac is recording from another microphone."
            : "The Mac is recording from “\(note)”."
        case .leaseExpired: "Mic off: the connection stalled."
        case .failed: note.isEmpty ? "The Mac couldn’t use this microphone." : note
        }
    }

    /// Why it stopped by itself (nil: the person knows).
    private static func words(_ event: RemoteMicPolicy.Event) -> String? {
        switch event {
        case .stopTapped, .dictationStarted, .appLocked, .disconnected, .hostEnded: nil
        case .leftForeground: "Mic off: Darko left the screen."
        case .macLocked: "Mic off: the Mac is locked."
        case .audioInterrupted: "Mic off: something else took the microphone."
        case .audioRouteChanged: "Mic off: the microphone changed."
        case .demotedToViewOnly: "This device may only watch this Mac."
        }
    }
}

/// The microphone couldn't be opened, in words.
struct MicrophoneProblem: Error { var text: String }

/// This device's own microphone.
@MainActor
final class DeviceMicrophone: RemoteMicCapturing {
    private var engine: AVAudioEngine?
    private var packer: MicrophonePacker?
    private var observers: [any NSObjectProtocol] = []
    private var holdsSession = false
    private var onLost: (@MainActor (RemoteMicPolicy.Event) -> Void)?
    /// The one open now: another window's session takes it over.
    private static weak var current: DeviceMicrophone?
    /// The audio session's calls, which may block: one after the other, off main.
    private static let sessionQueue = DispatchQueue(label: "darko.remote-mic.session", qos: .userInitiated)

    func start(onPackets: @escaping @Sendable ([Data]) -> Void,
               onLost: @escaping @MainActor (RemoteMicPolicy.Event) -> Void) async throws -> Data {
        guard await AVAudioApplication.requestRecordPermission() else {
            throw MicrophoneProblem(text: "Allow the microphone for Darko in Settings › Privacy & Security.")
        }
        try Task.checkCancellation()
        if let other = Self.current, other !== self { other.onLost?(.audioInterrupted) }
        Self.current = self
        self.onLost = onLost
        holdsSession = true
        do {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
                Self.sessionQueue.async { done.resume(with: Result { try AudioOutput.holdSessionForMicrophone() }) }
            }
            try Task.checkCancellation() // (`stop` has given the session back already)
            return try open(onPackets, onLost)
        } catch {
            if !Task.isCancelled { stop() }
            throw error
        }
    }

    private func open(_ onPackets: @escaping @Sendable ([Data]) -> Void,
                      _ onLost: @escaping @MainActor (RemoteMicPolicy.Event) -> Void) throws -> Data {
        let engine = AVAudioEngine()
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw MicrophoneProblem(text: "This device has no microphone to use.")
        }
        let packer = try MicrophonePacker(sampleRate: format.sampleRate, onPackets: onPackets)
        let sink = packer.makeSink()
        engine.attach(sink)
        try engine.connectNode(engine.inputNode, to: sink, format: format)
        engine.prepare()
        try engine.start()
        packer.start()
        self.engine = engine
        self.packer = packer
        watch(engine, onLost)
        return packer.cookie
    }

    /// Another window starting local dictation ends whichever window currently holds the microphone for the Mac.
    static func stopCurrentForDictation() {
        current?.onLost?(.dictationStarted)
    }

    /// Waits until any pending release on `sessionQueue` has finished.
    static func waitUntilSessionReleased() async {
        await withCheckedContinuation { done in Self.sessionQueue.async { done.resume() } }
    }

    /// The system deactivating the session (a call, Siri, another app), its media services restarting, headphones coming
    /// or going, input configuration changes, or another category than this one's. Teardown is dispatched asynchronously
    /// and scoped to `engine` so `AVAudioEngineConfigurationChangeNotification` never deadlocks on synchronous stop.
    private func watch(_ engine: AVAudioEngine, _ onLost: @escaping @MainActor (RemoteMicPolicy.Event) -> Void) {
        func on(_ name: Notification.Name, _ object: AnyObject? = nil,
                _ event: @escaping @Sendable (Notification) -> RemoteMicPolicy.Event?) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) {
                [weak self, weak engine] note in
                guard let event = event(note) else { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, let engine, self.engine === engine else { return }
                        onLost(event)
                    }
                }
            })
        }
        on(AVAudioSession.didBecomeInactiveNotification) { note in
            let context = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
            return context?.source == .app ? nil : .audioInterrupted
        }
        on(AVAudioSession.mediaServicesWereResetNotification) { _ in .audioInterrupted }
        on(.AVAudioEngineConfigurationChange, engine) { _ in .audioRouteChanged }
        on(AVAudioSession.routeChangeNotification) { note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                .flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            switch reason {
            case .newDeviceAvailable, .oldDeviceUnavailable, .override, .routeConfigurationChange:
                return .audioRouteChanged
            // This start's own change of category reports itself here too.
            case .categoryChange: return AVAudioSession.sharedInstance().category == .playAndRecord ? nil : .audioRouteChanged
            default: return nil
            }
        }
    }

    func stop() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        onLost = nil
        if Self.current === self { Self.current = nil }
        packer?.stop()
        packer = nil
        engine?.stop()
        engine = nil
        guard holdsSession else { return }
        holdsSession = false
        Self.sessionQueue.async { AudioOutput.releaseSessionForMicrophone() }
    }

    func closed() async { await withCheckedContinuation { done in Self.sessionQueue.async { done.resume() } } }
}

/// The microphone's frames, from the audio thread, into 48 kHz mono packets, two (20 ms) at a time.
private final class MicrophonePacker: @unchecked Sendable {   // `ring` crosses threads by its atomics; the rest is `queue`'s
    private final class Ring: @unchecked Sendable {
        static let capacity = 1 << 15   // ~0.7 s
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        let written = Atomic<Int>(0)
        let read = Atomic<Int>(0)
        deinit { samples.deallocate() }

        /// The audio thread: no lock, no allocation. A full ring drops what comes.
        func write(_ frames: UnsafePointer<Float>, _ count: Int) {
            let at = written.load(ordering: .relaxed)
            guard at + count - read.load(ordering: .acquiring) <= Self.capacity else { return }
            for i in 0 ..< count { samples[(at + i) % Self.capacity] = frames[i] }
            written.store(at + count, ordering: .releasing)
        }

        func drain() -> [Float] {
            let at = read.load(ordering: .relaxed), end = written.load(ordering: .acquiring)
            defer { read.store(end, ordering: .releasing) }
            return (at ..< end).map { samples[$0 % Self.capacity] }
        }
    }

    private let ring = Ring()
    private let queue = DispatchQueue(label: "darko.remote-mic", qos: .userInteractive)
    private let timer: any DispatchSourceTimer
    private let encoder: MonoAudioEncoder
    /// From the microphone's own rate, when it isn't 48 kHz.
    private let resampler: Resampler?
    private let onPackets: @Sendable ([Data]) -> Void
    private var frames: [Float] = []
    private var packets: [Data] = []

    let cookie: Data

    init(sampleRate: Double, onPackets: @escaping @Sendable ([Data]) -> Void) throws {
        encoder = try MonoAudioEncoder()
        cookie = encoder.cookie
        resampler = sampleRate == MonoAudioEncoder.sampleRate ? nil : try Resampler(from: sampleRate)
        self.onPackets = onPackets
        timer = DispatchSource.makeTimerSource(queue: queue)
    }

    /// The node the engine hands each buffer to. (Made here, not on main: the block runs on the audio thread.)
    nonisolated func makeSink() -> AVAudioSinkNode {
        let ring = ring
        return AVAudioSinkNode { _, frameCount, buffers in
            // Deinterleaved, as every engine node's format: the first buffer is the first channel.
            if let first = buffers.pointee.mBuffers.mData {
                ring.write(first.assumingMemoryBound(to: Float.self), Int(frameCount))
            }
            return noErr
        }
    }

    func start() {
        timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.pack() }
        timer.resume()
    }

    func stop() { timer.cancel() }

    private func pack() {
        let heard = ring.drain()
        frames += resampler?.convert(heard) ?? heard
        let block = MonoAudioEncoder.framesPerPacket
        while frames.count >= block {
            if let packet = encoder.encode(Array(frames.prefix(block))) { packets.append(packet) }
            frames.removeFirst(block)
        }
        while packets.count >= 2 {
            onPackets(Array(packets.prefix(2)))
            packets.removeFirst(2)
        }
    }

    /// Mono Float32 at any rate, to 48 kHz.
    private final class Resampler {
        private let converter: AVAudioConverter
        private let input: AVAudioFormat, output: AVAudioFormat

        init(from sampleRate: Double) throws {
            guard let input = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
                  let output = AVAudioFormat(standardFormatWithSampleRate: MonoAudioEncoder.sampleRate, channels: 1),
                  let converter = AVAudioConverter(from: input, to: output) else {
                throw MicrophoneProblem(text: "This microphone’s sound can’t be used.")
            }
            (self.input, self.output, self.converter) = (input, output, converter)
        }

        func convert(_ frames: [Float]) -> [Float] {
            let room = AVAudioFrameCount(Double(frames.count) * output.sampleRate / input.sampleRate) + 64
            guard !frames.isEmpty,
                  let from = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(frames.count)),
                  let to = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: room) else { return [] }
            from.frameLength = AVAudioFrameCount(frames.count)
            from.floatChannelData![0].update(from: frames, count: frames.count)
            nonisolated(unsafe) var next: AVAudioPCMBuffer? = from
            converter.convert(to: to, error: nil) { _, status in
                defer { next = nil }
                status.pointee = next == nil ? .noDataNow : .haveData
                return next
            }
            return Array(UnsafeBufferPointer(start: to.floatChannelData![0], count: Int(to.frameLength)))
        }
    }
}
