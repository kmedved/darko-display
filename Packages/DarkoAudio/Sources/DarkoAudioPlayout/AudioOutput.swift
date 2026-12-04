// DarkoAudio — the Mac's sound on the Viewer: AUDIO_FORMAT / AUDIO_PACKETS in, through the playout model
// and the decoder, onto an AVAudioPlayerNode → the main mixer → the output. iOS and macOS.
//
// Derived from Sill (https://github.com/Saffsanity/sill @16a7d44): iOSClient/AudioOutput.swift.
// Copyright 2026 Noah Saffer. Licensed under the Apache License, Version 2.0 (see LICENSE and NOTICE).
// Modifications Copyright 2026 darko-display contributors, under the same license.
//
// Changes from Sill (Apache-2.0 §4(b)):
// - A macOS implementation beside iOS's: no AVAudioSession; the output latency is the larger of the
//   output node's presentationLatency and the player's outputPresentationLatency; the IO buffer is the
//   HAL device's buffer frame size ÷ its rate; AVAudioEngineConfigurationChange and a default-output-
//   device change rebuild the engine; and a `ProcessInfo` activity (`.latencyCritical`,
//   `.userInitiatedAllowingIdleSystemSleep`) is held while the engine plays, so App Nap never stalls a
//   Mac Viewer's sound when its window is occluded. A start the Mac refused is tried again (`OutputActivation`):
//   after a wait that doubles from 1 s to 30 s, and at once when the default output device changes, a
//   session starts or the person unmutes. Sill's block was cleared only by iOS's events, so on a Mac one
//   refusal kept the sound off until a mute and unmute.
// - Inputs are DarkoAudioWire's messages (stamps from `captureUS`, Host mach µs) and Glass Act's
//   presented pictures (`picturePresented`), with the playout's `pictureLead` (default `.presented`).
// - Picture in Picture as Sill's: `setPictureInPicture(active:paused:)` (two Bools for Sill's
//   PictureInPicturePolicy.State) makes the sound heard while this Viewer's picture plays there
//   (`PictureInPictureAudio.heard`); `holdSessionForPictureInPicture` and `preparePictureInPictureCategory`
//   hold and prepare `SharedSession` as Sill's do, with os.Logger lines; `isHeard` reads the rule's answer.
// - App Lock: `setAppLocked(true)` silences at once, with no fade (Lock Now in front, a lock or lease from
//   Picture in Picture, the device's lock), a fade already under way included, until it opens.
//   iOS keeps the app and scene foreground rules, `.playback` with `.mixWithOthers`, interruptions, route
//   changes (headphones out mutes) and media-services resets.
// - iOS 27 APIs where iOS 27 deprecates Sill's: interruptions from `didBecomeInactiveNotification` /
//   `resumptionRecommendationNotification`, and the throwing `connectNode`, `playAudio` and
//   `installAudioTap` (the Mac, deployment 14.4, keeps the older calls).
// - Swift 6: the output is @unchecked Sendable with its state confined to `queue`; callbacks are
//   main-actor; logging goes to os.Logger; DEBUG options are `DarkoSoundSink` / `DarkoSoundVolume`.

#if canImport(AVFAudio)
public import Foundation
public import DarkoAudioWire
import AVFAudio
import DarkoAudioCodec
import os
#if os(iOS)
import UIKit
#endif
#if os(macOS)
import AudioToolbox
import CoreAudio
#endif

let playoutLog = Logger(subsystem: "darko.audio", category: "playout")

/// One line to os.Logger (subsystem "darko.audio", category "playout").
func playoutSay(_ line: String) { playoutLog.info("\(line, privacy: .public)") }

/// The Viewer's monotonic clock in seconds: mach uptime, the clock of CACurrentMediaTime, of
/// AVAudioTime's host time and of Glass Act's `MonotonicClock` (÷ 10⁶).
public enum ViewerClock {
    public static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }
    public static func seconds(fromUS us: UInt64) -> Double { Double(us) / 1_000_000 }
}

/// The Mac's sound on this Viewer: formats and packets in, through the playout model (`AudioPlayout`,
/// which decides) and the decoder (`AudioDecoder`), onto an AVAudioPlayerNode → the main mixer → the
/// output. Every line of ours runs on `queue`.
///
/// The engine runs while a format has come, sound is not muted, the app is heard (iOS: the app and its
/// scene in the foreground, or its picture playing in Picture in Picture; macOS: always, a Viewer plays
/// behind other windows as a video player does),
/// and a packet came within 10 s. iOS: the audio session (`.playback`, mixing with other audio, so it
/// never stops the person's music) is active only while an engine runs. macOS: a latency-critical
/// activity is held while it runs, so App Nap never coalesces the queue's timers. It stops on mute, in
/// the background (iOS), at the session's end after a fade, after 10 s without a packet, and the next
/// packet starts it again. While the sound cannot be heard nothing is decoded, and each packet still
/// counts for the floor and the cover. Interruptions, route changes (iOS), a media services reset (iOS),
/// the engine's configuration change and the default output device changing (macOS) are handled here.
///
/// In the iOS simulator, and in a DEBUG build asked with the default `DarkoSoundSink manual`, the engine
/// renders in manual (offline) mode instead: it never opens an output device, and a timer pulls what a
/// real output would, with a stand-in IO buffer (5 ms) and output latency (10 ms).
///
/// Threads: everything may be called from any thread; the work hops to `queue`.
public final class AudioOutput: @unchecked Sendable {
    public let queue = DispatchQueue(label: "darko.audio.playout", qos: .userInteractive)

    /// Headphones taken out (iOS: the route's old device unavailable): the output muted itself; the UI
    /// says so and shows the mute. Main actor.
    public var onRouteMuted: (@MainActor @Sendable () -> Void)? {
        get { callbacks.withLock { $0 } }
        set { callbacks.withLock { $0 = newValue } }
    }
    private let callbacks = OutputLocked<(@MainActor @Sendable () -> Void)?>(nil)

