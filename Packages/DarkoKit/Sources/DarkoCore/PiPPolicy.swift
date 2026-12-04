// Picture in Picture's rules (M3 blueprint §2.1–§2.2): when a session window's picture is offered to iOS for Picture
// in Picture, how many frames go there, what counts as watched or heard meanwhile, what ends it, and how App Lock
// bounds it. darko-display's own (MIT): the rules follow Sill's (issues #291 and #379), no Sill code is copied. Pure:
// no AVKit, UIKit or clock; times are seconds on one monotonic clock the caller passes in (e.g. systemUptime).
import Foundation

public enum PiPPolicy {
    /// The setting's default: off, because it keeps the network, the Mac's stream and the sound running while Darko
    /// is in the background.
    public static let defaultOn = false
    /// Paused this long, Picture in Picture stops: nobody is watching, and a paused window must not keep the Mac
    /// streaming all night.
    public static let pausedLimit: TimeInterval = 600
    /// After the app goes to the background with Picture in Picture offered, how long the usual background teardown
    /// waits for AVKit to start it.
    public static let startSettle: TimeInterval = 1.0
    /// After Picture in Picture ends with the app in the background, how long before `endsSession` is looked at
    /// again (the window's return button stops it while iOS brings Darko forward, in an order iOS doesn't promise).
    public static let endSettle: TimeInterval = 0.5
    /// Picture in Picture stops this long before App Lock's relock comes due (`leaseDeadline`).
    public static let leaseMargin: TimeInterval = 1

    // MARK: - Offered

    /// One session window as it is now: everything but the choice among windows.
    public struct Session: Equatable, Sendable {
        /// The Picture in Picture setting (`defaultOn`).
        public var switchOn: Bool
        /// The device supports it (`AVPictureInPictureController.isPictureInPictureSupported()`).
        public var supported: Bool
        public var connected: Bool
        /// The Mac is sending a picture (a display or a window).
        public var streaming: Bool
        /// The picture has shown (not hidden waiting for Strict Lossless's first exact keyframe).
        public var pictureCame: Bool
        /// A cover hides the picture in the app: the Mac locked, another user on it, Unlocking…
        public var covered: Bool
        /// App Lock is unlocked and `allowedByAppLock` holds.
        public var appLockOK: Bool

        public init(switchOn: Bool, supported: Bool, connected: Bool, streaming: Bool, pictureCame: Bool,
                    covered: Bool, appLockOK: Bool) {
            self.switchOn = switchOn
            self.supported = supported
            self.connected = connected
            self.streaming = streaming
            self.pictureCame = pictureCame
            self.covered = covered
            self.appLockOK = appLockOK
        }

        /// This session's picture may go into Picture in Picture, if its window is the chosen one.
        public var qualifies: Bool {
            switchOn && supported && connected && streaming && pictureCame && !covered && appLockOK
        }

        /// iOS may take this window's picture as the person leaves Darko
        /// (`canStartPictureInPictureAutomaticallyFromInline`). Darko never starts it itself.
        public func offered(chosen: Bool) -> Bool { chosen && qualifies }
    }

    /// One session window, for the choice among several.
    public struct Window<ID: Hashable & Sendable>: Equatable, Sendable {
        public var id: ID
        /// Its scene is foreground active: the person can see it.
        public var foregroundActive: Bool
        /// Its session qualifies (`Session.qualifies`).
        public var qualifies: Bool
        /// When the person last used it; nil when never.
        public var lastUsedAt: TimeInterval?

        public init(id: ID, foregroundActive: Bool, qualifies: Bool, lastUsedAt: TimeInterval? = nil) {
            self.id = id
            self.foregroundActive = foregroundActive
            self.qualifies = qualifies
            self.lastUsedAt = lastUsedAt
        }
    }

    /// The window Picture in Picture is offered for: of the foreground-active windows whose session qualifies, the
    /// one used most recently (never used counts as earliest; on a tie, the first listed). While no window is in
    /// front (iOS decides as Darko leaves, after its scenes stop being active), `previous` stands if it is still
    /// listed. Nil: none.
    public static func chooseWindow<ID>(_ windows: [Window<ID>], previous: ID?) -> ID? {
        guard windows.contains(where: \.foregroundActive) else {
            return windows.contains(where: { $0.id == previous }) ? previous : nil
        }
        var best: Window<ID>?
        for w in windows where w.foregroundActive && w.qualifies {
            if let b = best, (w.lastUsedAt ?? -.infinity) <= (b.lastUsedAt ?? -.infinity) { continue }
            best = w
        }
        return best?.id
    }

    // MARK: - App Lock

    /// Picture in Picture can be offered under App Lock only when a relock leaves time for it: never with
    /// "Immediately" (the PiP window would show the Mac while the app should already be locked).
    public static func allowedByAppLock(required: Bool, relockSeconds: TimeInterval) -> Bool {
        !required || relockSeconds > leaseMargin
    }

