// DarkoAudio tests — shared helpers.
// Copyright 2026 darko-display contributors. Licensed under the Apache License, Version 2.0 (see LICENSE).

import Testing

/// Sill's checks' `check(ok, what)` as a Swift Testing expectation, so the ported checks keep their
/// wording line for line.
func check(_ ok: Bool, _ what: @autoclosure () -> String, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(ok, Comment(rawValue: what()), sourceLocation: sourceLocation)
}

func near(_ a: Double, _ b: Double, _ within: Double = 1e-6) -> Bool { abs(a - b) <= within }

/// A fixed pseudo-random sequence (Knuth's MMIX LCG), as Sill's checks use: every run sees the same numbers.
struct LCG: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
    /// A Double in [0, 1), from the top 53 bits.
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
}