    // On `queue`.
    private var model: AudioPlayout
    private var decoder: AudioDecoder?
    /// The epoch playing: its format, and whether this Viewer plays its codec.
    private var playing: (epoch: UInt16, framesPerPacket: Int, playable: Bool)?
    /// Each kept packet's frames (after its priming), by the model's id.
    private var kept: [Int: (left: [Float], right: [Float])] = [:]
    private var engine: SoundEngine?
    private var muted = false
    private var appForeground = true
    private var sceneForeground = true
    /// This Viewer's picture in Picture in Picture (AVKit's didStart … didStop), and paused there.
    private var pipActive = false
    private var pipPaused = false
    /// App Lock locked: nothing heard, in front or in Picture in Picture (`setAppLocked`).
    private var appLocked = false
    /// Engines turned down by a fading stop, stopped `fadeWait` later (or at once by an App Lock lock).
    private var fading: [SoundEngine] = []
    /// The app and the scene in the foreground, or Picture in Picture playing, and App Lock open
    /// (PictureInPictureAudio.heard).
    private var heard: Bool {
        PictureInPictureAudio.heard(appForeground: appForeground, sceneForeground: sceneForeground,
                                    pipActive: pipActive, pipPaused: pipPaused, appLocked: appLocked)
    }
    /// The session's connection is live (between `sessionStarted` and `sessionEnded`).
    private var sessionLive = false
    /// A start that failed (iOS: the session refused during a call; macOS: no device, a HAL error) or an
    /// interruption: no start until it may work again (macOS: tried again after a wait).
    private var activation = OutputActivation()
    /// For the tests (`@testable`): the sink instead of `SoundEngine.sinkFromDefaults`, and how many starts
    /// to refuse first, as a system would.
    private var sinkForTesting: SoundEngine.Sink?
    private var refusalsForTesting = 0
    private var lastPacketAt: Double?
    /// When this queue last finished starting or stopping an engine: a packet that came before then
    /// waited for the Viewer, not the link, and the floor and the cover take when it came (rule 6).
    private var engineBusyUntil = 0.0
    private var deadlineTimer: (any DispatchSourceTimer)?
    private var secondTimer: (any DispatchSourceTimer)?
    private var refresh: Double
    private var streamFPS = 60.0
    private var away = false
    /// The route's name as last read, for a route change's line.
    private var routeSeen: String?
    #if DEBUG
    private var clicks = ClickFinder()
    #endif

    /// Whether a format came this session: until one does, a picture is not handed to `queue` at all, so a
    /// session without sound costs no hop per frame. The stamps of the last `framesKeptBeforeFormat`
    /// pictures are kept meanwhile and handed to the model before the first format, so the guard (rule 3)
    /// holds from the sound's first packet.
    private let formatSeen = OutputLocked((seen: false, frames: [(stamp: Double, arrival: Double)]()))
    /// About half a second of frames at 60 fps.
    public static let framesKeptBeforeFormat = 32

    // The last closed second, for the stats and a HUD.
    private let stats = OutputLocked((last: AudioPlayout.Second?.none, lateSinceTaken: 0, anyPlayed: false))

    /// Idle: no packet for this long stops the engine.
    public static let idleAfter = 10.0
    /// A fading stop: the mixer's 25 ms ramp to the player's volume 0, and an IO buffer and more.
    public static let fadeWait = 0.05

    /// The notification observers `init` added, removed in `deinit`.
    private var observers: [any NSObjectProtocol] = []
    #if os(macOS)
    private var defaultDeviceListener: AudioObjectPropertyListenerBlock?
    #endif

