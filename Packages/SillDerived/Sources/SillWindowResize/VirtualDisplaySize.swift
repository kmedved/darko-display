// Derived from Sill (github.com/Saffsanity/sill) Sources/SillHost/CaptureScale.swift and Sources/SillHost/VirtualStage.swift (ensureDisplay's arithmetic) at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display.
// SPDX-License-Identifier: Apache-2.0

#if os(macOS)
public import CoreGraphics
import Foundation

/// The size of the stage's extended virtual display in points, as `WindowStage` asks the app's
/// `StageDisplayProviding` for it. Pure.
public enum VirtualDisplaySize {
    /// The least side macOS keeps at 2x: every display made with both sides under 800 points came up
    /// at 1x and stayed there (measured), so a window staged on it was captured at 1x and scaled up.
    private static let minSide: CGFloat = 800
    /// 4096 keeps the 2x backing store at or under 8192 pixels, the virtual display's ceiling.
    static let maxSide: CGFloat = 4096

    /// Each side held to `minSide`…`maxSide`.
    public static func clamp(_ s: CGSize) -> CGSize {
        CGSize(width: min(max(s.width, minSide), maxSide), height: min(max(s.height, minSide), maxSide))
    }

    /// The display's size below its menu bar that fits a device's pane at every Aa scale and in both
    /// orientations: a square of the pane's longer edge ÷ 0.5 (the smallest step).
    public static func envelope(pane: CGSize) -> CGSize {
        let side = max(pane.width, pane.height) * 2
        return clamp(CGSize(width: side, height: side))
    }

    /// The whole display to make for `envelope` below a menu bar of `menuBar` points: the envelope held by
    /// `clamp`, its height held so the menu bar still fits under `maxSide`, then the menu bar added.
    public static func displaySize(envelope: CGSize, menuBar: CGFloat) -> CGSize {
        let env = clamp(envelope)
        return CGSize(width: env.width, height: min(env.height, maxSide - menuBar) + menuBar)
    }
}
#endif
