import DarkoCore
import Testing

@Suite("DARKO_EXT wire codec")
struct DarkoWireTests {
    // MARK: Constants

    @Test func claimedNumbers() {
        #expect(DarkoWire.capsBit == 0x0100_0000)
        #expect(DarkoWire.controlTLVType == 0xDA)
        #expect(DarkoWire.streamPreamble == 0xDA)
        #expect(DarkoWire.extVersion == 1)
        #expect(DarkoWire.hostSupportsExtensions(caps: 0x0100_0007))
        #expect(!DarkoWire.hostSupportsExtensions(caps: 0x8000_1FFF)) // upstream bits 0–12 and Duo's bit 31
    }

    /// The engine blueprint's own pin (`DarkoWireTests` in vendor): `DA 03 02 01 00` for sub 2, body [1, 0].
    @Test func tlvFramingMatchesEngineHookPin() {
        #expect(DarkoWire.encodeControlTLV(sub: 2, payload: [1, 0]) == [0xDA, 0x03, 0x02, 0x01, 0x00])
    }

    // MARK: Exact bytes

    @Test func extHelloBytes() {
        let m = DarkoExtMessage.extHello(DarkoExtHello(extVersion: 1, features: [.fidelity, .audio],
                                                       codecs: [DarkoWire.Codec.aacELD]))
        #expect(m.encodePayload() == [0x01, 0x03, 0x00, 0x00, 0x00, 0x01, 0x01])
        #expect(m.encodeBody() == [0x01, 0x01, 0x03, 0x00, 0x00, 0x00, 0x01, 0x01])
        #expect(m.encodeTLV() == [0xDA, 0x08, 0x01, 0x01, 0x03, 0x00, 0x00, 0x00, 0x01, 0x01])
        #expect(DarkoExtMessage.decode(body: m.encodeBody()) == m)
        #expect(DarkoWire.decodeControlTLV(m.encodeTLV()) == m)
    }

    @Test func extHelloWithoutCodecs() {
        let m = DarkoExtMessage.extHello(DarkoExtHello(extVersion: 1, features: .fidelity, codecs: []))
        #expect(m.encodeBody() == [0x01, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00])
        #expect(DarkoExtMessage.decode(body: m.encodeBody()) == m)
    }

    @Test func fidelitySetBytes() {
        let params = CompressedParams(maxVideoKbps: 2500, maxTileKbps: 1000, captureScalePct: 75, holdVideo: true)
        let m = DarkoExtMessage.fidelitySet(DarkoFidelitySet(mode: .compressed, params: params))
        #expect(m.encodeBody() == [0x02, 0x02, 0xC4, 0x09, 0x00, 0x00, 0xE8, 0x03, 0x00, 0x00, 0x4B, 0x01])
        #expect(m.encodeTLV() == [0xDA, 0x0C, 0x02, 0x02, 0xC4, 0x09, 0x00, 0x00, 0xE8, 0x03, 0x00, 0x00, 0x4B, 0x01])
        #expect(DarkoExtMessage.decode(body: m.encodeBody()) == m)

        let strict = DarkoExtMessage.fidelitySet(DarkoFidelitySet(mode: .strictLossless))
        #expect(strict.encodeBody() == [0x02, 0x01, 0, 0, 0, 0, 0, 0, 0, 0, 0x00, 0x00])
        let hybrid = DarkoExtMessage.fidelitySet(DarkoFidelitySet(mode: .hybridAuto))
        #expect(hybrid.encodeBody() == [0x02, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0x00, 0x00])
    }