    /// `refresh`: the panel's refresh period in seconds (1/60, 1/120). `pictureLead`: rule 3's lead,
    /// `.presented` when pictures come from `picturePresented` (Glass Act's presented time).
    public init(refresh: Double = 1.0 / 60, pictureLead: AudioPlayout.PictureLead = .presented) {
        self.refresh = refresh
        model = AudioPlayout(pictureLead: pictureLead)
        let center = NotificationCenter.default
        #if os(iOS)
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async { self?.appForeground = false; self?.foregroundChanged() }
        })
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async { self?.appForeground = true; self?.foregroundChanged() }
        })
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async { self?.activation.clear(); self?.updateSilence() }
        })
        // iOS 27's interruption notifications: the session deactivated (by the system: a call, another
        // app's sound), then the system's recommendation on resuming. The contexts are Sendable.
        observers.append(center.addObserver(forName: AVAudioSession.didBecomeInactiveNotification, object: nil, queue: nil) { [weak self] note in
            let context = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
            guard context?.source != .app else { return }   // the app's own deactivation (its own stop)
            self?.queue.async { self?.interruptionBegan() }
        })
        observers.append(center.addObserver(forName: AVAudioSession.resumptionRecommendationNotification, object: nil, queue: nil) { [weak self] note in
            let context = note.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext
            let shouldResume = context?.recommendation == .shouldResume
            self?.queue.async { self?.interruptionEnded(shouldResume: shouldResume) }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            self?.queue.async { self?.routeChanged(reason) }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async { self?.servicesReset() }
        })
        #endif
        // The output's format changed (a route at another rate, another device): the engine has stopped
        // and uninitialized itself. Never torn down in the handler (it can deadlock there): on `queue`.
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { [weak self] note in
            let changed = ObjectID(note.object as AnyObject?)
            self?.queue.async { self?.configurationChanged(changed) }
        })
        #if os(macOS)
        // The default output device changed (headphones, a display's speakers, AirPlay): rebuilt on the new one.
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.defaultDeviceChanged() }
        var address = HALOutput.defaultOutputAddress
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener) == noErr {
            defaultDeviceListener = listener
        }
        #endif
    }

    deinit {
        let center = NotificationCenter.default
        for o in observers { center.removeObserver(o) }
        deadlineTimer?.cancel()
        secondTimer?.cancel()
        #if os(macOS)
        if let listener = defaultDeviceListener {
            var address = HALOutput.defaultOutputAddress
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
        }
        #endif
    }

    // MARK: - From the session

    /// A new session connection (a connect, a reconnect): nothing of the last one's sound is kept. Any thread.
    public func sessionStarted(away: Bool) {
        formatSeen.withLock { $0 = (false, []) }
        queue.async { [self] in
            stopEngine(reason: nil, fade: true)
            _ = model.reset(.session)
            kept = [:]
            decoder = nil
            playing = nil
            sessionLive = true
            #if os(macOS)
            // A new session tries again at once (iOS waits for its own events: a call may still be on).
            activation.clear()
            updateSilence()
            #endif
            self.away = away
            model.away(away)
            stats.withLock { $0 = (nil, 0, false) }
            #if DEBUG
            clicks = ClickFinder()
            #endif
        }
    }

    /// The session ended: the engine stops. Any thread.
    public func sessionEnded() {
        formatSeen.withLock { $0 = (false, []) }
        queue.async { [self] in
            sessionLive = false
            stopEngine(reason: nil, fade: true)
            _ = model.reset(.session)
            kept = [:]
            decoder = nil
            playing = nil
            lastPacketAt = nil
            secondTimer?.cancel()
            secondTimer = nil
            stats.withLock { $0.last = nil; $0.lateSinceTaken = 0 }
        }
    }

    /// This Viewer's mute: at once, locally; the Host keeps sending, and each packet still counts for the
    /// floor and the cover, so unmuting is quick. Any thread.
    public func setMuted(_ on: Bool) {
        queue.async { [self] in
            guard muted != on else { return }
            muted = on
            if !on { activation.clear() }
            updateSilence()
            if on { stopEngine(reason: "muted", fade: true) }
        }
    }

    /// The Viewer's window (iOS: scene) went to the background (`false`) or came back. iOS observes the
    /// app itself; nothing on macOS calls this unless the Viewer wants its sound to stop with its window.
    public func setSceneForeground(_ on: Bool) {
        queue.async { [self] in
            guard sceneForeground != on else { return }
            sceneForeground = on
            foregroundChanged()
        }
    }

    /// This Viewer's Picture in Picture: while it plays (active, not paused), the sound is heard with the
    /// app in the background; paused or stopped, it is not, and the engine stops after a fade. Any thread.
    public func setPictureInPicture(active: Bool, paused: Bool) {
        queue.async { [self] in
            guard pipActive != active || pipPaused != paused else { return }
            pipActive = active
            pipPaused = paused
            playoutSay("audio: Picture in Picture \(active ? (paused ? "paused" : "playing") : "off"): sound \(heard ? "heard" : "not heard")")
            foregroundChanged()
        }
    }

    /// App Lock locked (`true`) or opened. Locked, nothing is heard, in front or in Picture in Picture, and the
    /// engine stops at once with no fade (a fade already under way included): nothing of the Mac's sound
    /// plays behind the lock, not even a 50 ms tail. Opened, the foreground and Picture in Picture rules hold
    /// again and the next packet starts the engine. Any thread (the work runs next on `queue`, never after a
    /// packet that came after the call).
    public func setAppLocked(_ locked: Bool) {
        queue.async { [self] in
            guard appLocked != locked else { return }
            appLocked = locked
            playoutSay("audio: App Lock \(locked ? "locked: sound off at once" : "opened: sound \(heard ? "heard" : "not heard")")")
            updateSilence()
            if locked { stopEngine(reason: "App Lock locked", fade: false) }
        }
    }

    /// Whether the sound is heard now (the foreground rules, Picture in Picture and App Lock; mute aside).
    /// Waits for `queue`: never call it from there.
    public var isHeard: Bool { queue.sync { heard } }

    /// The session goes away from home or comes home (the cover's start and bounds). Any thread.
    public func setAway(_ on: Bool) { queue.async { [self] in away = on; model.away(on) } }

    /// The stream's frame rate, for the guard's one frame. Any thread.
    public func setStreamFPS(_ fps: Int) { queue.async { [self] in if fps > 0 { streamFPS = Double(fps); readLatencies() } } }

    /// The panel's refresh period in seconds (a Mac window moved to a 120 Hz display). Any thread.
    public func setRefresh(_ seconds: Double) {
        queue.async { [self] in if seconds > 0, seconds.isFinite { refresh = seconds; readLatencies() } }
    }

    /// The median round trip of the last second (rule 13's threshold). Any thread.
    public func rtt(median ms: Int?) { queue.async { [self] in model.rtt(median: ms.map { Double($0) / 1000 }) } }

    /// A picture: its Host stamp and when it showed (or arrived, with `pictureLead == .arrival`), both in
    /// seconds; until the session's first format only kept here. Any thread.
    public func frame(stamp: Double, arrival: Double) {
        let seen = formatSeen.withLock { state -> Bool in
            if state.seen { return true }
            if state.frames.count >= Self.framesKeptBeforeFormat { state.frames.removeFirst() }
            state.frames.append((stamp, arrival))
            return false
        }
        guard seen else { return }
        queue.async { [self] in model.frame(stamp: stamp, arrival: arrival) }
    }

    /// Glass Act's presented picture (ViewerController `onPicturePresented`, from `recordGlassToGlass`):
    /// the capture stamps the picture carried (Host mach µs) and when it was presented (Viewer mach µs).
    /// Glass Act reports one stamp per tile record the flip newly shows, so one picture is one frame of
    /// the picture's window (`AudioPlayout.presentedFrame`), however many tiles it repainted.
    public func picturePresented(captureTimestampsUS: [UInt64], presentedUS: UInt64) {
        guard let picture = AudioPlayout.presentedFrame(captureTimestampsUS: captureTimestampsUS,
                                                        presentedUS: presentedUS) else { return }
        frame(stamp: picture.stamp, arrival: picture.arrival)
    }

    /// One audio message of the darko stream and when it arrived (Viewer mach µs, stamped on the network
    /// queue; nil: now). Any thread.
    public func receive(_ message: AudioStreamMessage, arrivalUS: UInt64? = nil) {
        switch message {
        case .format(let f): format(f)
        case .packets(let p): packets(p, arrivalUS: arrivalUS)
        }
    }

    /// AUDIO_FORMAT: the session's first hands the pictures kept before it to the model first.
    public func format(_ f: AudioFormatMessage) {
        let before = formatSeen.withLock { state -> [(stamp: Double, arrival: Double)] in
            defer { state = (true, []) }
            return state.seen ? [] : state.frames
        }
        queue.async { [self] in
            for frame in before { model.frame(stamp: frame.stamp, arrival: frame.arrival) }
            receiveFormat(f)
        }
    }

    /// AUDIO_PACKETS, and when it arrived (Viewer mach µs; nil: now).
    public func packets(_ p: AudioPacketsMessage, arrivalUS: UInt64? = nil) {
        let came = arrivalUS.map(ViewerClock.seconds(fromUS:)) ?? ViewerClock.now()
        queue.async { [self] in receivePackets(p, came: came) }
    }

    /// For the stats a Viewer reports once a second: the last closed second's median of how far the sound
    /// trailed the picture (nil: none played in it) and the packets too late to play since the last call;
    /// nil before anything played this session. Any thread.
    public func takeSecond() -> (behindMs: Int?, late: Int)? {
        stats.withLock { s in
            guard s.anyPlayed else { return nil }
            defer { s.lateSinceTaken = 0 }
            return (s.last?.behindMs, s.lateSinceTaken)
        }
    }

    /// The last second's numbers, for a HUD. Any thread.
    public var latestSecond: AudioPlayout.Second? { stats.withLock { $0.last } }

    // MARK: - For the tests (`@testable`; each waits for `queue`)

    /// The sink the next engines use (nil: `SoundEngine.sinkFromDefaults`), and how many starts to refuse
    /// first, as a system would.
    func setForTesting(sink: SoundEngine.Sink?, refuseStarts: Int) {
        queue.sync { sinkForTesting = sink; refusalsForTesting = refuseStarts }
    }

    var activationForTesting: OutputActivation { queue.sync { activation } }
    var engineRunsForTesting: Bool { queue.sync { engine?.running == true } }

    #if os(macOS)
    /// What the default output device's listener does when the device changes.
    func defaultOutputDeviceChangedForTesting() { queue.sync { defaultDeviceChanged() } }
    #endif

    // MARK: - Formats and packets

    private func receiveFormat(_ f: AudioFormatMessage) {
        guard sessionLive else { return }
        let frames = Int(f.framesPerPacket)
        guard model.format(epoch: Int(f.epoch), framesPerPacket: frames, primingFrames: Int(f.primingFrames), cookie: f.cookie) else { return }
        let playable = f.isPlayable
        decoder = playable ? try? AudioDecoder(framesPerPacket: frames, cookie: f.cookie) : nil
        playing = (f.epoch, frames, playable && decoder != nil)
        if playable, decoder != nil {
            let what = f.label.isEmpty ? (f.source == .desktop ? "the whole Mac" : f.source == .test ? "a test tone" : "?") : f.label
            playoutSay("audio: format \(f.codec) \(f.sampleRate) Hz \(f.channels) ch, \(frames) frames (priming \(f.primingFrames)), epoch \(f.epoch), \(what)")
        } else {
            playoutSay("audio: cannot play \(f.codec) \(f.sampleRate) Hz \(f.channels) ch, \(frames) frames\(playable ? " (its cookie was refused)" : "")")
        }
    }

    private func receivePackets(_ p: AudioPacketsMessage, came: Double) {
        guard sessionLive, let fmt = playing, p.epoch == fmt.epoch, fmt.playable, let decoder else { return }
        let now = ViewerClock.now()
        lastPacketAt = now
        startSecondTimer()
        // macOS: a refused start whose wait is over is tried again now.
        if activation.retry(at: now) { updateSilence() }
        if !muted, heard, !activation.blocked, engine == nil { startEngine() }
        let stamp = ViewerClock.seconds(fromUS: p.captureUS)
        for (i, data) in p.packets.enumerated() {
            let now = ViewerClock.now()
            feedReading(now)
            let plan = model.packet(epoch: Int(p.epoch), seq: p.seq &+ UInt32(i), stamp: stamp + Double(i * fmt.framesPerPacket) / AudioPlayout.rate,
                                    segmentStart: p.segmentStart && i == 0, arrival: came < engineBusyUntil ? came : nil, now: now)
            if plan.decode {
                if plan.resetFirst { decoder.reset() }
                let decoded = decoder.decode(data)
                if let id = plan.id {
                    let keep = fmt.framesPerPacket - plan.dropFront
                    if let (l, r) = decoded, l.count == fmt.framesPerPacket, r.count == fmt.framesPerPacket {
                        kept[id] = (Array(l.suffix(keep)), Array(r.suffix(keep)))
                    } else {
                        // Silence in its place; the decoder starts afresh at the next packet.
                        model.decodeFailed()
                        kept[id] = ([Float](repeating: 0, count: keep), [Float](repeating: 0, count: keep))
                    }
                }
            }
            apply(plan.output)
        }
        armDeadline()
    }

    /// What the model says: schedule, or forget.
    private func apply(_ out: AudioPlayout.Output) {
        for id in out.discards { kept[id] = nil }
        for s in out.schedules { schedule(s) }
        if let j = model.takeJump() { playoutSay("audio: jump \(Self.signed(j.by)) (\(j.cause.rawValue))") }
    }

    private func schedule(_ s: AudioPlayout.Schedule) {
        guard let pcm = kept[s.id] else { return }
        defer { if s.part == .tail { kept[s.id] = nil } }
        guard let engine else { return }
        let end = min(s.offset + s.count, pcm.left.count)
        guard s.offset < end else { return }
        var l = Array(pcm.left[s.offset..<end])
        var r = Array(pcm.right[s.offset..<end])
        if s.change != 0 { AudioPlayout.change(&l, &r, by: s.change) }
        if s.fadeIn { AudioPlayout.fade(&l, in: true); AudioPlayout.fade(&r, in: true) }
        if s.fadeOut { AudioPlayout.fade(&l, in: false); AudioPlayout.fade(&r, in: false) }
        engine.schedule(left: l, right: r, at: s.at)
        #if DEBUG
        clicks.scheduled(start: s.start, frames: l.count, stamp: s.stamp + Double(s.offset) / AudioPlayout.rate)
        #endif
    }

    /// The player's timeline as the engine last rendered it.
    private func feedReading(_ now: Double) {
        guard let engine, let (sample, time) = engine.reading() else { return }
        apply(model.played(sample: sample, at: time, now: now))
    }

    // MARK: - The tail's deadline and the second

    private func armDeadline() {
        deadlineTimer?.cancel()
        deadlineTimer = nil
        guard let d = model.deadline else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + max(0, d - ViewerClock.now()), leeway: .nanoseconds(0))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let now = ViewerClock.now()
            self.feedReading(now)
            // Its deadline as the fresh reading has it, and no later than now.
            self.apply(self.model.tick(now: max(now, self.model.deadline ?? now)))
            self.armDeadline()
        }
        t.resume()
        deadlineTimer = t
    }

    /// Once a second while sound comes: the model's second closed for the stats and the log, and the idle test.
    private func startSecondTimer() {
        guard secondTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(20))
        t.setEventHandler { [weak self] in self?.closeSecond() }
        t.resume()
        secondTimer = t
    }

    private func closeSecond() {
        let now = ViewerClock.now()
        let s = model.takeSecond(now: now)
        stats.withLock { st in
            st.last = s
            st.lateSinceTaken += s.late
            if s.placed > 0 { st.anyPlayed = true }
        }
        #if DEBUG
        if engine != nil || s.placed > 0 || s.duplicates > 0 {
            let behind = s.behindMs.map { "\($0) ms behind the picture" } ?? "nothing played"
            playoutSay("audio: \(behind); need \(Self.ms(s.need)) (jitter \(Self.ms(s.cover))); late \(s.late); error \(s.error.map { Self.signed($0) } ?? "–"); "
                       + "frames +\(s.framesAdded) -\(s.framesDropped); jumps \(s.jumps)" + (s.duplicates > 0 ? "; duplicates \(s.duplicates)" : "")
                       + (s.joins > 0 ? "; joins \(s.joins)" : ""))
        }
        #endif
        if let last = lastPacketAt, now - last >= Self.idleAfter {
            if engine != nil { stopEngine(reason: "idle") }
            secondTimer?.cancel()
            secondTimer = nil
            lastPacketAt = nil
        }
    }

    // MARK: - The engine

    private func startEngine() {
        let made = SoundEngine(manual: (sinkForTesting ?? SoundEngine.sinkFromDefaults) == .manual, queue: queue)
        let started: SoundEngine.Started
        if refusalsForTesting > 0 {
            refusalsForTesting -= 1
            started = .failure("refused for a test")
        } else {
            started = made.start()
        }
        switch started {
        case .success:
            engine = made
            activation.started()
            apply(model.reset(.playback))   // a new timeline: what waited for the last one goes
            readLatencies()
            routeSeen = made.routeName
            #if DEBUG
            clicks = ClickFinder()
            if made.manual {
                made.onRendered = { [weak self, weak made] samples, from in
                    guard let self, let made else { return }
                    self.clicks.rendered(samples, from: from, engine: made, model: self.model)
                }
            }
            #endif
            let now = ViewerClock.now()
            let lag = model.pictureLag(now: now)
            playoutSay("audio: engine on, \(made.routeName), output \(Self.ms(made.outputLatency)), IO \(Self.ms(made.ioBuffer)), "
                       + "delay \(Self.ms(model.delay(now: now, lag: lag))) (need \(Self.ms(model.need(now: now))): jitter \(Self.ms(model.cover(now: now))), "
                       + "picture \(lag.map { Self.ms($0) } ?? "none") + 1 frame \(Self.ms(1 / streamFPS)))")
        case .failure(let reason):
            #if os(macOS)
            activation.refused(at: ViewerClock.now(), retries: true)
            let again = activation.retryAt.map { "; tried again in \(Self.ms($0 - ViewerClock.now()))" } ?? ""
            #else
            activation.refused(at: ViewerClock.now(), retries: false)
            let again = ""
            #endif
            updateSilence()
            playoutSay("audio: no sound: \(reason)\(again)")
        }
        engineBusyUntil = ViewerClock.now()
    }

    /// Stops the engine (iOS: lets the session go once no engine of the app plays; macOS: ends the
    /// activity). `fade` turns the player down first and stops the engine once the mixer has ramped it to
    /// silence (the mixer ramps a volume change over 25 ms, so it waits 50 ms). Without `fade` it stops at
    /// once, and so do the engines of fades still under way.
    private func stopEngine(reason: String?, fade: Bool = false) {
        deadlineTimer?.cancel()
        deadlineTimer = nil
        apply(model.reset(.playback))
        kept = [:]
        if !fade { stopFading() }
        guard let e = engine else { return }
        engine = nil
        if fade {
            e.turnDown()
            fading.append(e)
            queue.asyncAfter(deadline: .now() + Self.fadeWait) { [weak self] in
                e.stop()
                guard let self else { return }
                self.fading.removeAll { $0 === e }
                self.engineBusyUntil = ViewerClock.now()
            }
        } else {
            e.stop()
            engineBusyUntil = ViewerClock.now()
        }
        if let reason, reason != "idle" { playoutSay("audio: engine off (\(reason))") }
    }

    /// The engines a fading stop turned down, stopped now (their `fadeWait` then finds them stopped).
    private func stopFading() {
        guard !fading.isEmpty else { return }
        for e in fading { e.stop() }
        fading = []
        engineBusyUntil = ViewerClock.now()
    }

    private func readLatencies() {
        guard let e = engine else { return }
        model.latency(output: e.outputLatency, io: e.ioBuffer, refresh: refresh, streamFPS: streamFPS)
    }

    private func foregroundChanged() {
        updateSilence()
        // Under App Lock the engine has stopped already, at once (`setAppLocked`).
        if !heard { stopEngine(reason: pipActive ? "Picture in Picture paused" : "in the background", fade: !appLocked) }
    }

    /// Nothing is decoded while the sound cannot be heard: muted, in the background, or with a start
    /// refused. Each packet still counts for the floor and the cover; once it can be heard again the
    /// decoder's state is stale, so the next packet starts it afresh (a `.playback` reset).
    private func updateSilence() {
        let silent = muted || !heard || activation.blocked
        guard silent != model.muted else { return }
        model.mute(silent)
        if !silent { apply(model.reset(.playback)) }
    }

    /// AVAudioEngineConfigurationChange: the engine has stopped and uninitialized itself. It goes, and the
    /// next packet builds one in the output's new format and reads its latencies (placed by time: one jump).
    private func configurationChanged(_ object: ObjectID) {
        guard let e = engine, !e.manual, e.owns(object) else { return }
        stopEngine(reason: "the output's configuration changed")
    }

    #if os(macOS)
    /// The default output device changed: the engine is rebuilt on the new device by the next packet.
    /// On `queue` (the listener's queue).
    private func defaultDeviceChanged() {
        if activation.blocked {
            // A start the old device refused may work on the new one: the next packet tries.
            activation.clear()
            updateSilence()
            playoutSay("audio: the default output device changed: trying to start again")
        }
        guard let e = engine, !e.manual else { return }
        stopEngine(reason: "the default output device changed")
    }
    #endif

    #if os(iOS)
    /// The system deactivated the session (`didBecomeInactiveNotification`): it has stopped the engine,
    /// and nothing starts it again until the interruption ends.
    private func interruptionBegan() {
        activation.interrupted()
        updateSilence()
        stopEngine(reason: "interrupted")
    }

    /// The interruption ended (`resumptionRecommendationNotification`): with "should resume" the next
    /// packet starts the engine; without, once the app is active again or the person unmutes.
    private func interruptionEnded(shouldResume: Bool) {
        if shouldResume { activation.clear() } else { activation.interrupted() }
        updateSilence()
    }

    private func routeChanged(_ reason: AVAudioSession.RouteChangeReason?) {
        guard let reason else { return }
        if reason == .oldDeviceUnavailable {
            // Headphones out while the sound plays: muted here at once, as a video app pauses, and said.
            guard sessionLive, !muted, heard, lastPacketAt != nil, SoundEngine.sinkFromDefaults == .device else { return }
            muted = true
            updateSilence()
            stopEngine(reason: nil, fade: true)
            playoutSay("audio: muted (headphones disconnected)")
            if let callback = callbacks.withLock({ $0 }) {
                Task { @MainActor in callback() }
            }
            return
        }
        guard let e = engine, !e.manual else { return }
        let before = (route: routeSeen ?? e.routeName, output: model.outputLatency, io: model.ioBuffer)
        readLatencies()
        routeSeen = e.routeName
        // The need follows the route's latency (AirPlay's can be 2 s): the output latency moves the need
        // and the ear alike, the IO buffer only the need, so the next packet is placed by time.
        guard e.routeName != before.route || abs(model.outputLatency - before.output) > 0.001
                || abs(model.ioBuffer - before.io) > 0.001 else { return }
        apply(model.reset(.jump))
        playoutSay("audio: route \(before.route) → \(e.routeName) (\(Self.signed(model.outputLatency - before.output)))")
    }

    private func servicesReset() {
        // Every object of the old media services is gone: the next packet builds a new engine and session.
        engine?.abandon()
        engine = nil
        for e in fading { e.abandon() }
        fading = []
        apply(model.reset(.playback))
        kept = [:]
        playoutSay("audio: media services were reset")
    }
    #endif

    // MARK: - Words

    static func ms(_ s: Double) -> String { "\(Int((s * 1000).rounded())) ms" }
    static func signed(_ s: Double) -> String { String(format: "%+.1f ms", s * 1000) }
}

