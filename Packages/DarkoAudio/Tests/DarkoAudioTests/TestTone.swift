// DarkoAudio tests — the test tone: 440 Hz at −30 dBFS, and a 4 ms click at each whole second of the stamps' clock.
//
// Derived from Sill (https://github.com/Saffsanity/sill @16a7d44): Sources/SillHost/TestTone.swift.
// Copyright 2026 Noah Saffer. Licensed under the Apache License, Version 2.0 (see LICENSE and NOTICE).
// Modified by darko-display contributors. Modifications Copyright 2026 darko-display contributors, under
// the same license.

import Foundation

/// A steady 440 Hz at −30 dBFS in both channels, and a 4 ms Hann-windowed 2 kHz click at −6 dBFS that starts
/// at each whole second of the stamps' clock (the Host's mach uptime), so where a decoded click lands says
/// whether the stamps are right.
struct TestTone {
    static let pitch = 440.0
    static let level = pow(10, -30.0 / 20)
    static let clickPitch = 2_000.0
    static let clickLevel = pow(10, -6.0 / 20)
    static let clickSeconds = 0.004

    let sampleRate: Double
    /// The stamps' clock (Host seconds) at frame 0.
    let clockAtFrame0: Double

    /// `frames` interleaved stereo frames from frame `start` on.
    func samples(from start: Int, frames: Int) -> [Float] {
        let clickFrames = Self.clickSeconds * sampleRate
        return (start..<(start + frames)).flatMap { k -> [Float] in
            var v = Self.level * sin(2 * .pi * Self.pitch * Double(k) / sampleRate)
            // Frames since the last whole second of the stamps' clock.
            let at = clockAtFrame0 + Double(k) / sampleRate
            let into = (at - at.rounded(.down)) * sampleRate
            if into < clickFrames {
                v += Self.clickLevel * Self.window(into / clickFrames) * sin(2 * .pi * Self.clickPitch * into / sampleRate)
            }
            return [Float(v), Float(v)]
        }
    }

    /// The click alone, one channel, from its first frame: what a check correlates against.
    static func click(sampleRate: Double) -> [Float] {
        let n = Int((clickSeconds * sampleRate).rounded())
        return (0..<n).map { i in
            Float(clickLevel * window(Double(i) / Double(n)) * sin(2 * .pi * clickPitch * Double(i) / sampleRate))
        }
    }

    /// The Hann window over 0…1.
    private static func window(_ x: Double) -> Double { 0.5 - 0.5 * cos(2 * .pi * x) }
}