    /// When Picture in Picture must stop so it is gone before App Lock's relock comes due:
    /// `backgroundedAt + relock − 1 s`. Nil when App Lock is off (no lease). A deadline already past means now.
    public static func leaseDeadline(backgroundedAt: TimeInterval, required: Bool,
                                      relockSeconds: TimeInterval) -> TimeInterval? {
        required ? backgroundedAt + relockSeconds - leaseMargin : nil
    }

    /// `leaseDeadline` for App Lock's own `backgroundedAt` date.
    public static func leaseDeadline(backgroundedAt: Date, required: Bool, relockSeconds: TimeInterval) -> Date? {
        leaseDeadline(backgroundedAt: backgroundedAt.timeIntervalSinceReferenceDate, required: required,
                      relockSeconds: relockSeconds).map(Date.init(timeIntervalSinceReferenceDate:))
    }

    // MARK: - While it shows

    /// Picture in Picture as AVKit has reported it, for one window.
    public struct State: Equatable, Sendable {
        /// From `willStart` to `didStop` (or a failed start).
        public var active: Bool
        /// Paused from the PiP window's own button; play, or the end of Picture in Picture, clears it.
        public var paused: Bool

        public init(active: Bool = false, paused: Bool = false) {
            self.active = active
            self.paused = paused
        }

        public static let off = State()
    }

    /// Paused: the picture frozen and silent, the connection kept.
    public static func frozen(_ pip: State) -> Bool { pip.active && pip.paused }

    /// The Mac's sound is heard: the app and this window's scene in the foreground, or Picture in Picture playing.
    public static func soundHeard(appForeground: Bool, sceneForeground: Bool, pip: State) -> Bool {
        (appForeground && sceneForeground) || (pip.active && !pip.paused)
    }

    /// The picture shows only in Picture in Picture (the person is in another app). Then no viewport goes to the Mac
    /// (iOS's snapshot layouts must not resize its capture) and the Mac's copies aren't written to the clipboard.
    public static func onlyInPiP(sceneForegroundActive: Bool, pip: State) -> Bool {
        pip.active && !sceneForegroundActive
    }

    /// Whether a change of Picture in Picture ends its session (Sill #379): it was active and isn't, and the app is
    /// in the background, so nothing keeps the stream worth running. Never in the foreground, never at a pause. The
    /// glue looks again `endSettle` later and ends the session only if both looks agree.
    public static func endsSession(from old: State, to new: State, appForeground: Bool) -> Bool {
        old.active && !new.active && !appForeground
    }

    /// A pause has lasted `pausedLimit`. Compared with the due time (`pausedAt + pausedLimit`), so a look at exactly
    /// the time it was told finds it due.
    public static func pauseEnds(pip: State, pausedAt: TimeInterval?, now: TimeInterval) -> Bool {
        guard frozen(pip), let pausedAt else { return false }
        return now >= pausedAt + pausedLimit
    }

    /// What ends Picture in Picture.
    public enum Ending: Equatable, Sendable, CaseIterable {
        /// The session ended (a goodbye, Disconnect, a loss nothing recovers).
        case sessionEnded
        /// Its window's scene is foreground active again.
        case backInFront
        /// The device is locking (protected data about to go away).
        case deviceLocked
        /// Paused for `pausedLimit`.
        case pausedTooLong
        /// App Lock's relock is about to come due (`leaseDeadline`).
        case appLockLease
        /// App Lock locked.
        case appLockLocked
    }

    /// Whether `ending` stops Picture in Picture now.
    public static func stops(_ ending: Ending, pip: State) -> Bool {
        switch ending {
        case .pausedTooLong: frozen(pip)
        case .sessionEnded, .backInFront, .deviceLocked, .appLockLease, .appLockLocked: pip.active
        }
    }

    // MARK: - Frame rate

    /// How often frames go to Picture in Picture, and whether at half size.
    public struct Cadence: Equatable, Sendable {
        public var fps: Int
        /// Scale 2:1 before handing the frame over (very large canvases).
        public var downscaleByTwo: Bool

        public init(fps: Int, downscaleByTwo: Bool = false) {
            self.fps = fps
            self.downscaleByTwo = downscaleByTwo
        }
    }

    /// While only offered (in the foreground): enough for the start animation to show a current frame.
    public static let offeredFPS = 4
    /// Frames up to this size (about 2560×1600 BGRA) go at 30 fps.
    public static let fullRateFrameBytes = 16 << 20
    /// Frames up to this size go at 20 fps; larger ones are halved and go at 15.
    public static let reducedRateFrameBytes = 36 << 20
    /// The lowest rate Low Power Mode or heat brings an active Picture in Picture to.
    public static let minimumActiveFPS = 10