/// An object's identity, carried across queues without the object.
struct ObjectID: Equatable, Sendable {
    let raw: ObjectIdentifier?
    init(_ object: AnyObject?) { raw = object.map(ObjectIdentifier.init) }
}

/// A value behind an NSLock (this module's own; DarkoAudioHost has another).
final class OutputLocked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}

// MARK: - The engine and its sink

/// One AVAudioEngine with its player node: rendering to the device's output, or in manual rendering mode,
/// which opens no output device (DEBUG, and every iOS simulator build). Its methods run on the output's
/// queue; its completion handlers return buffers to the pool.
final class SoundEngine: @unchecked Sendable {
    enum Sink { case device, manual }
    enum Started { case success, failure(String) }

    let manual: Bool
    private let queue: DispatchQueue
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: AudioPlayout.rate, channels: 2)!
    private let pool = BufferPool()
    private(set) var running = false
    #if os(iOS)
    /// This engine counts in `SharedSession` (it plays on the device, and has not stopped).
    private var holdsSession = false
    #endif
    #if os(macOS)
    /// The App Nap guard, held while the engine plays on the device.
    private var activity: (any NSObjectProtocol)?
    #endif

    // Manual rendering: the stand-in output's clock (engine sample 0 goes out at t0), and what has been
    // rendered. The player starts with the engine, so its timeline is the engine's.
    private var t0 = 0.0
    private var rendered: AVAudioFramePosition = 0
    private var renderTimer: (any DispatchSourceTimer)?
    private var renderBuffer: AVAudioPCMBuffer?
    /// The player's own output (the left channel) and the sample it starts at, from a tap: the click
    /// finder's. On `queue`.
    var onRendered: (([Float], AVAudioFramePosition) -> Void)?
    static let standInIO = 0.005
    static let standInOutput = 0.010

    init(manual: Bool, queue: DispatchQueue) {
        self.manual = manual
        self.queue = queue
    }

    deinit {
        stop()
    }

    /// Which sink: the iOS simulator never opens an output unless a DEBUG build asks (`DarkoSoundSink
    /// device`); a device or a Mac opens it unless a DEBUG build asks for `manual`.
    static var sinkFromDefaults: Sink {
        #if DEBUG
        switch UserDefaults.standard.string(forKey: "DarkoSoundSink") {
        case "manual"?: return .manual
        case "device"?: return .device
        default: break
        }
        #endif
        #if targetEnvironment(simulator)
        return .manual
        #else
        return .device
        #endif
    }

    func start() -> Started {
        engine.attach(player)
        #if DEBUG
        if let raw = UserDefaults.standard.string(forKey: "DarkoSoundVolume"), let v = Float(raw) { player.volume = v }
        #endif
        if manual {
            do {
                try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
            } catch {
                return .failure("manual rendering: \(error.localizedDescription)")
            }
            do { try connectPlayer() } catch { return .failure("the player: \(error.localizedDescription)") }
            #if DEBUG
            installRenderTap()
            #endif
            do { try engine.start() } catch { return .failure("the engine: \(error.localizedDescription)") }
            renderBuffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096)
            do {
                try playPlayer()
            } catch {
                engine.stop()
                return .failure("the player: \(error.localizedDescription)")
            }
            t0 = ViewerClock.now() + Self.standInIO
            rendered = 0
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: 0.005, leeway: .microseconds(500))
            t.setEventHandler { [weak self] in self?.render() }
            t.resume()
            renderTimer = t
            running = true
            return .success
        }
        #if os(iOS)
        do {
            try SharedSession.take()
        } catch {
            return .failure("the audio session: \(error.localizedDescription)")
        }
        #endif
        do {
            try connectPlayer()
            engine.prepare()
            try engine.start()
        } catch {
            #if os(iOS)
            SharedSession.give()
            #endif
            return .failure("the engine: \(error.localizedDescription)")
        }
        #if os(iOS)
        holdsSession = true
        #endif
        #if os(macOS)
        // App Nap would coalesce this queue's timers (the tail's deadline) and stall the sound while the
        // Viewer's window is occluded: held while the engine plays.
        activity = ProcessInfo.processInfo.beginActivity(options: [.latencyCritical, .userInitiatedAllowingIdleSystemSleep],
                                                         reason: "Playing the Mac's sound")
        #endif
        running = true
        do {
            try playPlayer()
        } catch {
            stop()
            return .failure("the player: \(error.localizedDescription)")
        }
        return .success
    }

    /// The player into the mixer. iOS 27 deprecates `connect(_:to:format:)` for the throwing
    /// `connectNode`; the Mac (deployment 14.4) keeps the call it has.
    private func connectPlayer() throws {
        #if os(iOS)
        try engine.connectNode(player, to: engine.mainMixerNode, format: format)
        #else
        engine.connect(player, to: engine.mainMixerNode, format: format)
        #endif
    }

    /// The player playing. iOS 27 deprecates `play()` for the throwing `playAudio()`.
    private func playPlayer() throws {
        #if os(iOS)
        try player.playAudio()
        #else
        player.play()
        #endif
    }

    #if DEBUG
    /// DEBUG, manual rendering: what the player renders, to `onRendered` on `queue` (the click finder).
    /// iOS 27 deprecates `installTap` for the throwing `installAudioTap` (read-only buffers).
    private func installRenderTap() {
        let queue = self.queue
        let deliver: @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void = { [weak self] buffer, when in
            guard let ch = buffer.floatChannelData, when.isSampleTimeValid else { return }
            let samples = Array(UnsafeBufferPointer(start: ch[0], count: Int(buffer.frameLength)))
            let from = when.sampleTime
            queue.async { self?.onRendered?(samples, from) }
        }
        #if os(iOS)
        do {
            try player.installAudioTap(onBus: 0, bufferSize: 1024, format: format) { deliver(AVAudioPCMBuffer(copying: $0), $1) }
        } catch {
            playoutSay("audio: no tap on the manual render (\(error.localizedDescription))")
        }
        #else
        player.installTap(onBus: 0, bufferSize: 1024, format: format) { deliver($0, $1) }
        #endif
    }
    #endif

    /// The player down, before a stop: the mixer ramps to it over 25 ms from its next render.
    func turnDown() { player.volume = 0 }

    /// Whether a configuration change's object is this engine.
    func owns(_ object: ObjectID) -> Bool { object == ObjectID(engine) }

    /// Stops the player and the engine, and gives back what it held.
    func stop() {
        renderTimer?.cancel()
        renderTimer = nil
        guard running else { return }
        running = false
        #if DEBUG
        if manual { player.removeTap(onBus: 0) }
        #endif
        player.stop()
        engine.stop()
        release()
    }

    /// The media services went away (iOS): nothing of this engine may be touched again.
    func abandon() {
        renderTimer?.cancel()
        renderTimer = nil
        running = false
        release()
    }

    private func release() {
        #if os(iOS)
        if holdsSession {
            holdsSession = false
            SharedSession.give()
        }
        #endif
        #if os(macOS)
        if let a = activity {
            activity = nil
            ProcessInfo.processInfo.endActivity(a)
        }
        #endif
    }

    /// The player's timeline: a sample of it and the Viewer time it goes out at.
    func reading() -> (Double, Double)? {
        guard running else { return nil }
        if manual {
            // The next sample to render goes out at t0 + its place ÷ rate.
            return (Double(rendered), t0 + Double(rendered) / AudioPlayout.rate)
        }
        guard let node = player.lastRenderTime, node.isSampleTimeValid, node.isHostTimeValid,
              let playerTime = player.playerTime(forNodeTime: node), playerTime.isSampleTimeValid else { return nil }
        return (Double(playerTime.sampleTime), AVAudioTime.seconds(forHostTime: node.hostTime))
    }

    /// The output latency as the model takes it: the output's, or the player's presentation latency
    /// downstream if more (that one includes the output's own, so the two are never added).
    var outputLatency: Double {
        if manual { return Self.standInOutput }
        #if os(iOS)
        return max(AVAudioSession.sharedInstance().outputLatency, player.outputPresentationLatency)
        #else
        return max(engine.outputNode.presentationLatency, player.outputPresentationLatency)
        #endif
    }

    var ioBuffer: Double {
        if manual { return Self.standInIO }
        #if os(iOS)
        return AVAudioSession.sharedInstance().ioBufferDuration
        #else
        // The HAL's buffer: the device's buffer frame size at its rate.
        let rate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        guard let device = HALOutput.device(of: engine), let frames = HALOutput.bufferFrames(device) else { return 0.005 }
        let deviceRate = HALOutput.nominalRate(device) ?? rate
        return deviceRate > 0 ? Double(frames) / deviceRate : 0.005
        #endif
    }

    var routeName: String {
        if manual { return "manual rendering (no output device)" }
        #if os(iOS)
        return AVAudioSession.sharedInstance().currentRoute.outputs.first?.portName ?? "no output"
        #else
        return HALOutput.device(of: engine).flatMap(HALOutput.name) ?? "no output"
        #endif
    }

    func schedule(left: [Float], right: [Float], at: Double?) {
        guard running, let buffer = pool.take(format: format, frames: left.count) else { return }
        let n = min(left.count, right.count, Int(buffer.frameCapacity))
        if let ch = buffer.floatChannelData, n > 0 {
            left.withUnsafeBufferPointer { ch[0].update(from: $0.baseAddress!, count: n) }
            right.withUnsafeBufferPointer { ch[1].update(from: $0.baseAddress!, count: n) }
        }
        buffer.frameLength = AVAudioFrameCount(n)
        let when = at.map { AVAudioTime(sampleTime: AVAudioFramePosition($0.rounded()), atRate: AudioPlayout.rate) }
        let pool = self.pool
        let returned = PooledBuffer(buffer)
        player.scheduleBuffer(buffer, at: when, options: []) { pool.give(returned.buffer) }
    }

    /// Manual rendering: what a real output would have pulled by now, the stand-in IO buffer ahead.
    private func render() {
        guard running, let buffer = renderBuffer else { return }
        let target = AVAudioFramePosition(((ViewerClock.now() + Self.standInIO - t0) * AudioPlayout.rate).rounded(.down))
        while rendered < target {
            let n = AVAudioFrameCount(min(target - rendered, AVAudioFramePosition(buffer.frameCapacity)))
            guard (try? engine.renderOffline(n, to: buffer)) == .success else { return }
            rendered += AVAudioFramePosition(n)
        }
    }

    /// When an engine sample goes out (manual rendering).
    func outTime(ofEngineSample e: AVAudioFramePosition) -> Double { t0 + Double(e) / AudioPlayout.rate }
}