    /// `CompressedParams.default` travels as is; explicit 0 (automatic) and 100 (native) survive the round trip.
    @Test func fidelitySetCarriesDefaultAndExplicitValues() {
        let d = DarkoExtMessage.fidelitySet(DarkoFidelitySet(mode: .compressed, params: .default))
        #expect(d.encodeBody() == [0x02, 0x02, 0xAC, 0x0D, 0x00, 0x00, 0xDC, 0x05, 0x00, 0x00, 0x4B, 0x01])
        #expect(DarkoExtMessage.decode(body: d.encodeBody()) == d)
        let explicit = DarkoExtMessage.fidelitySet(DarkoFidelitySet(
            mode: .compressed, params: CompressedParams(maxVideoKbps: 0, maxTileKbps: 0, captureScalePct: 100)))
        #expect(explicit.encodeBody() == [0x02, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0x64, 0x00])
        #expect(DarkoExtMessage.decode(body: explicit.encodeBody()) == explicit)
    }

    @Test func fidelityStateBytes() {
        let exact = DarkoExtMessage.fidelityState(FidelityState(mode: .strictLossless, status: .applied, exact: true,
                                                                captureWidth: 5120, captureHeight: 2880))
        #expect(exact.encodeBody() == [0x03, 0x01, 0x00, 0x01, 0x00, 0x14, 0x40, 0x0B, 0x00])
        #expect(DarkoExtMessage.decode(body: exact.encodeBody()) == exact)

        let busy = DarkoExtMessage.fidelityState(FidelityState(mode: .hybridAuto, status: .partial, exact: false,
                                                               captureWidth: 1920, captureHeight: 1080,
                                                               rungHalved: true, videoActive: true))
        #expect(busy.encodeBody() == [0x03, 0x00, 0x02, 0x00, 0x80, 0x07, 0x38, 0x04, 0x03])
        #expect(DarkoExtMessage.decode(body: busy.encodeBody()) == busy)

        let video = DarkoExtMessage.fidelityState(FidelityState(mode: .compressed, status: .notNow, exact: false,
                                                                captureWidth: 1, captureHeight: 2,
                                                                videoActive: true))
        #expect(video.encodePayload().last == 0x02)
    }

    @Test func audioSetBytes() {
        let on = DarkoExtMessage.audioSet(DarkoAudioSet(enabled: true, source: .wholeMac))
        #expect(on.encodeTLV() == [0xDA, 0x03, 0x10, 0x01, 0x01])
        let off = DarkoExtMessage.audioSet(DarkoAudioSet(enabled: false, source: .followSharedContent))
        #expect(off.encodeBody() == [0x10, 0x00, 0x00])
        #expect(DarkoExtMessage.decode(body: on.encodeBody()) == on)
        #expect(DarkoExtMessage.decode(body: off.encodeBody()) == off)
    }

