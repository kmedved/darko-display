// Derived from Sill (github.com/Saffsanity/sill) iOSClient/StreamScreen.swift (TextScaleControl's ruler arithmetic) at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display.
// SPDX-License-Identifier: Apache-2.0

public import Foundation
import SillTextScale

/// The Aa ruler's arithmetic, pure so that the Mac builds and tests it too (the control itself,
/// `TextScaleControl`, is iOS's).
public enum TextScaleRuler: Sendable {
    /// Padding either side of the visible ruler; two detents show each side of the thumb.
    public static let sliderInset: CGFloat = 30
    /// The ruler's frame shows two detents either side of the thumb, whatever the detents: Off's
    /// sixth slides in as the finger nears it.
    public static let detentsEachSide = 2
    /// How much of itself a dimmed Aa shows.
    public static let unavailableOpacity = 0.35

    /// The ruler's width at `pointsPerStep` of finger travel (and ruler spacing) per detent.
    public static func width(pointsPerStep: CGFloat) -> CGFloat {
        pointsPerStep * CGFloat(2 * detentsEachSide) + sliderInset * 2
    }

    /// The detent under the thumb once the finger has moved `dx` from where it came down on `start`:
    /// the ruler follows the finger, so dragging right raises the value, one detent per
    /// `pointsPerStep`, snapped and clamped to the ends (`TextScale.snap`).
    public static func detent(from start: Double, drag dx: CGFloat, pointsPerStep: CGFloat, offered: Bool) -> Double {
        TextScale.snap(start + Double(dx / pointsPerStep) * 0.25, offered: offered)
    }

    /// Where the ruler draws `value`'s tick while `live` sits under the thumb at `midX`: the ticks
    /// slide left under the fixed thumb as the value rises.
    public static func tickX(_ value: Double, live: Double, midX: CGFloat, pointsPerStep: CGFloat) -> CGFloat {
        midX + CGFloat((value - live) / 0.25) * pointsPerStep
    }

    /// Whether a release with `live` under the thumb sets the scale (to `TextScale.scale(at: live)`):
    /// a plain tap on an untouched control changes nothing, and nor does a drag the stream stopped
    /// being sizable during (`available`).
    public static func commits(live: Double, position: Double, available: Bool) -> Bool {
        available && position != live
    }
}