/// A buffer handed to the player's completion handler (an AVFAudio queue), back to the pool.
private final class PooledBuffer: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
}

#if os(iOS)
/// The app's one audio session, under every output's engine: active while any of them plays on the device.
/// Deactivating it stops every engine's I/O, so it goes only when the last holder lets go. The lock is
/// held across the session's calls, so one deactivation never lands after another's activation.
private enum SharedSession {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var engines = 0

    /// Activated (`.playback`, mixing with other audio) for one more engine, or Picture in Picture's hold.
    static func take() throws {
        lock.lock()
        defer { lock.unlock() }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setPreferredSampleRate(AudioPlayout.rate)
        try? session.setPreferredIOBufferDuration(0.005)
        try session.setActive(true)
        engines += 1
    }

    /// The category every holder sets (`take`), set without activating anything: Picture in Picture needs a
    /// `.playback` session. Not under the lock: it is the category `take` sets too, so the order of the two
    /// does not matter, and the main thread, which calls this, must never wait behind another holder's
    /// activation.
    static func prepareCategory() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [.mixWithOthers])
        } catch {
            playoutSay("audio: Picture in Picture: the audio session's category: \(error.localizedDescription)")
        }
    }

    /// One engine (or Picture in Picture's hold) fewer; the last lets the session go.
    static func give() {
        lock.lock()
        defer { lock.unlock() }
        engines = max(0, engines - 1)
        guard engines == 0 else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

extension AudioOutput {
    /// Picture in Picture's hold on the app's audio session: `.playback`, mixing with other audio, active
    /// while a window's picture is offered for Picture in Picture in the foreground or shows there
    /// (PictureInPictureHold), so iOS finds a playback session when it decides, and never stops the
    /// person's music: one more holder beside the engines that play (`SharedSession`). Returns whether it
    /// holds the session now. Any thread, off the main one: activating a session can block a while
    /// (PictureInPictureSessionHold calls it on a queue of its own).
    public static func holdSessionForPictureInPicture(_ hold: Bool) -> Bool {
        if hold {
            do {
                try SharedSession.take()
                return true
            } catch {
                playoutSay("audio: Picture in Picture: the audio session: \(error.localizedDescription)")
                return false
            }
        }
        SharedSession.give()
        return false
    }

    /// The category Picture in Picture needs (`.playback`, mixing with other audio, as every engine sets
    /// it), without making the session active: set once a window's picture can go there, before AVKit's
    /// controller is made. Main thread: it takes no lock.
    public static func preparePictureInPictureCategory() {
        SharedSession.prepareCategory()
    }
}

extension PictureInPictureSessionHold {
    /// A hold on this app's audio session (`AudioOutput.holdSessionForPictureInPicture`).
    public convenience init() {
        self.init(hold: { AudioOutput.holdSessionForPictureInPicture($0) })
    }
}
#endif

#if os(macOS)
/// The output device under an AVAudioEngine (its output node's AUHAL), read through Core Audio.
enum HALOutput {
    static var defaultOutputAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    static func device(of engine: AVAudioEngine) -> AudioDeviceID? {
        guard let unit = engine.outputNode.audioUnit else { return nil }
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, &size)
        return status == noErr && device != 0 ? device : nil
    }

    static func bufferFrames(_ device: AudioDeviceID) -> UInt32? {
        var frames: UInt32 = 0
        return read(device, kAudioDevicePropertyBufferFrameSize, &frames) ? frames : nil
    }

    static func nominalRate(_ device: AudioDeviceID) -> Double? {
        var rate: Float64 = 0
        return read(device, kAudioDevicePropertyNominalSampleRate, &rate) && rate > 0 ? rate : nil
    }

    static func name(_ device: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &name) { AudioObjectGetPropertyData(device, &address, 0, nil, &size, $0) }
        guard status == noErr, let name else { return nil }
        return name.takeRetainedValue() as String
    }

    private static func read<T>(_ device: AudioDeviceID, _ selector: AudioObjectPropertySelector, _ value: inout T) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(device, &address, 0, nil, &size, $0) } == noErr
    }
}
#endif

