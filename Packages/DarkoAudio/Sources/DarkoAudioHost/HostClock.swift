// DarkoAudio — the Host's clock: mach uptime, in seconds and in Glass Act's captureUS microseconds.
//
// Derived from Sill (https://github.com/Saffsanity/sill @16a7d44): Sources/SillHost/AudioPipeline.swift
// (`HostClock`). Copyright 2026 Noah Saffer. Licensed under the Apache License, Version 2.0 (see LICENSE
// and NOTICE). Modifications Copyright 2026 darko-display contributors, under the same license.
//
// Changes from Sill (Apache-2.0 §4(b)):
// - Reads DispatchTime.uptimeNanoseconds (mach_absolute_time in ns), the source of Glass Act's
//   `MonotonicClock.nowUS`, instead of scaling mach_absolute_time itself (the same ticks).
// - New: `nowUS` and `microseconds(fromSeconds:)`, the captureUS convention (truncating, as Glass Act's
//   `UInt64(pts.seconds * 1_000_000)` for video FRAME captureUS).

import Dispatch

/// Seconds and microseconds of the Host clock: mach uptime, the clock ScreenCaptureKit stamps its buffers
/// with (CMClockGetHostTimeClock counts the same ticks), Glass Act's `MonotonicClock` and its video
/// FRAME `captureUS`. Never the wall clock.
public enum HostClock {
    /// Seconds of mach uptime.
    public static func now() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }

    /// Microseconds of mach uptime: exactly Glass Act's `MonotonicClock.nowUS`.
    public static var nowUS: UInt64 {
        DispatchTime.now().uptimeNanoseconds / 1_000
    }

    /// A Host time in seconds as `captureUS`: truncated to whole microseconds, 0 for a time before boot or
    /// one that is not finite.
    public static func microseconds(fromSeconds seconds: Double) -> UInt64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return UInt64(seconds * 1_000_000)
    }
}
