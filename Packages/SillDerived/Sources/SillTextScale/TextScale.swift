// Derived from Sill (github.com/Saffsanity/sill) Sources/StreamProtocol/TextScale.swift at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display.
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// The detents of Aa, the device's text size control, and what each one means to the Mac. A scale is device
/// points per Mac point: the host sizes what it streams to the device's panel divided by it. With no scale
/// (nil) the host leaves the window alone, and the control shows that detent as "Off", one step below 0.5×.
/// Off is offered (`offered`) only where no scale means that (`offersOff`).
///
/// Pure.
public enum TextScale: Sendable {
    /// Where the ruler puts "Off": one 0.25 step below the smallest scale.
    public static let off = 0.25
    /// The scales, 0.5× to 1.5× in 0.25 steps.
    public static let scales: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5]

    /// The ruler's detents, left to right: Off first when it is offered.
    public static func detents(offered: Bool) -> [Double] { offered ? [off] + scales : scales }

    /// Where `scale` sits on the ruler: its own value, or Off's place for nil when Off is offered,
    /// else 1× (an untouched Aa without Off is at 1×).
    public static func position(of scale: Double?, offered: Bool) -> Double { scale ?? (offered ? off : 1.0) }

    /// The scale a detent stands for: nil for Off.
    public static func scale(at position: Double) -> Double? { position == off ? nil : position }

    /// The nearest detent to `value`, clamped to the ends.
    public static func snap(_ value: Double, offered: Bool) -> Double {
        let detents = detents(offered: offered)
        let clamped = min(max(value, detents[0]), detents[detents.count - 1])
        return detents.min { abs($0 - clamped) < abs($1 - clamped) } ?? 1.0
    }

    /// "Off", or the scale with trailing zeros dropped and "×" after it: 0.5×, 1×, 1.25×.
    public static func title(at position: Double) -> String {
        position == off ? "Off" : number(position) + "×"
    }

    /// 0.5, 0.75, 1, 1.25, 1.5: trailing zeros dropped, and "1" rather than "1.0".
    public static func number(_ scale: Double) -> String {
        var text = String(format: "%.2f", scale)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    /// What VoiceOver speaks: "Off", or "1.25 times".
    public static func spoken(at position: Double) -> String {
        position == off ? "Off" : number(position) + " times"
    }

    /// The detent one step along for an accessibility increment (`up`) or decrement, stopping at the ends.
    public static func step(from position: Double, up: Bool, offered: Bool) -> Double {
        let detents = detents(offered: offered)
        let i = detents.firstIndex(of: position) ?? detents.firstIndex(of: 1.0) ?? 0
        return detents[up ? min(i + 1, detents.count - 1) : max(i - 1, 0)]
    }

    /// Whether a device's viewport going from `previous` to `now` ends a fit: it had a scale and has
    /// none, which is Aa set to Off. The host then puts the window back where it was, as when the
    /// window stops streaming.
    public static func endsFit(from previous: Double?, to now: Double?) -> Bool {
        previous != nil && now == nil
    }

    /// Whether a window's ruler has Off: everywhere but on the Mac's virtual display, where no scale is 1×.
    /// Where it streams decides (`staged`, nil until the Mac says): with the Virtual Display setting on it can
    /// stream in place all the same (no virtual display on that macOS, or a staging that failed), and a window
    /// still staged after the setting went off keeps 1×. Until the Mac says, the setting (`stageEnabled`) does.
    public static func offersOff(staged: Bool?, stageEnabled: Bool?) -> Bool { !(staged ?? stageEnabled ?? false) }
}
