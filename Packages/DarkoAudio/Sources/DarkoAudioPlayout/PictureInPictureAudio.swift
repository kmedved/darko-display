// DarkoAudio — Picture in Picture's rules for the Mac's sound on the Viewer: when it is heard, and when the
// app's audio session is held for AVKit. Foundation only, every platform (iOS also observes AVFAudio's media
// services reset).
//
// Derived from Sill (https://github.com/Saffsanity/sill @16a7d44): iOSClient/PictureInPicturePolicy.swift
// (`soundHeard`) and iOSClient/PictureInPicture.swift (`holdSession` and its `SessionHold`).
// Copyright 2026 Noah Saffer. Licensed under the Apache License, Version 2.0 (see LICENSE and NOTICE).
// Modifications Copyright 2026 darko-display contributors, under the same license.
//
// Changes from Sill (Apache-2.0 §4(b)):
// - `soundHeard` takes Picture in Picture's active and paused as two Bools (`PictureInPictureAudio.heard`)
//   instead of PictureInPicturePolicy.State.
// - The hold's rule is a pure value of its own (`PictureInPictureHold`), with darko-display's narrower hold:
//   offered only while the scene is foreground-active (Sill: offered at all), kept `backgroundSettle` (1 s)
//   after the scene leaves the foreground for AVKit's automatic start, while Picture in Picture is active,
//   and let go at once at the session's end or an App Lock lock (`end`).
// - `SessionHold` is public as `PictureInPictureSessionHold`, its session call injected (iOS:
//   `AudioOutput.holdSessionForPictureInPicture`, the convenience `init()`), its queue its own and the
//   hold given back when it goes; DEBUG's lines and `-SillPiPSession` are left to the glue. A held session
//   is taken again after a media services reset (iOS: `mediaServicesWereResetNotification`).
// - `heard` takes App Lock: locked, nothing is heard, in front or in Picture in Picture.

import Foundation
#if os(iOS)
import AVFAudio
#endif

/// When the Mac's sound is heard with Picture in Picture.
public enum PictureInPictureAudio {
    /// The Mac's sound is heard: the app and this window's scene in the foreground, as without Picture in
    /// Picture, or Picture in Picture playing (active, not paused); never while App Lock is locked
    /// (`appLocked`: Lock Now in front, a lock or lease from Picture in Picture, the device's lock), whatever
    /// else holds. Mute is the output's own.
    public static func heard(appForeground: Bool, sceneForeground: Bool, pipActive: Bool, pipPaused: Bool,
                             appLocked: Bool = false) -> Bool {
        guard !appLocked else { return false }
        return (appForeground && sceneForeground) || (pipActive && !pipPaused)
    }
}

/// Picture in Picture's hold on the app's audio session (`.playback`, mixing with other audio), as a rule.
/// AVKit starts Picture in Picture by itself as the person leaves the app only when it finds an active
/// playback session, and the engine runs only while the sound is heard, so the window offered for Picture
/// in Picture holds the session itself:
///
/// - while it is offered and its scene is foreground-active (what the automatic start needs);
/// - for `backgroundSettle` after the scene leaves the foreground, so the session is still active when
///   AVKit decides, and no longer if Picture in Picture did not start;
/// - while Picture in Picture is active, paused or not (`setPictureInPicture`; its `didStop` lets go);
/// - never after the session's end or an App Lock lock (`end`), until offered again.
///
/// Every event returns the change to make of the session (`true`: take it, `false`: let it go), or nil for
/// none. Times are the caller's seconds (monotonic). Pure.
public struct PictureInPictureHold: Equatable, Sendable {
    /// How long after the scene leaves the foreground an offer keeps the session for AVKit's start.
    public static let backgroundSettle: Double = 1.0

    /// Picture in Picture is offered for this window (PiPPolicy's offered).
    public private(set) var offered = false
    /// This window's scene is foreground-active.
    public private(set) var foregroundActive: Bool
    /// Picture in Picture shows this window's picture (AVKit's didStart … didStop), paused or not.
    public private(set) var pipActive = false
    /// When the scene left the foreground (nil while it is foreground-active).
    public private(set) var leftForegroundAt: Double?
    /// What was last asked of the session.
    public private(set) var held = false

    public init(foregroundActive: Bool = true) {
        self.foregroundActive = foregroundActive
    }

    /// Whether the session is to be held at `now`.
    public func wants(at now: Double) -> Bool {
        if pipActive { return true }
        guard offered else { return false }
        if foregroundActive { return true }
        guard let left = leftForegroundAt else { return false }
        return now - left < Self.backgroundSettle
    }

