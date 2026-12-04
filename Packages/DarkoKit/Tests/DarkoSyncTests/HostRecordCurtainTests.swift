import DarkoCore
import DarkoSync
import Foundation
import Testing

@Suite("HostRecordV1 curtainOnConnect (M3)")
struct HostRecordCurtainTests {
    /// What an M3 build writes for `studio()` with the curtain chosen: the key sorts between `addrs` and `editedAt`.
    static func m3Fixture(_ on: Bool) -> String {
        HostRecordRelayTests.m1Fixture.replacingOccurrences(of: #"],"editedAt""#,
                                                            with: #"],"curtainOnConnect":\#(on),"editedAt""#)
    }

    @Test func m1AndM2RecordsDecodeWithoutItAndReencodeByteForByte() throws {
        let m1 = try HostRecordV1.decode(json: Data(HostRecordRelayTests.m1Fixture.utf8))
        #expect(m1.curtainOnConnect == nil)
        #expect(String(decoding: try m1.jsonData(), as: UTF8.self) == HostRecordRelayTests.m1Fixture)
        let m2 = try HostRecordV1.decode(json: Data(HostRecordRelayTests.m2Fixture.utf8))
        #expect(m2.curtainOnConnect == nil && m2.relay == HostRecordRelayTests.relay)
        #expect(String(decoding: try m2.jsonData(), as: UTF8.self) == HostRecordRelayTests.m2Fixture)
        #expect(try studio().jsonData() == Data(HostRecordRelayTests.m1Fixture.utf8)) // nil writes no key
    }

    @Test(arguments: [true, false])
    func m3JSONRoundTrips(on: Bool) throws {
        var expected = studio()
        expected.curtainOnConnect = on
        let r = try HostRecordV1.decode(json: Data(Self.m3Fixture(on).utf8))
        #expect(r == expected && r.curtainOnConnect == on)
        #expect(String(decoding: try r.jsonData(), as: UTF8.self) == Self.m3Fixture(on))
        #expect(try HostRecordV1.decode(json: r.jsonData()) == r)
        #expect(HostRecordV1(fp: fpA, name: "Studio", editedAt: t0, curtainOnConnect: on).curtainOnConnect == on)
        #expect(r != studio()) // a change other devices pick up
    }

    @Test func anOlderBuildReadsItAndDropsIt() throws {
        let older = try HostRecordV1.makeDecoder().decode(M1HostRecord.self, from: Data(Self.m3Fixture(true).utf8))
        #expect(older.fp == fpA && older.name == "Studio" && older.addrs.count == 3)
        let rewritten = try HostRecordV1.makeEncoder().encode(older)
        #expect(String(decoding: rewritten, as: UTF8.self) == HostRecordRelayTests.m1Fixture)
        #expect(try HostRecordV1.decode(json: rewritten).curtainOnConnect == nil) // nil: the default, off
    }

    @Test func tombstoneAndMergeCarryIt() {
        var mine = studio(editedAt: t0)
        mine.curtainOnConnect = true
        #expect(HostDirectoryRules.tombstone(mine, at: t0 + 60).curtainOnConnect == nil)
        var theirs = studio(editedAt: t0 + 5)
        theirs.curtainOnConnect = false
        #expect(HostDirectoryRules.merged(local: mine, remote: theirs).curtainOnConnect == false) // newest wins
        #expect(HostDirectoryRules.merged(local: theirs, remote: mine).curtainOnConnect == false)
    }
}
