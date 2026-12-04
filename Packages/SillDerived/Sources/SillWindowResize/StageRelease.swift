// Derived from Sill (github.com/Saffsanity/sill) Sources/SillHost/StageRelease.swift at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display: wrapped in #if os(macOS); made StageRelease and its members public; Wait and After are Sendable; the doc comment names WindowStage.releaseHome where Sill's named VirtualStage.releaseHome.
// SPDX-License-Identifier: Apache-2.0

#if os(macOS)
public import CoreGraphics
import Foundation

/// The stage's way out (`WindowStage.releaseHome`): the staged window goes home through Accessibility,
/// and the stage display is removed only once the window server shows the window off it, or after
/// `commitDeadline`; once the display has gone, the window is watched for `afterLook` and put back once
/// if macOS moved it.
///
/// Why (Sill's test of its PR #355, 2026-11-12): Google Chrome, filling a display to the left of the
/// main one, was picked, staged, then sent home as the Desktop was picked, and the stage display was
/// removed in the same millisecond. The window list shows an Accessibility move only once the app
/// commits it, a few to tens of milliseconds after the writes return. So when the display went, the
/// window server still had Chrome on it and moved it to the main display, where Chrome, which had
/// filled its screen, filled the main one; the next pick took that for its home. Windows should return
/// to the display, size and position they were in before.
///
/// Pure (CoreGraphics' rectangles only): checked by `StageReleaseTests`.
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
    /// Two frames this close (points, on every edge) are the same place.
    public static let tolerance: CGFloat = 2

    /// Whether the window server shows the window off the stage display (`stage`, global points):
    /// listed at its home, or listed nowhere on the display (its home display unplugged meanwhile, so
    /// the stage's restore kept it on the main display), or not listed at all (closed). The commit moves
    /// a window in one step, so a listed frame still touching the display is the frame from before the
    /// move.
    public static func leftStage(listed: CGRect?, home: CGRect, stage: CGRect) -> Bool {
        guard let listed else { return true }
        if same(listed, home) { return true }
        let overlap = listed.intersection(stage)
        return overlap.isNull || overlap.width <= 0 || overlap.height <= 0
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
        return same(listed, settled ?? home) ? .stay : .putBack
    }

    public static func same(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance
            && abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }
}
#endif
