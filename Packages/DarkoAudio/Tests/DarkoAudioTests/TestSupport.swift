// DarkoAudio tests — shared helpers.
// Copyright 2026 darko-display contributors. Licensed under the Apache License, Version 2.0 (see LICENSE).

import DarkoAudioHost
import DarkoAudioWire
import DarkoCore
import Foundation
import Testing

/// `#expect(ok)`, with a message built from expressions.
func check(_ ok: Bool, _ what: @autoclosure () -> String, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(ok, Comment(rawValue: what()), sourceLocation: sourceLocation)
}

func near(_ a: Double, _ b: Double, _ within: Double = 1e-6) -> Bool { abs(a - b) <= within }

/// A fixed pseudo-random sequence (Knuth's MMIX LCG): every run sees the same numbers.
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

/// The message in one whole TLV, as the Viewer reads it.
func message(in frame: Data) -> AudioStreamMessage? {
    var d = DarkoStreamDeframer()
    d.append(frame)
    guard let (type, body) = d.next(), d.pendingByteCount == 0 else { return nil }
    return AudioStreamMessage.parseBody(type: type, body)
}

/// A source the test drives: its chunks reach the pipeline, on its queue, when the test hands them over.
final class HandSource: AudioSource, @unchecked Sendable {
    var onPCM: (@Sendable (PCMChunk) -> Void)?
    var onStopped: (@Sendable (String) -> Void)?
    func start() async throws {}
    func stop() async {}
}
