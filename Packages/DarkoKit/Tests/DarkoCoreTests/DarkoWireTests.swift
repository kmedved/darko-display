import Foundation
import DarkoCore
import Testing

@Suite("DARKO_EXT wire codec")
struct DarkoWireTests {
    // MARK: Every message

    @Test(arguments: WireVectors.golden)
    func exactBytes(message: DarkoExtMessage, body: [UInt8]) {
        #expect(message.body == body)
        #expect(DarkoExtMessage.decode(body) == message)
    }

    /// A newer peer may append fields.
    @Test(arguments: WireVectors.golden)
    func trailingBytesAreIgnored(message: DarkoExtMessage, body: [UInt8]) {
        #expect(DarkoExtMessage.decode(body + [0xFF, 0x00, 0x12, 0x34]) == message)
    }

    @Test(arguments: WireVectors.golden)
    func everyShorterBodyIsMalformed(message: DarkoExtMessage, body: [UInt8]) {
        var required = body.count
        if case .menuBarInvoke = message { required = WireVectors.legacyInvoke.count }
        for n in 1 ..< required {
            #expect(DarkoExtMessage.decode(Array(body.prefix(n))) == nil, "prefix \(n) of \(body)")
        }
    }

    @Test(arguments: WireVectors.malformed)
    func outOfRangeValuesAreMalformed(body: [UInt8]) {
        #expect(DarkoExtMessage.decode(body) == nil)
    }

    @Test(arguments: WireVectors.edges)
    func valuesAtTheBoundsAreRead(body: [UInt8]) {
        #expect(DarkoExtMessage.decode(body)?.body.starts(with: body) == true)
    }

    @Test(arguments: WireVectors.unknownFlags)
    func unknownFlagBitsAreIgnored(body: [UInt8], message: DarkoExtMessage) {
        #expect(DarkoExtMessage.decode(body) == message)
    }

    @Test func unknownSubOpsAreKept() {
        for sub: UInt8 in [0x00, 0x23, 0x2F, 0x33, 0x43, 0x7E, 0x7F, 0x89, 0x8F, 0x95, 0xFF] {
            let decoded = DarkoExtMessage.decode([sub, 1, 2, 3])
            #expect(decoded == .unknown(sub: sub, body: [1, 2, 3]))
            #expect(decoded?.body == [sub, 1, 2, 3])
        }
        #expect(DarkoExtMessage.decode([0x23]) == .unknown(sub: 0x23, body: []))
    }

    /// 40,000 mutations of the golden bodies (a byte changed, cut short, or lengthened) never trap, and whatever
    /// decodes re-encodes to a body that decodes the same.
    @Test func fuzzMutationsNeverTrapAndRoundTrip() {
        var rng = SplitMix64(seed: 0xDA_2026_0003)
        var decoded: [UInt8: Int] = [:]
        for _ in 0 ..< 40_000 {
            var body = WireVectors.golden[Int(rng.next() % UInt64(WireVectors.golden.count))].1
            for _ in 0 ... rng.next() % 3 {
                switch rng.next() % 4 {
                case 0, 1:
                    let i = 1 + Int(rng.next() % UInt64(max(1, body.count - 1)))
                    if i < body.count { body[i] = UInt8(truncatingIfNeeded: rng.next()) }
                case 2:
                    body = Array(body.prefix(1 + Int(rng.next() % UInt64(body.count))))
                default:
                    body += (0 ..< rng.next() % 8).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
                }
            }
            guard let m = DarkoExtMessage.decode(body) else { continue }
            decoded[m.sub, default: 0] += 1
            #expect(m.sub == body[0])
            #expect(DarkoExtMessage.decode(m.body) == m)
            switch m {
            case .unlockRequest: #expect(m.body.count == 263)
            case let .menuBarTree(t): #expect(t.encodedLength == m.encodePayload().count)
            default: break
            }
        }
        for sub in Set(WireVectors.golden.map(\.0.sub)) {
            #expect(decoded[sub, default: 0] > 50, "sub \(sub) decoded \(decoded[sub, default: 0])")
        }
    }

    // MARK: Numbers

    @Test func capsBit() {
        #expect(DarkoWire.hostSupportsExtensions(caps: 0x0100_0007))
        #expect(!DarkoWire.hostSupportsExtensions(caps: 0x8000_1FFF)) // upstream bits 0–12 and Duo's bit 31
    }

