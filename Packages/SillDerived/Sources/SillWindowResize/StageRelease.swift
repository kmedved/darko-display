// Derived from Sill (github.com/Saffsanity/sill) Sources/SillHost/StageRelease.swift at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display.
// SPDX-License-Identifier: Apache-2.0

#if os(macOS)
public import CoreGraphics

/// The stage's way out (`WindowStage.releaseHome`): the staged window goes home through Accessibility,
/// and the stage display is removed only once the window server shows the window off it, or after
/// `commitDeadline`; once the display has gone, the window is watched for `afterLook` and put back once
/// if macOS moved it.
///
/// Why: the window list shows an Accessibility move only once the app commits it, a few to tens of
/// milliseconds after the writes return. If the display goes first, the window server still has the window
/// on it and dumps it on the main display, where an app that filled its screen fills the main one.
///
/// Pure.
public enum StageRelease {
    /// The longest the stage display waits for the window to leave it. Then it goes all the same (an
    /// app that never commits the move, a hung one) and the look after the removal puts the window back.
    public static let commitDeadline: Double = 1.0
    /// How often the window list is read while the display waits.
    public static let pollInterval: Double = 0.01
    /// After the removal, how long the window is watched, and how often: macOS and the app handle a
    /// display's going within a few hundred milliseconds.
    public static let afterLook: Double = 1.5
    public static let afterPoll: Double = 0.1

    /// Whether the window server shows the window off the stage display (`stage`, global points):
    /// listed at its home, or listed nowhere on the display (its home display unplugged meanwhile, so
    /// the stage's restore kept it on the main display), or not listed at all (closed). The commit moves
    /// a window in one step, so a listed frame still touching the display is the frame from before the
    /// move.
    public static func leftStage(listed: CGRect?, home: CGRect, stage: CGRect) -> Bool {
        guard let listed else { return true }
        return WindowRestore.same(listed, home) || listed.intersection(stage).isEmpty
    }

    /// While the stage display waits, `elapsed` seconds after the window was sent home.
    public enum Wait: Equatable, Sendable {
        case wait
        /// Remove the display now; `left`: the window is off it.
        case remove(left: Bool)
    }

    public static func decide(elapsed: Double, listed: CGRect?, home: CGRect, stage: CGRect) -> Wait {
        if leftStage(listed: listed, home: home, stage: stage) { return .remove(left: true) }
        return elapsed >= commitDeadline ? .remove(left: false) : .wait
    }

    /// After the removal, what the window's listing now asks for.
    public enum After: Equatable, Sendable {
        case stay
        /// macOS moved it (or it never left the display in time): put it back once.
        case putBack
        /// Not listed any more (closed): nothing to watch.
        case gone
    }

    /// `settled`: where the window was listed once it was off the display (nil when it never left in
    /// time); it is expected there, else at its home.
    public static func afterRemoval(listed: CGRect?, settled: CGRect?, home: CGRect) -> After {
        guard let listed else { return .gone }
        return WindowRestore.same(listed, settled ?? home) ? .stay : .putBack
    }
}
#endif