    /// When the settle after leaving the foreground ends while it holds the session: the caller looks
    /// again then (`tick`). Nil when nothing waits on the clock.
    public var settleEnds: Double? {
        guard held, offered, !foregroundActive, !pipActive, let left = leftForegroundAt else { return nil }
        return left + Self.backgroundSettle
    }

    /// Offered for Picture in Picture, or no longer.
    public mutating func setOffered(_ on: Bool, at now: Double) -> Bool? {
        offered = on
        return settle(at: now)
    }

    /// The scene became foreground-active, or left (the settle starts).
    public mutating func setForegroundActive(_ on: Bool, at now: Double) -> Bool? {
        if on != foregroundActive {
            foregroundActive = on
            leftForegroundAt = on ? nil : now
        }
        return settle(at: now)
    }

    /// Picture in Picture started (AVKit's didStart) or stopped (didStop).
    public mutating func setPictureInPicture(active: Bool, at now: Double) -> Bool? {
        pipActive = active
        return settle(at: now)
    }

    /// The caller's look at `settleEnds`.
    public mutating func tick(at now: Double) -> Bool? { settle(at: now) }

    /// The session ended, or App Lock locked: nothing offered and nothing showing; the session goes now.
    public mutating func end(at now: Double) -> Bool? {
        offered = false
        pipActive = false
        return settle(at: now)
    }

    private mutating func settle(at now: Double) -> Bool? {
        let want = wants(at: now)
        guard want != held else { return nil }
        held = want
        return want
    }
}

/// One window's hold on the app's audio session for Picture in Picture, carried out in order on a queue of
/// its own (activating a session can block a while, so never on the main thread). A take that failed (a
/// call has the session) holds nothing, so the give that follows gives nothing back, and asking again while
/// wanted tries again; a take while held and a give while not are nothing. Given back when it goes.
///
/// A media services reset (iOS's `mediaServicesWereResetNotification`, observed here) leaves every session
/// object new and inactive: a held session is given back and taken again (`.playback`, mixing with other
/// audio), so AVKit still finds an active playback session for Picture in Picture.
public final class PictureInPictureSessionHold: @unchecked Sendable {
    private let hold: @Sendable (Bool) -> Bool
    private let queue = DispatchQueue(label: "darko.pip.session", qos: .userInitiated)
    private let lock = NSLock()
    /// Touched under `lock`.
    private var held = false
    /// iOS: the media services reset's observer, removed when the hold goes.
    private var resetObserver: (any NSObjectProtocol)?

    /// `hold(true)` takes the session and answers whether it holds it now; `hold(false)` lets it go (iOS:
    /// `AudioOutput.holdSessionForPictureInPicture`, which the convenience `init()` uses).
    public init(hold: @escaping @Sendable (Bool) -> Bool) {
        self.hold = hold
        #if os(iOS)
        resetObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                                                               object: nil, queue: nil) { [weak self] _ in
            self?.mediaServicesWereReset()
        }
        #endif
    }

    deinit {
        if let resetObserver { NotificationCenter.default.removeObserver(resetObserver) }
        lock.lock()
        let wasHeld = held
        held = false
        lock.unlock()
        if wasHeld { _ = hold(false) }
    }

    /// Whether the session is held for this window now.
    public var isHeld: Bool {
        lock.lock()
        defer { lock.unlock() }
        return held
    }

    /// Held or let go, in the order asked, on the hold's queue. Any thread.
    public func request(_ want: Bool) {
        queue.async { [self] in _ = set(want) }
    }

    /// Held or let go now, on the caller's thread (the queue's work, and tests). Answers whether it holds.
    @discardableResult
    public func set(_ want: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if want, !held {
            held = hold(true)
        } else if !want, held {
            held = hold(false)
        }
        return held
    }

    /// The media services were reset (iOS posts `mediaServicesWereResetNotification`; observed here): a held
    /// session is given back and taken again, in order with the requests, on the hold's queue; one not held
    /// is left alone. A take that fails then holds nothing, and the next request tries again. Any thread.
    public func mediaServicesWereReset() {
        queue.async { [self] in _ = retake() }
    }

    /// The reset's work, on the caller's thread (the queue's, and tests): answers whether it holds now.
    @discardableResult
    public func retake() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard held else { return false }
        _ = hold(false)
        held = hold(true)
        return held
    }

    /// Waits for every request made before it (tests, teardown).
    public func flush() { queue.sync {} }
}