    /// A BGRA frame's bytes.
    public static func frameBytes(width: Int, height: Int) -> Int { max(0, width) * max(0, height) * 4 }

    /// The frame rate. Offered only: at most `offeredFPS`. Active: 30 fps up to 16 MiB a frame, 20 up to 36 MiB,
    /// otherwise 15 at half size; halved (never below 10) in Low Power Mode or at `thermalState ≥ .serious`. Large
    /// frames are halved while only offered too, so the format doesn't change when Picture in Picture starts.
    public static func cadence(offeredOnly: Bool, frameBytes: Int, lowPower: Bool, thermalSerious: Bool) -> Cadence {
        let downscale = frameBytes > reducedRateFrameBytes
        if offeredOnly { return Cadence(fps: offeredFPS, downscaleByTwo: downscale) }
        let fps = frameBytes <= fullRateFrameBytes ? 30 : frameBytes <= reducedRateFrameBytes ? 20 : 15
        guard lowPower || thermalSerious else { return Cadence(fps: fps, downscaleByTwo: downscale) }
        return Cadence(fps: max(minimumActiveFPS, fps / 2), downscaleByTwo: downscale)
    }

    // MARK: - One window's Picture in Picture over time

    /// One window's Picture in Picture across AVKit's callbacks, Darko's own endings and App Lock's lease. The glue
    /// carries out each `Effects` (stop through AVKit, invalidate the playback state, schedule one look at `lookAt`).
    public struct Lifecycle: Equatable, Sendable {
        public private(set) var state = State.off
        /// When it was paused; nil while it plays or is off.
        public private(set) var pausedAt: TimeInterval?
        /// App Lock's lease (`leaseDeadline`); nil when none.
        public private(set) var leaseEndsAt: TimeInterval?

        /// What the glue does after an event.
        public struct Effects: Equatable, Sendable {
            /// Stop Picture in Picture (`stopPictureInPicture()`), for this reason; AVKit's didStop follows.
            public var stop: Ending?
            /// Tell AVKit the playback state changed (`invalidatePlaybackState()`).
            public var invalidate: Bool
            /// Call `tick` at this time (a pause's end or the lease's, whichever is first); one already past means now.
            public var lookAt: TimeInterval?

            public init(stop: Ending? = nil, invalidate: Bool = false, lookAt: TimeInterval? = nil) {
                self.stop = stop
                self.invalidate = invalidate
                self.lookAt = lookAt
            }

            public static let none = Effects()
        }

        public init() {}

        /// AVKit's willStart: active and playing.
        public mutating func willStart() -> Effects {
            guard !state.active else { return .none }
            state = State(active: true, paused: false)
            pausedAt = nil
            return Effects(invalidate: true, lookAt: nextLook)
        }

        /// AVKit's didStop, or a failed start: off, the lease with it.
        public mutating func ended() -> Effects {
            state = .off
            pausedAt = nil
            leaseEndsAt = nil
            return .none
        }

        /// The PiP window's play or pause, only while active. A pause is looked at again at `pausedLimit`; a repeat
        /// changes nothing but AVKit's view (the first pause's time stands).
        public mutating func setPlaying(_ playing: Bool, now: TimeInterval) -> Effects {
            guard state.active else { return .none }
            if playing {
                state.paused = false
                pausedAt = nil
            } else if !state.paused {
                state.paused = true
                pausedAt = now
            }
            return Effects(invalidate: true, lookAt: nextLook)
        }

        /// App Lock's lease starts (the app went to the background under App Lock) or ends (nil: back in front, or App
        /// Lock off). A deadline already reached stops an active Picture in Picture at once.
        public mutating func setLease(until deadline: TimeInterval?, now: TimeInterval) -> Effects {
            leaseEndsAt = deadline
            return tick(now: now)
        }

        /// One of Darko's endings: stops it when `stops` says so.
        public mutating func ending(_ ending: Ending) -> Effects {
            PiPPolicy.stops(ending, pip: state) ? Effects(stop: ending) : .none
        }

        /// A look at the clock: the lease's end, then a pause's limit, stop it; otherwise the next look.
        public mutating func tick(now: TimeInterval) -> Effects {
            if state.active, let lease = leaseEndsAt, now >= lease { return ending(.appLockLease) }
            if PiPPolicy.pauseEnds(pip: state, pausedAt: pausedAt, now: now) { return ending(.pausedTooLong) }
            return Effects(lookAt: nextLook)
        }

        /// The earlier of a pause's end and the lease's, while active.
        var nextLook: TimeInterval? {
            guard state.active else { return nil }
            let pauseDue = state.paused ? pausedAt.map { $0 + PiPPolicy.pausedLimit } : nil
            switch (pauseDue, leaseEndsAt) {
            case let (p?, l?): return min(p, l)
            case let (p, l): return p ?? l
            }
        }
    }
}
