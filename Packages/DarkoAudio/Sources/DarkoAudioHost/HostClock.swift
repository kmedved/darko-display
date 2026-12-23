// DarkoAudio — the Host's clock: mach uptime, in seconds and in Glass Act's captureUS microseconds.
//
// Derived from Sill (https://github.com/Saffsanity/sill @16a7d44): Sources/SillHost/AudioPipeline.swift
// (`HostClock`). Copyright 2026 Noah Saffer. Licensed under the Apache License, Version 2.0 (see LICENSE
// and NOTICE). Modified by darko-display contributors. Modifications Copyright 2026 darko-display
// contributors, under the same license.

import Dispatch

/// Seconds and microseconds of the Host clock: mach uptime, the clock ScreenCaptureKit stamps its buffers
/// with (CMClockGetHostTimeClock counts the same ticks), Glass Act's `MonotonicClock` and its video
/// FRAME `captureUS`. Never the wall clock.
public enum HostClock {
    /// Seconds of mach uptime.
    public static func now() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }

    /// A Host time in seconds as `captureUS`: truncated to whole microseconds, 0 for a time before boot or
    /// one that is not finite.
    public static func microseconds(fromSeconds seconds: Double) -> UInt64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return UInt64(seconds * 1_000_000)
    }
}
