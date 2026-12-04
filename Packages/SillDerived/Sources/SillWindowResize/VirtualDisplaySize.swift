// Derived from Sill (github.com/Saffsanity/sill) Sources/SillHost/CaptureScale.swift at 16a7d44 (its VirtualDisplaySize enum; the stage's use of it from Sources/SillHost/VirtualStage.swift). Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display: kept VirtualDisplaySize alone (minSide, maxSide, clamp, envelope, maxWindowSide, windowSize), wrapped in #if os(macOS) and made public; added displaySize(envelope:menuBar:) for the stage display's whole size with its menu bar (VirtualStage.ensureDisplay's arithmetic) and the doc comment's darko-display callers.
// SPDX-License-Identifier: Apache-2.0

#if os(macOS)
public import CoreGraphics
import Foundation

/// The size of the stage's extended virtual display in points, as `WindowStage` asks the app's
/// `StageDisplayProviding` for it: no side under 800 points, the least macOS keeps at 2x.
///
/// Found in Sill.log (2026-09-26 to 2026-10-15): of every display Sill made, five came up at 1x, each
/// asked with both sides under 800 points (an iPhone's envelope held upright). Each stayed at 1x until
/// the stage's 3 s wait ran out, and a window staged there was captured from a 1x display, scaled up.
/// Every display with a side of 800 points or more came up at 2x within about half a second. So every
/// side is held to 800 points or more: the smallest display made is 800×830 (800 and a 30-point menu
/// bar).
///
/// Pure (`WindowAaResizerTests` check it).
public enum VirtualDisplaySize {
    /// The least side, in points.
    public static let minSide: CGFloat = 800
    /// 4096 keeps the 2x backing store at or under 8192 pixels, the virtual display's ceiling.
    public static let maxSide: CGFloat = 4096

    /// Each side held to `minSide`…`maxSide`.
    public static func clamp(_ s: CGSize) -> CGSize {
        CGSize(width: min(max(s.width, minSide), maxSide), height: min(max(s.height, minSide), maxSide))
    }

    /// The display's size below its menu bar that fits a device's panel of `panel` points at every Aa
    /// scale and in both orientations: a square of the panel's longer edge ÷ 0.5 (the slider's smallest
    /// step). No panel (no viewport yet), or one with no area: the window's own size. Held by `clamp`
    /// either way.
    public static func envelope(panel: CGSize?, windowSize: CGSize) -> CGSize {
        guard let panel, panel.width > 0, panel.height > 0 else { return clamp(windowSize) }
        let side = ceil(max(panel.width, panel.height) / 0.5)
        return clamp(CGSize(width: side, height: side))
    }

    /// The whole display to make for `envelope` below a menu bar of `menuBar` points (VirtualStage's
    /// ensureDisplay): the envelope held by `clamp`, its height held so the menu bar still fits under
    /// `maxSide`, then the menu bar added.
    public static func displaySize(envelope: CGSize, menuBar: CGFloat) -> CGSize {
        var env = clamp(envelope)
        env.height = min(env.height, maxSide - menuBar)
        return CGSize(width: env.width, height: env.height + menuBar)
    }

    /// The most a window is asked for on the stage display, a side: the largest viewport a host takes,
    /// 16384 points at a text scale of 0.25, so the hold changes no size a host asked for before. Not
    /// the display's `maxSide`: the placement fits the window to the display anyway
    /// (`WindowStage.prepare`'s `dest`).
    public static let maxWindowSide: CGFloat = 65536

    /// The size a window should have on the stage display, in Mac points: a device's panel of `panel`
    /// points divided by its text scale (none, or one that is not a positive number, counts as 1), each
    /// side held to 1…`maxWindowSide`. No panel, or one whose sides are not positive numbers: the
    /// window's own size.
    public static func windowSize(panel: CGSize?, scale: CGFloat?, own: CGSize) -> CGSize {
        guard let panel, panel.width.isFinite, panel.height.isFinite, panel.width > 0, panel.height > 0 else { return own }
        let s = scale.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 1
        return CGSize(width: min(max((panel.width / s).rounded(), 1), maxWindowSide),
                      height: min(max((panel.height / s).rounded(), 1), maxWindowSide))
    }
}
#endif
