import DarkoCore
import Foundation
import Testing

/// A made-up word only; no real password appears in any test.
let madeUpWord = Array("pretend-word-42".utf8)

@Suite("DARKO_EXT M2 sub-ops (0x20–0x42)")
struct DarkoWireProductivityTests {
    // MARK: Numbers

    @Test func claimedNumbersAndFeatures() {
        #expect(DarkoWire.Sub.lockState == 0x20 && DarkoWire.Sub.unlockRequest == 0x21
                && DarkoWire.Sub.unlockResult == 0x22)
        #expect(DarkoWire.Sub.overviewRequest == 0x30 && DarkoWire.Sub.overviewState == 0x31
                && DarkoWire.Sub.overviewCancel == 0x32)
        #expect(DarkoWire.Sub.windowAaSet == 0x40 && DarkoWire.Sub.windowAaState == 0x41
                && DarkoWire.Sub.windowAaCaps == 0x42)
        #expect(DarkoFeatures.autoUnlock.rawValue == 4 && DarkoFeatures.overview.rawValue == 8
                && DarkoFeatures.windowAa.rawValue == 16)
        #expect(DarkoFeatures.all.rawValue == 0x1FF) // M3 adds the menu bar (1 << 6) and the curtain (1 << 7); 10C 1 << 8
        #expect(DarkoWire.extVersion == 1) // additive sub-ops only
        // The features in force are the intersection: an M1 Host keeps M2 off.
        #expect(DarkoFeatures.all.intersection([.fidelity, .audio]) == [.fidelity, .audio])
        let hello = DarkoExtMessage.extHello(DarkoExtHello())
        #expect(hello.encodePayload() == [0x01, 0xFF, 0x01, 0x00, 0x00, 0x01, 0x01])
    }

    // MARK: Exact bytes

    @Test func lockStateBytes() {
        let m = DarkoExtMessage.lockState(DarkoLockState(epoch: 0x0102, state: .lockedReady, canUnlock: true,
                                                         reason: .none, retryAfterSec: 0x0304))
        #expect(m.encodeBody() == [0x20, 0x02, 0x01, 0x02, 0x01, 0x00, 0x04, 0x03])
        #expect(m.encodeTLV() == [0xDA, 0x08, 0x20, 0x02, 0x01, 0x02, 0x01, 0x00, 0x04, 0x03])
        #expect(DarkoWire.decodeControlTLV(m.encodeTLV()) == m)
        let refused = DarkoExtMessage.lockState(DarkoLockState(epoch: 9, state: .offConsole, canUnlock: false,
                                                               reason: .offConsole))
        #expect(refused.encodeBody() == [0x20, 0x09, 0x00, 0x03, 0x00, 0x06, 0x00, 0x00])
        #expect(DarkoExtMessage.decode(body: refused.encodeBody()) == refused)
        #expect(LockScreenState.locked.isLocked && LockScreenState.lockedReady.isLocked)
        #expect(!LockScreenState.unlocked.isLocked && !LockScreenState.offConsole.isLocked)
    }

    @Test func unlockRequestBytes() throws {
        let r = try #require(DarkoUnlockRequest(requestID: 7, epoch: 0x0102, password: madeUpWord))
        let m = DarkoExtMessage.unlockRequest(r)
        let body = m.encodeBody()
        #expect(body.count == 263)
        #expect(Array(body.prefix(7)) == [0x21, 0x07, 0x00, 0x02, 0x01, 0x0F, 0x00])
        #expect(Array(body[7 ..< 22]) == madeUpWord)
        #expect(body[22...].allSatisfy { $0 == 0 })
        // 263 = 0x107: LEB128 0x87 0x02.
        let tlv = m.encodeTLV()
        #expect(Array(tlv.prefix(4)) == [0xDA, 0x87, 0x02, 0x21] && tlv.count == 266)
        #expect(DarkoExtMessage.decode(body: body) == m)
        #expect(DarkoWire.decodeControlTLV(tlv) == m)
    }

    @Test(arguments: [1, 2, 15, 100, 255, 256])
    func unlockRequestIsAlways263Bytes(length: Int) throws {
        let pw = [UInt8](repeating: 0x61, count: length)
        let m = DarkoExtMessage.unlockRequest(try #require(DarkoUnlockRequest(requestID: 1, epoch: 1, password: pw)))
        #expect(m.encodePayload().count == DarkoUnlockRequest.payloadLength)
        #expect(m.encodeBody().count == 263)
        #expect(m.encodeTLV().count == 266)
        guard case let .unlockRequest(back)? = DarkoExtMessage.decode(body: m.encodeBody()) else {
            Issue.record("did not decode")
            return
        }
        #expect(back.password == pw)
    }

    @Test func unlockRequestNeedsOneTo256Bytes() {
        #expect(DarkoUnlockRequest(requestID: 1, epoch: 1, password: []) == nil)
        #expect(DarkoUnlockRequest(requestID: 1, epoch: 1, password: [UInt8](repeating: 0x61, count: 257)) == nil)
        #expect(DarkoUnlockRequest(requestID: 1, epoch: 1, password: [UInt8](repeating: 0x61, count: 256)) != nil)
    }

    @Test func unlockResultBytes() {
        let m = DarkoExtMessage.unlockResult(DarkoUnlockResult(requestID: 7, epoch: 0x0102, result: .wrongPassword,
                                                               retryAfterSec: 900))
        #expect(m.encodeBody() == [0x22, 0x07, 0x00, 0x02, 0x01, 0x01, 0x84, 0x03])
        #expect(DarkoExtMessage.decode(body: m.encodeBody()) == m)
        let typed = DarkoExtMessage.unlockResult(DarkoUnlockResult(requestID: 0xFFFF, epoch: 0, result: .typed))
        #expect(typed.encodeBody() == [0x22, 0xFF, 0xFF, 0x00, 0x00, 0x08, 0x00, 0x00])
    }

    @Test func onlyWrongPasswordIsAMiss() {
        #expect(UnlockResultCode.allCases.count == 10)
        #expect(UnlockResultCode.allCases.map(\.rawValue) == Array(0 ... 9))
        #expect(UnlockResultCode.allCases.filter(\.countsAsMiss) == [.wrongPassword])
        #expect(Set(UnlockResultCode.allCases.filter(\.somethingWasTyped)) == [.unlocked, .wrongPassword, .typed])
        #expect(UnlockResultCode.allCases.filter(\.isInterim) == [.typed])
    }

    @Test func overviewBytes() {
        let req = DarkoExtMessage.overviewRequest(DarkoOverviewRequest(seq: 0x0A0B, displayID: 0x0102_0304,
                                                                       maxSide: 480, quality: 50, format: .jpeg))
        #expect(req.encodeBody() == [0x30, 0x0B, 0x0A, 0x04, 0x03, 0x02, 0x01, 0xE0, 0x01, 0x32, 0x01])
        #expect(DarkoExtMessage.decode(body: req.encodeBody()) == req)
        let all = DarkoOverviewRequest(seq: 1)
        #expect(all.displayID == DarkoOverviewRequest.allDisplays && all.maxSide == 480 && all.quality == 50)

        let state = DarkoExtMessage.overviewState(DarkoOverviewState(seq: 5, displayID: 2, status: .sending,
                                                                     totalBytes: 40_000))
        #expect(state.encodeBody() == [0x31, 0x05, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x40, 0x9C, 0x00, 0x00])
        #expect(DarkoExtMessage.decode(body: state.encodeBody()) == state)

        let cancel = DarkoExtMessage.overviewCancel(DarkoOverviewCancel(seq: 0x1234))
        #expect(cancel.encodeBody() == [0x32, 0x34, 0x12])
        #expect(DarkoExtMessage.decode(body: cancel.encodeBody()) == cancel)
        #expect(DarkoOverviewCancel().cancelsAll && !DarkoOverviewCancel(seq: 3).cancelsAll)
    }

    @Test func overviewRequestClampsWhenMadeAndRefusesWhenRead() {
        let low = DarkoOverviewRequest(seq: 1, maxSide: 10, quality: 0, format: .heic)
        #expect(low.maxSide == 64 && low.quality == 1)
        let high = DarkoOverviewRequest(seq: 1, maxSide: 5000, quality: 200)
        #expect(high.maxSide == 960 && high.quality == 100)
        let ok: [UInt8] = [0x30, 0x01, 0x00, 0, 0, 0, 0, 0x40, 0x00, 0x01, 0x02] // 64, quality 1, heic
        #expect(DarkoExtMessage.decode(body: ok) != nil)
        var side63 = ok; side63[7] = 63
        var side961 = ok; side961[7] = 0xC1; side961[8] = 0x03
        var q0 = ok; q0[9] = 0
        var q101 = ok; q101[9] = 101
        var f0 = ok; f0[10] = 0
        var f3 = ok; f3[10] = 3
        for bad in [side63, side961, q0, q101, f0, f3] { #expect(DarkoExtMessage.decode(body: bad) == nil) }
    }

    @Test func windowAaBytes() {
        let set = DarkoExtMessage.windowAaSet(DarkoWindowAaSet(seq: 1, windowID: 0xABCD, enabled: true, aaX100: 75,
                                                               paneWidth: 1180, paneHeight: 820))
        #expect(set.encodeBody() == [0x40, 0x01, 0x00, 0xCD, 0xAB, 0x00, 0x00, 0x01, 0x4B, 0x00, 0x9C, 0x04,
                                     0x34, 0x03])
        #expect(DarkoExtMessage.decode(body: set.encodeBody()) == set)

        let applied = DarkoWindowAaState.appliedAaX100(paneWidth: 1180, actualWidth: 1422)
        #expect(applied == 83) // round(118000 / 1422) = round(82.98)
        let state = DarkoExtMessage.windowAaState(DarkoWindowAaState(seq: 1, windowID: 0xABCD, status: .applied,
                                                                     flags: [.minClamped, .staged],
                                                                     appliedAaX100: applied, actualWidth: 1422,
                                                                     actualHeight: 988))
        #expect(state.encodeBody() == [0x41, 0x01, 0x00, 0xCD, 0xAB, 0x00, 0x00, 0x01, 0x05, 0x53, 0x00, 0x8E,
                                       0x05, 0xDC, 0x03])
        #expect(DarkoExtMessage.decode(body: state.encodeBody()) == state)

        let caps = DarkoExtMessage.windowAaCaps(DarkoWindowAaCaps(flags: [.accessibility, .stageAvailable],
                                                                  stageDisplayID: 0x10))
        #expect(caps.encodeBody() == [0x42, 0x03, 0x10, 0x00, 0x00, 0x00])
        #expect(DarkoExtMessage.decode(body: caps.encodeBody()) == caps)
    }

    @Test func windowAaValues() {
        #expect(DarkoWindowAaSet.allowedAaX100 == AaScale.detents.map { UInt16($0 * 100) })
        #expect(DarkoWindowAaSet(seq: 0, windowID: 1, enabled: true, aaX100: 80, paneWidth: 1, paneHeight: 1)
            .aaX100 == 75)
        #expect(DarkoWindowAaSet(seq: 0, windowID: 1, enabled: true, aaX100: 0, paneWidth: 1, paneHeight: 1)
            .aaX100 == 50)
        #expect(DarkoWindowAaSet(seq: 0, windowID: 1, enabled: true, aa: 1.3, paneWidth: 1, paneHeight: 1).aa == 1.25)
        #expect(DarkoWindowAaState.appliedAaX100(paneWidth: 1000, actualWidth: 0) == 0)
        #expect(DarkoWindowAaState.appliedAaX100(paneWidth: 65535, actualWidth: 1) == UInt16.max)
        // Unknown flag bits are ignored.
        let state = DarkoExtMessage.decode(body: [0x41, 0, 0, 1, 0, 0, 0, 0x01, 0xF9, 100, 0, 1, 0, 1, 0])
        guard case let .windowAaState(s)? = state else { Issue.record("not decoded"); return }
        #expect(s.flags == [.minClamped, .restorePending])
        let caps = DarkoExtMessage.decode(body: [0x42, 0xFC, 0, 0, 0, 0])
        #expect(caps == .windowAaCaps(DarkoWindowAaCaps(flags: .stageEnabled)))
    }

    @Test func payloadLengthsMatchTheTable() {
        for m in Self.samples {
            let n: Int = switch m {
            case .lockState: DarkoLockState.payloadLength
            case .unlockRequest: DarkoUnlockRequest.payloadLength
            case .unlockResult: DarkoUnlockResult.payloadLength
            case .overviewRequest: DarkoOverviewRequest.payloadLength
            case .overviewState: DarkoOverviewState.payloadLength
            case .overviewCancel: DarkoOverviewCancel.payloadLength
            case .windowAaSet: DarkoWindowAaSet.payloadLength
            case .windowAaState: DarkoWindowAaState.payloadLength
            case .windowAaCaps: DarkoWindowAaCaps.payloadLength
            default: -1
            }
            #expect(m.encodePayload().count == n, "\(m.sub)")
        }
        let table: [Int] = [7, 262, 7, 10, 11, 2, 13, 14, 5]
        #expect(table == [
            DarkoLockState.payloadLength, DarkoUnlockRequest.payloadLength, DarkoUnlockResult.payloadLength,
            DarkoOverviewRequest.payloadLength, DarkoOverviewState.payloadLength, DarkoOverviewCancel.payloadLength,
            DarkoWindowAaSet.payloadLength, DarkoWindowAaState.payloadLength, DarkoWindowAaCaps.payloadLength,
        ])
    }

    // MARK: Forward compatibility

    @Test(arguments: DarkoWireProductivityTests.samples)
    func roundTripsAndIgnoresTrailingBytes(message: DarkoExtMessage) {
        #expect(DarkoExtMessage.decode(body: message.encodeBody()) == message)
        #expect(DarkoWire.decodeControlTLV(message.encodeTLV()) == message)
        #expect(DarkoExtMessage.decode(body: message.encodeBody() + [0xFF, 0x00, 0x12]) == message)
    }

    @Test func unclaimedSubOpsStayUnknown() {
        for sub: UInt8 in [0x23, 0x2F, 0x33, 0x43, 0x7F] {
            #expect(DarkoExtMessage.decode(body: [sub, 1, 2, 3]) == .unknown(sub: sub, body: [1, 2, 3]))
        }
        #expect(DarkoWire.decodeControlTLV([0xDA, 0x02, 0x7F, 0x09]) == .unknown(sub: 0x7F, body: [0x09]))
        #expect(DarkoExtMessage.unknown(sub: 0x23, body: [5]).encodeBody() == [0x23, 5])
    }

    // MARK: Malformed

    @Test(arguments: DarkoWireProductivityTests.samples)
    func everyTruncationIsMalformed(message: DarkoExtMessage) {
        let body = message.encodeBody()
        for n in 1 ..< body.count {
            #expect(DarkoExtMessage.decode(body: Array(body.prefix(n))) == nil, "prefix \(n) of sub \(message.sub)")
        }
    }

    @Test func malformedUnlockRequests() throws {
        let good = DarkoExtMessage.unlockRequest(try #require(DarkoUnlockRequest(requestID: 1, epoch: 2,
                                                                                 password: madeUpWord))).encodeBody()
        var len0 = good; len0[5] = 0; len0[6] = 0
        var len257 = good; len257[5] = 0x01; len257[6] = 0x01
        var len300 = good; len300[5] = 0x2C; len300[6] = 0x01
        var padding = good; padding[7 + 15] = 0x01 // the first padding byte
        var lastPadding = good; lastPadding[262] = 0x20
        let short = Array(good.prefix(262)) // 261 payload bytes
        for bad in [len0, len257, len300, padding, lastPadding, short] {
            #expect(DarkoExtMessage.decode(body: bad) == nil)
        }
        // Exactly the password's bytes, nothing more: a length one short leaves a non-zero "padding" byte.
        var shorter = good; shorter[5] = 14
        #expect(DarkoExtMessage.decode(body: shorter) == nil)
        // A zero inside the password is fine for the codec (typability is a separate check).
        var inner = good; inner[8] = 0
        #expect(DarkoExtMessage.decode(body: inner) != nil)
    }

    @Test func outOfRangeValuesAreMalformed() {
        #expect(DarkoExtMessage.decode(body: [0x20, 0, 0, 4, 1, 0, 0, 0]) == nil) // state 4
        #expect(DarkoExtMessage.decode(body: [0x20, 0, 0, 1, 2, 0, 0, 0]) == nil) // canUnlock 2
        #expect(DarkoExtMessage.decode(body: [0x20, 0, 0, 1, 0, 7, 0, 0]) == nil) // reason 7
        #expect(DarkoExtMessage.decode(body: [0x22, 0, 0, 0, 0, 10, 0, 0]) == nil) // result 10
        #expect(DarkoExtMessage.decode(body: [0x31, 0, 0, 0, 0, 0, 0, 7, 0, 0, 0, 0]) == nil) // status 7
        #expect(DarkoExtMessage.decode(body: [0x40, 0, 0, 1, 0, 0, 0, 2, 100, 0, 1, 0, 1, 0]) == nil) // enabled 2
        #expect(DarkoExtMessage.decode(body: [0x40, 0, 0, 1, 0, 0, 0, 1, 80, 0, 1, 0, 1, 0]) == nil) // aa 80
        #expect(DarkoExtMessage.decode(body: [0x40, 0, 0, 1, 0, 0, 0, 0, 0, 0, 1, 0, 1, 0]) == nil) // aa 0
        #expect(DarkoExtMessage.decode(body: [0x41, 0, 0, 1, 0, 0, 0, 9, 0, 100, 0, 1, 0, 1, 0]) == nil) // status 9
        // Every listed value decodes.
        for s in LockScreenState.allCases {
            #expect(DarkoExtMessage.decode(body: [0x20, 0, 0, s.rawValue, 0, 0, 0, 0]) != nil)
        }
        for c in UnlockResultCode.allCases {
            #expect(DarkoExtMessage.decode(body: [0x22, 0, 0, 0, 0, c.rawValue, 0, 0]) != nil)
        }
        for s in WindowAaStatus.allCases {
            #expect(DarkoExtMessage.decode(body: [0x41, 0, 0, 1, 0, 0, 0, s.rawValue, 0, 100, 0, 1, 0, 1, 0]) != nil)
        }
    }

    // MARK: Redaction

    @Test func passwordNeverPrints() throws {
        let secret = "pretend-word-42"
        var r = try #require(DarkoUnlockRequest(requestID: 3, epoch: 4, password: Array(secret.utf8)))
        let m = DarkoExtMessage.unlockRequest(r)
        var dumped = ""
        dump(r, to: &dumped)
        var dumpedMessage = ""
        dump(m, to: &dumpedMessage)
        let printed = [String(describing: r), String(reflecting: r), "\(r)", r.description, r.debugDescription,
                       dumped, String(describing: m), String(reflecting: m), "\(m)", dumpedMessage,
                       String(describing: [m]), String(describing: Optional(m))]
        for text in printed {
            #expect(!text.contains(secret), "leaked: \(text.count) chars")
            #expect(!text.contains("pretend"))
            #expect(text.contains("<redacted>"))
        }
        #expect(r.description == "<redacted>" && r.debugDescription == "<redacted>")
        #expect(Mirror(reflecting: r).children.isEmpty)
        // The length doesn't show either: every printed form is the same for a 1-byte and a 256-byte password.
        let one = try #require(DarkoUnlockRequest(requestID: 3, epoch: 4, password: [0x61]))
        let long = try #require(DarkoUnlockRequest(requestID: 3, epoch: 4,
                                                   password: [UInt8](repeating: 0x61, count: 256)))
        #expect(String(describing: DarkoExtMessage.unlockRequest(one))
                == String(describing: DarkoExtMessage.unlockRequest(long)))
        var d1 = "", d2 = ""
        dump(one, to: &d1)
        dump(long, to: &d2)
        #expect(d1 == d2)
        // Zeroized: empty, and never encodes as a valid request again.
        r.zeroize()
        #expect(r.password.isEmpty)
        #expect(DarkoExtMessage.decode(body: DarkoExtMessage.unlockRequest(r).encodeBody()) == nil)
    }

    @Test func secretWipe() {
        var bytes: [UInt8] = madeUpWord
        DarkoSecret.wipe(&bytes)
        #expect(bytes.isEmpty)
        var data = Data(madeUpWord)
        DarkoSecret.wipe(&data)
        #expect(data.isEmpty)
    }

    // MARK: Typable passwords

    @Test func typablePasswords() {
        #expect(UnlockPasswordRules.isTypable("pretend-word-42"))
        #expect(UnlockPasswordRules.isTypable("pässwörd 日本 🐱 ~!@#$%^&*()"))
        #expect(UnlockPasswordRules.isTypable(String(repeating: "a", count: 256)))
        #expect(UnlockPasswordRules.isTypable(String(repeating: "é", count: 128))) // 256 bytes
        #expect(!UnlockPasswordRules.isTypable(String(repeating: "é", count: 129))) // 258 bytes
        #expect(!UnlockPasswordRules.isTypable(String(repeating: "a", count: 257)))
        #expect(!UnlockPasswordRules.isTypable(""))
        for bad in ["a\tb", "a\nb", "a\rb", "\u{0}", "a\u{1B}b", "a\u{7F}", "a\u{85}b", "a\u{9F}", "a\u{2028}b",
                    "a\u{2029}"] {
            #expect(!UnlockPasswordRules.isTypable(bad), "\(Array(bad.unicodeScalars.map(\.value)))")
        }
        #expect(UnlockPasswordRules.isTypable("a\u{A0}b")) // no-break space is text
        // Not UTF-8: a cut sequence, a lone continuation, an overlong NUL, a surrogate, past U+10FFFF.
        for bytes: [UInt8] in [[0x61, 0xC3], [0x80], [0xC0, 0x80], [0xED, 0xA0, 0x80], [0xF4, 0x90, 0x80, 0x80],
                               [0xFF]] {
            #expect(!UnlockPasswordRules.isTypable(bytes))
        }
        #expect(UnlockPasswordRules.isTypable([0xC3, 0xA9]))
    }

    // MARK: Fuzz

    /// 10,000 random bodies, each tried as every M2 sub-op and as one more sub-op cycling through 0x00–0xFF: never
    /// traps, and whatever decodes re-encodes to a body that decodes the same (an unlock request to 262 bytes).
    @Test func fuzzNeverTrapsAndRoundTrips() {
        var rng = SplitMix64(seed: 0xDA_2026_0002)
        let m2: [UInt8] = [0x20, 0x21, 0x22, 0x30, 0x31, 0x32, 0x40, 0x41, 0x42]
        var decoded: [UInt8: Int] = [:]
        for i in 0 ..< 10_000 {
            let length = Int(rng.next() % 300)
            var payload = (0 ..< length).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
            if rng.next() % 2 == 0 { Self.bias(&payload, toward: m2[Int(rng.next() % 9)], rng: &rng) }
            for sub in m2 + [UInt8(truncatingIfNeeded: i)] {
                guard let m = DarkoExtMessage.decode(body: [sub] + payload) else { continue }
                decoded[sub, default: 0] += 1
                #expect(m.sub == sub)
                let again = m.encodeBody()
                #expect(DarkoExtMessage.decode(body: again) == m)
                #expect(DarkoWire.decodeControlTLV(m.encodeTLV()) == m)
                if case .unlockRequest = m { #expect(again.count == 263) }
            }
        }
        for sub in m2 { #expect(decoded[sub, default: 0] > 50, "sub \(sub) decoded \(decoded[sub, default: 0])") }
    }

    /// Makes half the bodies valid-looking for one sub-op (in-range enums, a zero-padded unlock request), so the
    /// success paths get exercised as well as the refusals.
    static func bias(_ p: inout [UInt8], toward sub: UInt8, rng: inout SplitMix64) {
        func pad(_ n: Int) { if p.count < n { p += [UInt8](repeating: 0, count: n - p.count) } }
        switch sub {
        case 0x20:
            pad(7); p[2] %= 4; p[3] %= 2; p[4] %= 7
        case 0x21:
            pad(262)
            let n = Int(rng.next() % 256) + 1
            p[4] = UInt8(truncatingIfNeeded: n)
            p[5] = UInt8(n >> 8)
            for i in (6 + n) ..< 262 { p[i] = 0 }
        case 0x22:
            pad(7); p[4] %= 10
        case 0x30:
            pad(10)
            let side = 64 + Int(rng.next() % 897)
            p[6] = UInt8(truncatingIfNeeded: side)
            p[7] = UInt8(side >> 8)
            p[8] = 1 + p[8] % 100
            p[9] = 1 + p[9] % 2
        case 0x31:
            pad(11); p[6] %= 7
        case 0x40:
            pad(13); p[6] %= 2; p[7] = [50, 75, 100, 125, 150][Int(rng.next() % 5)]; p[8] = 0
        case 0x41:
            pad(14); p[6] %= 9
        default:
            pad(5)
        }
    }

    // MARK: Samples

    static let samples: [DarkoExtMessage] = [
        .lockState(DarkoLockState(epoch: 1, state: .locked, canUnlock: true)),
        .lockState(DarkoLockState(epoch: 0xFFFF, state: .unlocked, canUnlock: false, reason: .rateLimited,
                                  retryAfterSec: 899)),
        .unlockRequest(DarkoUnlockRequest(requestID: 1, epoch: 1, password: madeUpWord)!),
        .unlockRequest(DarkoUnlockRequest(requestID: 2, epoch: 3, password: [UInt8](repeating: 0x7A, count: 256))!),
        .unlockResult(DarkoUnlockResult(requestID: 1, epoch: 1, result: .unlocked)),
        .unlockResult(DarkoUnlockResult(requestID: 1, epoch: 1, result: .rateLimited, retryAfterSec: 600)),
        .overviewRequest(DarkoOverviewRequest(seq: 1, displayID: 0, maxSide: 960, quality: 100, format: .heic)),
        .overviewState(DarkoOverviewState(seq: 1, displayID: 7, status: .noScreenRecording)),
        .overviewCancel(DarkoOverviewCancel(seq: 0)),
        .windowAaSet(DarkoWindowAaSet(seq: 9, windowID: 1, enabled: false, aaX100: 100, paneWidth: 0, paneHeight: 0)),
        .windowAaState(DarkoWindowAaState(seq: 9, windowID: 1, status: .pending, flags: .known, appliedAaX100: 150,
                                          actualWidth: 800, actualHeight: 600)),
        .windowAaCaps(DarkoWindowAaCaps(flags: .known, stageDisplayID: 0xFFFF_FFFF)),
    ]
}