/// AVAudioPCMBuffers of the player's format, 32 to start and more when all are out. Returned by the
/// player's completion handlers, on an AVFAudio queue.
private final class BufferPool: @unchecked Sendable {
    private let lock = NSLock()
    private var free: [AVAudioPCMBuffer] = []
    static let capacity: AVAudioFrameCount = 1024

    init() {
        let format = AVAudioFormat(standardFormatWithSampleRate: AudioPlayout.rate, channels: 2)!
        free = (0..<32).compactMap { _ in AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.capacity) }
    }

    func take(format: AVAudioFormat, frames: Int) -> AVAudioPCMBuffer? {
        lock.lock()
        if let b = free.popLast(), b.frameCapacity >= AVAudioFrameCount(frames) { lock.unlock(); return b }
        lock.unlock()
        return AVAudioPCMBuffer(pcmFormat: format, frameCapacity: max(Self.capacity, AVAudioFrameCount(frames)))
    }

    func give(_ b: AVAudioPCMBuffer) {
        lock.lock()
        free.append(b)
        lock.unlock()
    }
}

#if DEBUG
// MARK: - The test tone's clicks (DEBUG)

/// Where each click of a synthetic Host's test tone (a 4 ms 2 kHz burst at each whole second of the
/// stamps' clock, DarkoAudioHost's TestTone) was heard, from what the manual rendering produced: the
/// log's "audio: click …" lines, the A/V check's measure.
private struct ClickFinder {
    private var parts: [(start: Double, frames: Int, stamp: Double)] = []
    private var history: [Float] = []
    private var historyStart: AVAudioFramePosition = 0
    private var checked = Set<Int>()
    private static let click: [Float] = {
        let rate = AudioPlayout.rate, n = Int((0.004 * rate).rounded())
        return (0..<n).map { i in
            let x = Double(i)
            return Float(pow(10, -6.0 / 20) * (0.5 - 0.5 * cos(2 * .pi * x / Double(n))) * sin(2 * .pi * 2000 * x / rate))
        }
    }()