    @Test func rawValues() {
        #expect(LockScreenState.allCases.map(\.rawValue) == Array(0 ... 3))
        #expect(UnlockUnavailableReason.allCases.map(\.rawValue) == Array(0 ... 6))
        #expect(UnlockResultCode.allCases.map(\.rawValue) == Array(0 ... 9))
        #expect(OverviewStatus.allCases.map(\.rawValue) == Array(0 ... 6))
        #expect(WindowAaStatus.allCases.map(\.rawValue) == Array(0 ... 8))
        #expect(DarkoMenuStatus.allCases.map(\.rawValue) == Array(0 ... 11))
        #expect(DarkoMenuOutcome.allCases.map(\.rawValue) == Array(0 ... 12))
        #expect(DarkoCurtainStatus.allCases.map(\.rawValue) == Array(0 ... 9))
        #expect([DarkoFeatures.fidelity, .audio, .autoUnlock, .overview, .windowAa, .inputLease, .menuBar,
                 .privacyCurtain, .leaseAcrossRescale, .agentControl, .appLaunch, .humanText, .remoteMic].map(\.rawValue)
                == (0 ... 12).map { 1 << $0 })
        #expect(DarkoFeatures.fileDrop.rawValue == 1 << 14)
        #expect(DarkoFeatures.fileFetch.rawValue == 1 << 16)
        #expect(DarkoFileCopied.Status.allCases.map(\.rawValue) == Array(0 ... 11))
        #expect(DarkoFileGetState.Status.allCases.map(\.rawValue) == Array(0 ... 7))
        #expect(DarkoAgentAction.allCases.map(\.rawValue) == Array(0 ... 1))
        #expect(DarkoAppListStatus.allCases.map(\.rawValue) == Array(0 ... 4))
        #expect(DarkoAppLaunchStatus.allCases.map(\.rawValue) == Array(0 ... 7))
        #expect(DarkoHumanTextStatus.allCases.map(\.rawValue) == Array(0 ... 8))
        #expect([DarkoAgentFlags.active, .paused, .allowControl, .canStop].map(\.rawValue) == (0 ... 3).map { 1 << $0 })
        #expect([DarkoCurtainFlags.cursorHidden, .cursorHideUnavailable, .localKeysUnobserved, .locksOnLocalInput,
                 .locksOnLift, .dryRun, .recoveredByWatchdog].map(\.rawValue) == (0 ... 6).map { 1 << $0 })
        #expect([DarkoMenuTreeFlags.stale, .truncatedByBytes].map(\.rawValue) == [1, 2])
        #expect([DarkoMenuItemFlags.separator, .disabled, .submenu].map(\.rawValue) == [1, 2, 4])
        #expect([DarkoMenuRequestFlags.subscribe, .unsubscribe].map(\.rawValue) == [1, 2])
    }

    // MARK: Rules

    @Test func fileBytesRoundTripOnTheBulkStream() throws {
        let part = try #require(DarkoFileBytes(id: 0x0102_0304, offset: 0x0102_0304_0506_0708, bytes: Data([0xAB, 0xCD])))
        #expect(Array(part.encodeTLV()) == [0x30, 14, 4, 3, 2, 1, 8, 7, 6, 5, 4, 3, 2, 1, 0xAB, 0xCD])
        #expect(DarkoFileBytes(id: 1, offset: 0, bytes: Data()) == nil)
        #expect(DarkoFileBytes(id: 1, offset: 0, bytes: Data(count: DarkoFileBytes.maxBytes + 1)) == nil)
        let whole = try #require(DarkoFileBytes(id: 1, offset: 0, bytes: Data(count: DarkoFileBytes.maxBytes)))
        var deframer = DarkoStreamDeframer()
        deframer.append(part.encodeTLV() + whole.encodeTLV())
        for expected in [part, whole] {
            let next = deframer.next()
            #expect(next?.type == DarkoStreamType.fileBytes.rawValue)
            #expect(next.flatMap { DarkoFileBytes.decode(body: $0.body) } == expected)
        }
        #expect(DarkoFileBytes.decode(body: Data(count: 12)) == nil)
        #expect(DarkoFileBytes.decode(body: Data(count: 5)) == nil)
    }

    @Test func audioStateStringsAreBoundedAtCharacterBoundaries() {
        let s = DarkoAudioState(status: .starting, source: .test, epoch: 0, label: String(repeating: "é", count: 40),
                                problem: String(repeating: "x", count: 500))
        #expect(s.label == String(repeating: "é", count: 32)) // 64 bytes
        #expect(s.problem.utf8.count == 160)
    }

    @Test func varint() throws {
        for (value, encoded): (UInt32, [UInt8]) in [(0, [0]), (127, [0x7F]), (128, [0x80, 0x01]), (300, [0xAC, 0x02]),
                                                    (1 << 28 - 1, [0xFF, 0xFF, 0xFF, 0x7F])] {
            var w = DarkoByteWriter()
            w.varint(value)
            #expect(w.bytes == encoded)
            var r = DarkoByteReader(encoded[...])
            #expect(try r.varint() == value && r.isAtEnd)
        }
        // Cut short, a fifth byte, and overlong (a last byte of 0 after the first).
        for bad: [UInt8] in [[], [0x80], [0x80, 0x80, 0x80, 0x80, 0x01], [0x84, 0x00], [0x80, 0x80, 0x00]] {
            var r = DarkoByteReader(bad[...])
            #expect(throws: (any Error).self) { try r.varint() }
        }
    }
}

/// Deterministic generator for the fuzz tests (fixed seed, as Glass Act's loss tests).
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
