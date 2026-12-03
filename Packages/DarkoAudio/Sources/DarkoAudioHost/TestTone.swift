// DarkoAudio — the test tone: 440 Hz at −30 dBFS, and a 4 ms click at each whole second of the stamps' clock.
//
// Derived from Sill (https://github.com/Saffsanity/sill @16a7d44): Sources/SillHost/TestTone.swift.
// Copyright 2026 Noah Saffer. Licensed under the Apache License, Version 2.0 (see LICENSE and NOTICE).
// Modifications Copyright 2026 darko-display contributors, under the same license.
//
// Changes from Sill (Apache-2.0 §4(b)):
// - The click falls at each whole second of the clock the packets are stamped with, which in
//   darko-display is the Host's mach uptime (`captureUS`), not the wall clock: `wallAtFrame0` became
//   `clockAtFrame0`. A checker needs only the stamps, and no wall-clock time enters the audio path.
// - Public API; otherwise unchanged (levels, pitch, click shape, phase per second of frames).

import Foundation

/// The test tone a synthetic Host sends (glassact-testhost's A/V check): a steady 440 Hz at −30 dBFS in
/// both channels, and a 4 ms Hann-windowed 2 kHz click at −6 dBFS that starts at each whole second of the
/// stamps' clock (the Host's mach uptime, `HostClock`, as `captureUS` carries it). A test host flashes
/// the screen at the same whole seconds, so the Viewer's A/V offset is measured from the stamps alone.
///
/// Frame k of the tone is at clock time `clockAtFrame0 + k ÷ sampleRate`: the samples follow the frame
/// index, never the moment they are made, so a paused tone that goes on keeps its clicks on whole seconds.
public struct TestTone: Sendable {
    public static let pitch = 440.0
    public static let level = -30.0
    public static let clickPitch = 2_000.0
    public static let clickLevel = -6.0
    /// 4 ms.
    public static let clickSeconds = 0.004

    public let sampleRate: Double
    /// The stamps' clock (Host seconds) at frame 0.
    public let clockAtFrame0: Double
    /// 440 Hz; a second source may use another, so a source change is heard.
    public var pitch = TestTone.pitch

    public init(sampleRate: Double, clockAtFrame0: Double, pitch: Double = TestTone.pitch) {
        self.sampleRate = sampleRate
        self.clockAtFrame0 = clockAtFrame0
        self.pitch = pitch
    }

    public static func amplitude(dBFS: Double) -> Double { pow(10, dBFS / 20) }

    /// `frames` interleaved stereo frames from frame `start` on.
    public func samples(from start: Int, frames: Int) -> [Float] {
        let tone = Self.amplitude(dBFS: Self.level), click = Self.amplitude(dBFS: Self.clickLevel)
        let clickFrames = Self.clickSeconds * sampleRate
        var out = [Float](repeating: 0, count: max(0, frames) * 2)
        for i in 0..<max(0, frames) {
            let k = start + i
            // The phase from the frame index, reduced per second of frames so it stays exact for hours.
            let perSecond = Int(sampleRate)
            let within = Double(k % perSecond) + (k < 0 ? Double(perSecond) : 0)
            var v = tone * sin(2 * .pi * pitch * within / sampleRate)
            // Frames since the last whole second of the stamps' clock.
            let at = clockAtFrame0 + Double(k) / sampleRate
            let into = (at - at.rounded(.down)) * sampleRate
            if into < clickFrames {
                v += click * Self.window(into / clickFrames) * sin(2 * .pi * Self.clickPitch * into / sampleRate)
            }
            out[2 * i] = Float(v)
            out[2 * i + 1] = Float(v)
        }
        return out
    }

    /// The click alone, one channel, from its first frame: what a checker correlates against.
    public static func click(sampleRate: Double) -> [Float] {
        let n = Int((clickSeconds * sampleRate).rounded())
        let a = amplitude(dBFS: clickLevel)
        return (0..<n).map { i in
            let x = Double(i)
            return Float(a * window(x / Double(n)) * sin(2 * .pi * clickPitch * x / sampleRate))
        }
    }

    /// The Hann window over 0…1.
    private static func window(_ x: Double) -> Double { 0.5 - 0.5 * cos(2 * .pi * x) }
}
