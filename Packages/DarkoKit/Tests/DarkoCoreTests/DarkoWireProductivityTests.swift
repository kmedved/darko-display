import DarkoCore
import Foundation
import Testing

@Suite("Auto-Unlock, All Screens and window Aa messages: their own rules")
struct DarkoWireProductivityTests {
    @Test func lockedMeansReadyOrNot() {
        #expect(LockScreenState.allCases.filter(\.isLocked) == [.locked, .lockedReady])
    }

    @Test func unlockRequestTakesOneTo256BytesAndHidesHowMany() throws {
        #expect(DarkoUnlockRequest(requestID: 1, epoch: 1, password: []) == nil)
        #expect(DarkoUnlockRequest(requestID: 1, epoch: 1, password: bytes(0x61, 257)) == nil)
        for length in [1, 2, 100, 255, 256] {
            let request = try #require(DarkoUnlockRequest(requestID: 1, epoch: 1, password: bytes(0x61, length)))
            #expect(DarkoExtMessage.unlockRequest(request).encodePayload().count == 262)
        }
    }

    @Test func onlyWrongPasswordIsAMiss() {
        #expect(UnlockResultCode.allCases.filter(\.countsAsMiss) == [.wrongPassword])
        #expect(Set(UnlockResultCode.allCases.filter(\.somethingWasTyped)) == [.unlocked, .wrongPassword, .typed])
    }

    /// The decoder refuses the same values (`WireVectors.malformed`).
    @Test func overviewRequestClampsWhenMade() {
        let low = DarkoOverviewRequest(seq: 1, maxSide: 10, quality: 0, format: .heic)
        #expect(low.maxSide == 64 && low.quality == 1)
        let high = DarkoOverviewRequest(seq: 1, maxSide: 5000, quality: 200)
        #expect(high.maxSide == 960 && high.quality == 100)
        let all = DarkoOverviewRequest(seq: 1)
        #expect(all.displayID == DarkoOverviewRequest.allDisplays && all.maxSide == 480 && all.quality == 50)
    }

    @Test func windowAaSnapsToItsDetents() {
        func set(aaX100: UInt16) -> DarkoWindowAaSet {
            DarkoWindowAaSet(seq: 0, windowID: 1, enabled: true, aaX100: aaX100, paneWidth: 1, paneHeight: 1)
        }
        #expect(DarkoWindowAaSet.allowedAaX100 == AaScale.detents.map { UInt16($0 * 100) })
        #expect(set(aaX100: 80).aaX100 == 75 && set(aaX100: 0).aaX100 == 50)
        #expect(DarkoWindowAaSet(seq: 0, windowID: 1, enabled: true, aa: 1.3, paneWidth: 1, paneHeight: 1).aa == 1.25)
    }

    // MARK: Redaction

    @Test func passwordNeverPrints() throws {
        let secret = "pretend-word-42"
        var r = try #require(DarkoUnlockRequest(requestID: 3, epoch: 4, password: utf8(secret)))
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
        #expect(DarkoExtMessage.decode(DarkoExtMessage.unlockRequest(r).body) == nil)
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
}
