import DarkoCore
import Testing

@Suite("DARKO_EXT M3 Privacy Curtain (0x70–0x71)")
struct DarkoWireCurtainTests {
    @Test func curtainSetBytes() {
        let m = DarkoExtMessage.curtainSet(DarkoCurtainSet(seq: 0x0102, enabled: true, hideLocalCursor: false))
        #expect(m.encodeBody() == [0x70, 0x02, 0x01, 0x01, 0x00])
        #expect(m.encodeTLV() == [0xDA, 0x05, 0x70, 0x02, 0x01, 0x01, 0x00])
        #expect(DarkoWire.decodeControlTLV(m.encodeTLV()) == m)
        #expect(m.encodePayload().count == DarkoCurtainSet.payloadLength)
        let off = DarkoExtMessage.curtainSet(DarkoCurtainSet(seq: 9, enabled: false))
        #expect(off.encodeBody() == [0x70, 0x09, 0x00, 0x00, 0x01]) // hides the cursor by default
        #expect(DarkoExtMessage.decode(body: off.encodeBody()) == off)
    }

    @Test func curtainSetRefusals() {
        #expect(DarkoExtMessage.decode(body: [0x70, 1, 0, 2, 0]) == nil) // enabled 2
        #expect(DarkoExtMessage.decode(body: [0x70, 1, 0, 1, 2]) == nil) // hideLocalCursor 2
        #expect(DarkoExtMessage.decode(body: [0x70, 1, 0, 0xFF, 1]) == nil)
        #expect(DarkoExtMessage.decode(body: [0x70, 1, 0, 1]) == nil) // short
        #expect(DarkoExtMessage.decode(body: [0x70, 1, 0, 1, 1, 0xEE]) ==
                .curtainSet(DarkoCurtainSet(seq: 1, enabled: true, hideLocalCursor: true))) // trailing ignored
    }

    @Test func curtainStateBytes() {
        let m = DarkoExtMessage.curtainState(DarkoCurtainState(seq: 0x0102, active: true, status: .virtualDisplay,
                                                               flags: [.cursorHidden, .locksOnLift], epoch: 0x0304,
                                                               screens: 2))
        #expect(m.encodeBody() == [0x71, 0x02, 0x01, 0x01, 0x05, 0x11, 0x04, 0x03, 0x02])
        #expect(m.encodeTLV() == [0xDA, 0x09, 0x71, 0x02, 0x01, 0x01, 0x05, 0x11, 0x04, 0x03, 0x02])
        #expect(DarkoWire.decodeControlTLV(m.encodeTLV()) == m)
        #expect(m.encodePayload().count == DarkoCurtainState.payloadLength)
        let unsolicited = DarkoCurtainState(active: false, status: .takenBack)
        #expect(unsolicited.seq == 0 && unsolicited.epoch == 0 && unsolicited.screens == 0)
        #expect(DarkoExtMessage.curtainState(unsolicited).encodeBody() == [0x71, 0, 0, 0, 6, 0, 0, 0, 0])
    }

    @Test func curtainStateRefusals() {
        #expect(DarkoExtMessage.decode(body: [0x71, 1, 0, 1, 9, 0, 1, 0, 1]) != nil) // liftPending
        #expect(DarkoExtMessage.decode(body: [0x71, 1, 0, 1, 10, 0, 1, 0, 1]) == nil) // unknown status
        #expect(DarkoExtMessage.decode(body: [0x71, 1, 0, 2, 1, 0, 1, 0, 1]) == nil) // active 2
        #expect(DarkoExtMessage.decode(body: [0x71, 1, 0, 1, 1, 0, 1, 0]) == nil) // short
        // Unknown flag bits are ignored; trailing bytes too.
        let decoded = DarkoExtMessage.decode(body: [0x71, 1, 0, 1, 1, 0xFF, 1, 0, 1, 0xAA])
        #expect(decoded == .curtainState(DarkoCurtainState(seq: 1, active: true, status: .active, flags: .known,
                                                           epoch: 1, screens: 1)))
    }

    @Test func enumAndFlagNumbers() {
        #expect(DarkoCurtainStatus.allCases.map(\.rawValue) == Array(0 ... 9))
        #expect(DarkoCurtainStatus.noPermission.rawValue == 2 && DarkoCurtainStatus.takenBack.rawValue == 6
                && DarkoCurtainStatus.disabledOnHost.rawValue == 7 && DarkoCurtainStatus.notAllowed.rawValue == 8)
        #expect(DarkoCurtainFlags.cursorHidden.rawValue == 1 && DarkoCurtainFlags.cursorHideUnavailable.rawValue == 2
                && DarkoCurtainFlags.localKeysUnobserved.rawValue == 4
                && DarkoCurtainFlags.locksOnLocalInput.rawValue == 8 && DarkoCurtainFlags.locksOnLift.rawValue == 16
                && DarkoCurtainFlags.dryRun.rawValue == 32 && DarkoCurtainFlags.recoveredByWatchdog.rawValue == 64)
        #expect(DarkoCurtainFlags.known.rawValue == 0x7F)
        #expect(DarkoCurtainState(active: true, status: .active, flags: DarkoCurtainFlags(rawValue: 0x80)).flags
                .isEmpty)
    }

    /// Every set and state there is round-trips (both booleans, every status, every flag combination).
    @Test func exhaustiveRoundTrip() {
        for enabled in [false, true] {
            for hide in [false, true] {
                let m = DarkoExtMessage.curtainSet(DarkoCurtainSet(seq: 0xFFFF, enabled: enabled,
                                                                   hideLocalCursor: hide))
                #expect(DarkoExtMessage.decode(body: m.encodeBody()) == m)
            }
        }
        for status in DarkoCurtainStatus.allCases {
            for f in UInt8(0) ... 0x7F {
                let m = DarkoExtMessage.curtainState(DarkoCurtainState(
                    seq: UInt16(f) * 3, active: f & 1 == 1, status: status, flags: DarkoCurtainFlags(rawValue: f),
                    epoch: UInt16(f) << 8, screens: f))
                #expect(DarkoExtMessage.decode(body: m.encodeBody()) == m)
            }
        }
    }
}