    mutating func scheduled(start: Double, frames: Int, stamp: Double) {
        parts.append((start, frames, stamp))
        if parts.count > 400 { parts.removeFirst(parts.count - 400) }
    }

    mutating func rendered(_ samples: [Float], from: AVAudioFramePosition, engine: SoundEngine, model: AudioPlayout?) {
        if history.isEmpty { historyStart = from }
        history += samples
        let keep = Int(2 * AudioPlayout.rate)
        if history.count > keep {
            let drop = history.count - keep
            history.removeFirst(drop)
            historyStart += AVAudioFramePosition(drop)
        }
        let end = historyStart + AVAudioFramePosition(history.count)
        let window = Int(0.020 * AudioPlayout.rate)
        for p in parts {
            // Each whole second of the stamps this part carries.
            let first = Int(p.stamp.rounded(.up)), last = p.stamp + Double(p.frames) / AudioPlayout.rate
            guard Double(first) < last, !checked.contains(first) else { continue }
            let expected = p.start + (Double(first) - p.stamp) * AudioPlayout.rate
            let lo = AVAudioFramePosition(expected) - AVAudioFramePosition(window)
            let hi = AVAudioFramePosition(expected) + AVAudioFramePosition(window) + AVAudioFramePosition(Self.click.count)
            guard lo >= historyStart, hi <= end else { continue }
            checked.insert(first)
            var best = -Double.infinity, at = 0
            for lag in -window...window {
                let base = Int(AVAudioFramePosition(expected) + AVAudioFramePosition(lag) - historyStart)
                var acc = 0.0
                for j in 0..<Self.click.count { acc += Double(Self.click[j]) * Double(history[base + j]) }
                if acc > best { best = acc; at = lag }
            }
            let energy = Self.click.reduce(0.0) { $0 + Double($1) * Double($1) }
            guard best > 0.3 * energy else {
                playoutSay("audio: click :\(String(format: "%02d", first % 60)) not found near its place (volume 0?)")
                continue
            }
            let heardSample = AVAudioFramePosition(expected) + AVAudioFramePosition(at)
            let ear = engine.outTime(ofEngineSample: heardSample) + SoundEngine.standInOutput
            var due = ""
            if let m = model, let floor = m.floor {
                let now = ViewerClock.now()
                let d = Double(first) + floor + m.delay(now: now, lag: m.pictureLag(now: now))
                due = ", \(AudioOutput.signed(ear - d)) from due now"
            }
            playoutSay("audio: click :\(String(format: "%02d", first % 60)) heard \(AudioOutput.signed(Double(at) / AudioPlayout.rate)) from where it was placed\(due)")
        }
        if checked.count > 200 { checked = Set(checked.sorted().suffix(100)) }
    }
}
#endif
#endif