    @Test func audioStateBytes() {
        let m = DarkoExtMessage.audioState(DarkoAudioState(status: .capturing, source: .app, epoch: 0x0102,
                                                           label: "Safari", problem: ""))
        #expect(m.encodeBody() == [0x11, 0x02, 0x01, 0x02, 0x01, 0x06, 0x53, 0x61, 0x66, 0x61, 0x72, 0x69, 0x00])
        #expect(DarkoExtMessage.decode(body: m.encodeBody()) == m)

        let failed = DarkoExtMessage.audioState(DarkoAudioState(status: .failed, source: .desktop, epoch: 7,
                                                                label: "", problem: "No grant"))
        #expect(failed.encodeBody() == [0x11, 0x03, 0x00, 0x07, 0x00, 0x00, 0x08]
                + Array("No grant".utf8))
        #expect(DarkoExtMessage.decode(body: failed.encodeBody()) == failed)
    }

    @Test func audioStateStringsAreBoundedAtCharacterBoundaries() {
        let long = String(repeating: "é", count: 40) // 80 UTF-8 bytes
        let s = DarkoAudioState(status: .starting, source: .test, epoch: 0, label: long,
                                problem: String(repeating: "x", count: 500))
        #expect(s.label.utf8.count == 64)
        #expect(s.label == String(repeating: "é", count: 32))
        #expect(s.problem.utf8.count == 160)
        let m = DarkoExtMessage.audioState(s)
        #expect(DarkoExtMessage.decode(body: m.encodeBody()) == m)
    }

    // MARK: Forward compatibility

    @Test(arguments: DarkoWireTests.samples)
    func trailingBytesAreIgnored(message: DarkoExtMessage) {
        let body = message.encodeBody() + [0xFF, 0x00, 0x12, 0x34]
        #expect(DarkoExtMessage.decode(body: body) == message)
    }

    @Test func unknownSubOpIsKept() {
        let decoded = DarkoExtMessage.decode(body: [0x7E, 0x01, 0x02])
        #expect(decoded == .unknown(sub: 0x7E, body: [0x01, 0x02]))
        #expect(decoded?.encodeBody() == [0x7E, 0x01, 0x02])
        // 0x20 is LOCK_STATE since M2 (an empty one is malformed); 0x23 is still unclaimed.
        #expect(DarkoExtMessage.decode(body: [0x20]) == nil)
        #expect(DarkoExtMessage.decode(body: [0x23]) == .unknown(sub: 0x23, body: []))
        #expect(DarkoExtMessage.decode(body: [0xFF, 9]) == .unknown(sub: 0xFF, body: [9]))
        #expect(DarkoWire.decodeControlTLV([0xDA, 0x02, 0x80, 0x05]) == .unknown(sub: 0x80, body: [0x05]))
    }

    @Test func unknownFeatureBitsAndFlagsSurviveOrAreIgnored() {
        let hello = DarkoExtMessage.decode(body: [0x01, 0x02, 0xFF, 0xFF, 0xFF, 0xFF, 0x00])
        guard case let .extHello(h)? = hello else { Issue.record("not a hello"); return }
        #expect(h.extVersion == 2)
        #expect(h.features.contains(.all))
        #expect(h.features.rawValue == 0xFFFF_FFFF)
        // FIDELITY_SET flags beyond bit 0 are ignored.
        let set = DarkoExtMessage.decode(body: [0x02, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFE])
        #expect(set == .fidelitySet(DarkoFidelitySet(mode: .hybridAuto)))
    }

    // MARK: Malformed

    @Test func emptyBodyIsMalformed() {
        #expect(DarkoExtMessage.decode(body: []) == nil)
        #expect(DarkoWire.decodeControlTLV([0xDA, 0x00]) == nil)
    }

    @Test(arguments: DarkoWireTests.samples)
    func everyTruncationIsMalformed(message: DarkoExtMessage) {
        let body = message.encodeBody()
        for n in 1 ..< body.count {
            #expect(DarkoExtMessage.decode(body: Array(body.prefix(n))) == nil, "prefix \(n) of \(body)")
        }
    }

    @Test func outOfRangeValuesAreMalformed() {
        #expect(DarkoExtMessage.decode(body: [0x02, 0x03, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]) == nil) // mode 3
        #expect(DarkoExtMessage.decode(body: [0x03, 0x00, 0x03, 0x00, 0, 0, 0, 0, 0]) == nil) // status 3
        #expect(DarkoExtMessage.decode(body: [0x03, 0x00, 0x00, 0x02, 0, 0, 0, 0, 0]) == nil) // exact 2
        #expect(DarkoExtMessage.decode(body: [0x10, 0x02, 0x00]) == nil) // enabled 2
        #expect(DarkoExtMessage.decode(body: [0x10, 0x01, 0x02]) == nil) // source 2
        #expect(DarkoExtMessage.decode(body: [0x11, 0x05, 0x00, 0, 0, 0, 0]) == nil) // status 5
        #expect(DarkoExtMessage.decode(body: [0x11, 0x00, 0x03, 0, 0, 0, 0]) == nil) // source 3
    }

    @Test func oversizedOrInvalidStringsAreMalformed() {
        let label65 = [UInt8](repeating: 0x61, count: 65)
        #expect(DarkoExtMessage.decode(body: [0x11, 0x02, 0x00, 0x00, 0x00, 65] + label65 + [0]) == nil)
        let problem161 = [UInt8](repeating: 0x61, count: 161)
        #expect(DarkoExtMessage.decode(body: [0x11, 0x02, 0x00, 0x00, 0x00, 0, 161] + problem161) == nil)
        // A lone continuation byte is not UTF-8.
        #expect(DarkoExtMessage.decode(body: [0x11, 0x02, 0x00, 0x00, 0x00, 1, 0x80, 0]) == nil)
        // 64 and 160 bytes exactly are fine.
        let ok = [0x11, 0x02, 0x00, 0x00, 0x00, 64] + [UInt8](repeating: 0x61, count: 64)
            + [160] + [UInt8](repeating: 0x62, count: 160)
        #expect(DarkoExtMessage.decode(body: ok) != nil)
    }

    @Test func extHelloCodecCountBeyondPayloadIsMalformed() {
        #expect(DarkoExtMessage.decode(body: [0x01, 0x01, 0x03, 0, 0, 0, 0x03, 0x01, 0x01]) == nil)
    }

    @Test func tlvFramingErrors() {
        #expect(DarkoWire.decodeControlTLV([]) == nil)
        #expect(DarkoWire.decodeControlTLV([0x56, 0x03, 0x10, 0x01, 0x01]) == nil) // not 0xDA
        #expect(DarkoWire.decodeControlTLV([0xDA, 0x04, 0x10, 0x01, 0x01]) == nil) // short body
        #expect(DarkoWire.decodeControlTLV([0xDA, 0x03, 0x10, 0x01, 0x01, 0x00]) == nil) // extra after
        #expect(DarkoWire.decodeControlTLV([0xDA, 0x80, 0x80, 0x80, 0x80, 0x01]) == nil) // 5-byte varint
        #expect(DarkoWire.decodeControlTLV([0xDA, 0x83, 0x00, 0x10, 0x01, 0x01]) == .audioSet(
            DarkoAudioSet(enabled: true, source: .wholeMac))) // non-minimal varint length 3
    }

    /// Random bodies never trap, and anything that decodes re-encodes to a body that decodes the same.
    @Test func fuzzNeverCrashesAndCanonicalRoundTrips() {
        var rng = SplitMix64(seed: 0xDA_2026_1203)
        let subs: [UInt8] = [0x01, 0x02, 0x03, 0x10, 0x11, 0x20, 0x80, 0x00]
        var decodedCount = 0
        for i in 0 ..< 20_000 {
            let sub = subs[i % subs.count]
            let length = Int(rng.next() % 48)
            var body: [UInt8] = [sub]
            for _ in 0 ..< length { body.append(UInt8(truncatingIfNeeded: rng.next())) }
            // Bias some lengths into range so the string paths get exercised.
            if sub == 0x11, body.count > 5, rng.next() % 2 == 0 { body[5] = body[5] % 8 }
            guard let m = DarkoExtMessage.decode(body: body) else { continue }
            decodedCount += 1
            #expect(m.sub == sub)
            #expect(DarkoExtMessage.decode(body: m.encodeBody()) == m)
            #expect(DarkoWire.decodeControlTLV(m.encodeTLV()) == m)
        }
        #expect(decodedCount > 1000)
    }

    // MARK: Samples

    static let samples: [DarkoExtMessage] = [
        .extHello(DarkoExtHello()),
        .extHello(DarkoExtHello(extVersion: 1, features: .audio, codecs: [1, 2, 3])),
        .fidelitySet(DarkoFidelitySet(mode: .hybridAuto)),
        .fidelitySet(DarkoFidelitySet(mode: .compressed, params: CompressedParams(maxVideoKbps: 0x0102_0304,
                                                                                    maxTileKbps: 9, captureScalePct: 50,
                                                                                    holdVideo: false))),
        .fidelityState(FidelityState(mode: .strictLossless, exact: true, captureWidth: 3024, captureHeight: 1964)),
        .audioSet(DarkoAudioSet(enabled: true)),
        .audioState(DarkoAudioState(status: .locked, source: .desktop, epoch: 65535, label: "Desktop audio",
                                    problem: "The Mac is locked")),
    ]
}

/// Deterministic generator for the fuzz test (fixed seed, as Glass Act's loss tests).
struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
