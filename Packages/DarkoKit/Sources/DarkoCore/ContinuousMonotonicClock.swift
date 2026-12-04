// The input lease's clock on the Host: monotonic, and counting while the Mac sleeps.
//
// Glass Act's `MonotonicClock.nowUS` (`DispatchTime.uptimeNanoseconds`) is `mach_absolute_time`, which stops while
// the Mac sleeps (`CLOCK_UPTIME_RAW`, clock_gettime(3)). A lease token issued before a sleep would come out of it
// only as old as the awake time around it, so a stamp or a held press from before the sleep could look fresh after
// it. `CLOCK_MONOTONIC_RAW` (`mach_continuous_time`) is the same timebase and keeps counting while asleep
// (`_time.h`: `_CLOCK_MONOTONIC_RAW = 4`, `_CLOCK_UPTIME_RAW = 8`; clock_gettime(3): "unaffected by frequency or time
// adjustments", and `CLOCK_UPTIME_RAW` "does not increment while the system is asleep").

#if canImport(Darwin)
import Darwin

public enum ContinuousMonotonicClock {
    /// Monotonic µs that keep counting while the Mac sleeps (`CLOCK_MONOTONIC_RAW`, `mach_continuous_time`). Never
    /// set back; unaffected by NTP and by the user's clock.
    public static var nowUS: UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1000 }

    /// Monotonic µs that stop while the Mac sleeps (`CLOCK_UPTIME_RAW`, `mach_absolute_time`): the clock of Glass
    /// Act's `MonotonicClock.nowUS` and `DispatchTime.uptimeNanoseconds`, and of `HostEngine`'s arrival stamps.
    public static var uptimeUS: UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000 }

    /// A stamp on the uptime clock (`stampUS`, an engine's arrival), carried onto the continuous one: the continuous
    /// time now, less the stamp's age by the uptime clock. A stamp from the future (a clock read out of order) is
    /// now; nothing goes below 0.
    public static func continuous(fromUptimeUS stampUS: UInt64, uptimeNowUS: UInt64,
                                  continuousNowUS: UInt64) -> UInt64 {
        let age = uptimeNowUS > stampUS ? uptimeNowUS - stampUS : 0
        return continuousNowUS > age ? continuousNowUS - age : 0
    }

    /// `continuous(fromUptimeUS:…)` with both clocks read now.
    public static func continuous(fromUptimeUS stampUS: UInt64) -> UInt64 {
        let uptime = uptimeUS
        return continuous(fromUptimeUS: stampUS, uptimeNowUS: uptime, continuousNowUS: nowUS)
    }
}
#endif
