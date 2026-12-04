import DarkoCore
import DarkoSync
import Foundation
import Testing

let fpA = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90"
let fpB = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"
let t0 = Date(timeIntervalSince1970: 1_796_299_200) // 2026-12-03T12:00:00Z

func studio(editedAt: Date = t0, name: String = "Studio", removed: Bool = false) -> HostRecordV1 {
    HostRecordV1(fp: fpA, name: name,
                 addrs: [HostAddress(kind: .lan, host: "studio.local", port: 4433),
                         HostAddress(kind: .tailscale, host: "100.64.1.2", port: 4433),
                         HostAddress(kind: .magicDNS, host: "studio.tailnet.ts.net", port: 4433)],
                 prefs: HostPrefs(source: "display", view: "fit", fidelity: 0, aa: 1.0, audio: true),
                 editedAt: editedAt, removed: removed)
}

@Suite("HostRecordV1")
struct HostRecordTests {
    @Test func recordNameIsDeterministic() {
        // hex(SHA256("darko-display.host.v1|" + fp))[0..<32], checked against `shasum -a 256`.
        #expect(HostRecordV1.recordName(fingerprint: fpA) == "h-ffa32bc5777c5d9a6cc04902f021774b")
        #expect(studio().recordName == "h-ffa32bc5777c5d9a6cc04902f021774b")
        // Case and whitespace don't make a second record.
        #expect(HostRecordV1.recordName(fingerprint: " " + fpA.uppercased() + "\n") == studio().recordName)
        #expect(HostRecordV1.recordName(fingerprint: fpB) != studio().recordName)
        #expect(HostRecordV1.recordName(fingerprint: fpB).count == 34)
        #expect(HostRecordV1.recordName(fingerprint: "") == "h-c0ad5c27a9ee612a2437867c9d284ee5")
    }

    @Test func blueprintJSONDecodes() throws {
        let json = """
        { "v": 1, "fp": "\(fpA)", "keyAlg": "p256-spki-sha256",
          "name": "Studio",
          "addrs": [ {"kind":"lan","host":"studio.local","port":4433},
                     {"kind":"tailscale","host":"100.64.1.2","port":4433},
                     {"kind":"magicdns","host":"studio.tailnet.ts.net","port":4433} ],
          "prefs": {"source":"display","view":"fit","fidelity":0,"aa":1.0,"audio":true},
          "editedAt": "2026-12-03T12:00:00Z", "removed": false }
        """
        let r = try HostRecordV1.decode(json: Data(json.utf8))
        #expect(r == studio())
        #expect(r.keyAlg == HostRecordV1.keyAlgorithm && r.v == 1)
    }

    @Test func jsonRoundTrip() throws {
        let r = studio(editedAt: t0 + 0.123_456)
        #expect(r.editedAt == t0 + 0.123) // millisecond precision, fixed at creation
        let data = try r.jsonData()
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains(#""editedAt":"2026-12-03T12:00:00.123Z""#))
        #expect(text.contains(#""keyAlg":"p256-spki-sha256""#))
        #expect(text.contains(#""removed":false"#))
        #expect(try HostRecordV1.decode(json: data) == r)
        // Sorted keys: equal records encode to equal bytes.
        #expect(try studio(editedAt: t0 + 0.123).jsonData() == data)
    }

    @Test func forwardCompatibleFields() throws {
        let json = """
        {"v":1,"fp":"\(fpB.uppercased())","editedAt":"2026-12-03T12:00:00.5Z","future":"x",
         "addrs":[{"kind":"bonjour","host":"m.local","port":1}],"prefs":{"aa":0.75,"pip":true}}
        """
        let r = try HostRecordV1.decode(json: Data(json.utf8))
        #expect(r.fp == fpB)
        #expect(r.name == "" && !r.removed && r.keyAlg == HostRecordV1.keyAlgorithm)
        #expect(r.addrs.first?.kind == HostAddress.Kind(rawValue: "bonjour"))
        #expect(r.prefs == HostPrefs(aa: 0.75))
        #expect(r.editedAt == t0 + 0.5)
        #expect(throws: (any Error).self) { try HostRecordV1.decode(json: Data("{\"v\":1}".utf8)) }
        #expect(throws: (any Error).self) {
            try HostRecordV1.decode(json: Data(#"{"v":1,"fp":"x","editedAt":"yesterday"}"#.utf8))
        }
    }

    @Test func pinKeys() {
        #expect(HostAddress(kind: .lan, host: " Studio.Local. ", port: 4433).pinKey == "studio.local:4433")
    }
}

@Suite("Host directory rules")
struct HostDirectoryRulesTests {
    @Test func newestEditWins() {
        let old = studio(editedAt: t0, name: "Old")
        let new = studio(editedAt: t0 + 10, name: "New")
        #expect(HostDirectoryRules.decide(local: old, remote: new) == .takeRemote)
        #expect(HostDirectoryRules.decide(local: new, remote: old) == .keepLocal)
        #expect(HostDirectoryRules.decide(local: nil, remote: old) == .insertRemote)
        #expect(HostDirectoryRules.merged(local: new, remote: old).name == "New")
        #expect(HostDirectoryRules.merged(local: old, remote: new).name == "New")
        // A tie between two values goes to the same one on every device, whichever side holds it.
        let tie = studio(editedAt: t0, name: "Remote")
        #expect(HostDirectoryRules.merged(local: old, remote: tie).name == "Remote")
        #expect(HostDirectoryRules.merged(local: tie, remote: old).name == "Remote")
    }

    @Test func mergeDirectories() {
        let a1 = studio(editedAt: t0, name: "A1")
        let a2 = studio(editedAt: t0 + 5, name: "A2")
        let b = HostRecordV1(fp: fpB, name: "Basement", editedAt: t0)
        let merged = HostDirectoryRules.merge([a2, b], [a1])
        #expect(merged.map(\.name) == ["A2", "Basement"])
        #expect(HostDirectoryRules.merge([a1], [a2, b]).map(\.name) == ["A2", "Basement"])
    }

    @Test func tombstones() {
        let r = studio()
        let t = HostDirectoryRules.tombstone(r, at: t0 + 60)
        #expect(t.removed && t.addrs.isEmpty && t.prefs == .empty)
        #expect(t.recordName == r.recordName && t.fp == r.fp && t.name == "Studio")
        #expect(t.editedAt == t0 + 60)
        // A live copy from a device that never saw the removal can't bring it back, however new (M3 review F).
        #expect(HostDirectoryRules.decide(local: t, remote: studio(editedAt: t0 + 30)) == .keepLocal)
        #expect(HostDirectoryRules.decide(local: t, remote: studio(editedAt: t0 + 90)) == .keepLocal)
        #expect(HostDirectoryRules.merged(local: studio(editedAt: t0 + 90), remote: t).removed)
        // Adding it back on a device that held the tombstone does.
        let back = HostDirectoryRules.edited(t, to: studio(editedAt: t0 + 90))
        #expect(back?.removed == false && back?.effectiveStamps.restored == t0 + 90)
        #expect(HostDirectoryRules.decide(local: t, remote: back!) == .takeRemote)
        #expect(HostDirectoryRules.edited(t, to: studio(editedAt: t0 + 90), restoringRemoved: false) == nil)
    }

    @Test func tombstoneGarbageCollectionAfter30Days() {
        let t = HostDirectoryRules.tombstone(studio(), at: t0)
        let live = HostRecordV1(fp: fpB, name: "B", editedAt: t0 - 365 * 86_400)
        let day = 86_400.0
        #expect(!HostDirectoryRules.isGarbageCollectable(t, now: t0 + 29 * day))
        #expect(HostDirectoryRules.isGarbageCollectable(t, now: t0 + 30 * day))
        #expect(!HostDirectoryRules.isGarbageCollectable(live, now: t0 + 1000 * day)) // only tombstones
        let split = HostDirectoryRules.garbageCollect([t, live], now: t0 + 31 * day)
        #expect(split.kept == [live] && split.purged == [t])

        var snapshot = HostDirectorySnapshot(records: [t, live])
        let early = snapshot.garbageCollect(now: t0 + day)
        #expect(early.isEmpty)
        let due = snapshot.garbageCollect(now: t0 + 30 * day)
        #expect(due == [t.recordName])
        #expect(snapshot.all == [live])
    }

    @Test func pinCheckNeverOverwritesALocalPin() {
        #expect(HostDirectoryRules.checkPin(localFingerprint: nil, directoryFingerprint: fpA) == .newHost)
        #expect(HostDirectoryRules.checkPin(localFingerprint: "", directoryFingerprint: fpA) == .newHost)
        #expect(HostDirectoryRules.checkPin(localFingerprint: fpA.uppercased(), directoryFingerprint: fpA) == .matches)
        #expect(HostDirectoryRules.checkPin(localFingerprint: fpB, directoryFingerprint: fpA)
                == .keyChanged(localFP: fpB, directoryFP: fpA))

        let r = studio()
        let localPins = ["studio.local:4433": fpA, "100.64.1.2:4433": fpB]
        let checks = HostDirectoryRules.pinChecks(for: r) { localPins[$0.pinKey] }
        #expect(checks.map(\.check) == [.matches, .keyChanged(localFP: fpB, directoryFP: fpA), .newHost])
        // Only the address with no pin may be seeded; the changed key needs confirmation on this device.
        let seed = HostDirectoryRules.seedablePins(for: r) { localPins[$0.pinKey] }
        #expect(seed.map(\.host) == ["studio.tailnet.ts.net"])
        #expect(HostDirectoryRules.seedablePins(for: HostDirectoryRules.tombstone(r, at: t0)) { _ in nil }.isEmpty)
    }

    @Test func snapshotRules() {
        var s = HostDirectorySnapshot()
        let first = s.upsert(studio(editedAt: t0 + 10, name: "New"))
        let same = s.upsert(studio(editedAt: t0 + 12, name: "New")) // says nothing new: untouched
        #expect(first && !same)
        #expect(s.record(fingerprint: fpA)?.editedAt == t0 + 10)
        // A local edit takes effect even when this device's clock is behind the copy it edits.
        let behind = s.upsert(studio(editedAt: t0, name: "Behind"))
        #expect(behind && s.record(fingerprint: fpA)?.name == "Behind")
        #expect(s.record(fingerprint: fpA)?.editedAt == t0 + 10.001)
        let older = s.receive(studio(editedAt: t0 + 5, name: "Older remote"))
        let newer = s.receive(studio(editedAt: t0 + 20, name: "Newer remote"))
        let other = s.receive(HostRecordV1(fp: fpB, name: "B", editedAt: t0))
        #expect(older == .keepLocal && newer == .takeRemote && other == .insertRemote)
        #expect(s.visible.map(\.name) == ["B", "Newer remote"])
        let removed = s.remove(fingerprint: fpA, at: t0 + 30)
        #expect(removed?.removed == true)
        #expect(s.visible.map(\.name) == ["B"])
        #expect(s.all.count == 2)
        let missing = s.remove(fingerprint: "ff", at: t0)
        #expect(missing == nil)
        s.drop(recordName: HostRecordV1.recordName(fingerprint: fpB))
        #expect(s.visible.isEmpty)
    }
}

@Suite("LocalHostDirectory") @MainActor
struct LocalHostDirectoryTests {
    let folder = FileManager.default.temporaryDirectory
        .appending(path: "darko-sync-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    var store: HostDirectoryStore {
        HostDirectoryStore(url: folder.appending(path: HostDirectoryStore.fileName, directoryHint: .notDirectory))
    }

    @Test func persistenceRoundTrip() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let dir = try LocalHostDirectory(store: store, now: { t0 })
        #expect(dir.hosts.isEmpty)
        var changes = 0
        dir.onChange = { changes += 1 }
        try dir.save(studio())
        try dir.save(HostRecordV1(fp: fpB, name: "Basement", addrs: [HostAddress(kind: .lan, host: "b.local")],
                                  editedAt: t0))
        try dir.save(studio(editedAt: t0 + 5)) // says nothing new: nothing written
        #expect(changes == 2)

        let reopened = try LocalHostDirectory(store: store)
        #expect(reopened.hosts.map(\.name) == ["Basement", "Studio"])
        #expect(reopened.record(fingerprint: fpA) == studio())

        try reopened.remove(fingerprint: fpA, at: t0 + 60)
        #expect(reopened.record(fingerprint: fpA) == nil)
        let third = try LocalHostDirectory(store: store, now: { t0 + 31 * 86_400 })
        #expect(third.hosts.map(\.name) == ["Basement"])
        #expect(third.snapshot.all.count == 2) // the tombstone is kept until it's 30 days old
        await third.start()
        #expect(third.snapshot.all.count == 1)
        #expect(try store.load().records.map(\.name) == ["Basement"])
    }

    @Test func fileKeepsSyncStateAndReadsOlderFiles() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var file = HostDirectoryFile()
        file.records = [studio()]
        file.syncState = Data([1, 2, 3])
        file.tags = ["h-x": Data([9])]
        file.unsent = ["h-x"]
        file.zoneMade = true
        try store.save(file)
        #expect(try store.load() == file)
        // A local save keeps the CloudKit fields it doesn't own.
        let dir = try LocalHostDirectory(store: store)
        try dir.save(HostRecordV1(fp: fpB, name: "B", editedAt: t0))
        let reread = try store.load()
        #expect(reread.syncState == Data([1, 2, 3]) && reread.zoneMade && reread.records.count == 2)
        // A file with only records (an older build) still reads.
        try Data(#"{"records":[]}"#.utf8).write(to: store.url)
        #expect(try store.load() == HostDirectoryFile())
        // A damaged file throws rather than being silently replaced.
        try Data("not json".utf8).write(to: store.url)
        #expect(throws: (any Error).self) { try LocalHostDirectory(store: store) }
    }

    @Test func missingFileIsEmpty() throws {
        #expect(try store.load() == HostDirectoryFile())
    }
}

#if canImport(CloudKit)
@Suite("CloudHostDirectory payload")
struct CloudPayloadTests {
    @Test func payloadRoundTripAndSchemaGate() throws {
        let r = studio()
        let data = try CloudHostDirectory.payload(for: r)
        #expect(CloudHostDirectory.decode(payload: data, schema: 1) == r)
        #expect(CloudHostDirectory.decode(payload: data, schema: nil) == r)
        #expect(CloudHostDirectory.decode(payload: data, schema: 2) == nil) // a newer schema is left alone
        #expect(CloudHostDirectory.decode(payload: nil, schema: 1) == nil)
        #expect(CloudHostDirectory.decode(payload: Data("{}".utf8), schema: 1) == nil)
        #expect(CloudHostDirectory.zoneName == "Hosts" && CloudHostDirectory.recordType == "DarkoHost")
        #expect(CloudHostDirectory.schemaField == "schema" && CloudHostDirectory.payloadField == "payload")
    }
}
#endif

// MARK: - M2 relay overrides (transport blueprint §3.5)

/// Today's M1 record shape (a copy of the M1 `CodingKeys` and decoder), to prove an M1 build reads M2 records.
struct M1HostRecord: Codable, Equatable {
    var v: Int
    var fp: String
    var keyAlg: String
    var name: String
    var addrs: [HostAddress]
    var prefs: HostPrefs
    var editedAt: Date
    var removed: Bool

    private enum CodingKeys: String, CodingKey {
        case v, fp, keyAlg, name, addrs, prefs, editedAt, removed
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decode(Int.self, forKey: .v)
        fp = try c.decode(String.self, forKey: .fp)
        keyAlg = try c.decodeIfPresent(String.self, forKey: .keyAlg) ?? HostRecordV1.keyAlgorithm
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        addrs = try c.decodeIfPresent([HostAddress].self, forKey: .addrs) ?? []
        prefs = try c.decodeIfPresent(HostPrefs.self, forKey: .prefs) ?? .empty
        editedAt = try c.decode(Date.self, forKey: .editedAt)
        removed = try c.decodeIfPresent(Bool.self, forKey: .removed) ?? false
    }
}

@Suite("HostRecordV1 relay (M2)")
struct HostRecordRelayTests {
    /// Exactly what an M1 build writes for `studio()`: sorted keys, millisecond dates, no `relay`.
    static let m1Fixture = #"{"addrs":[{"host":"studio.local","kind":"lan","port":4433},"#
        + #"{"host":"100.64.1.2","kind":"tailscale","port":4433},"#
        + #"{"host":"studio.tailnet.ts.net","kind":"magicdns","port":4433}],"#
        + #""editedAt":"2026-12-03T12:00:00.000Z","fp":"\#(fpA)","keyAlg":"p256-spki-sha256","name":"Studio","#
        + #""prefs":{"aa":1,"audio":true,"fidelity":0,"source":"display","view":"fit"},"removed":false,"v":1}"#

    static let relay = RelayConfig(url: "https://signal.example.net/v1", room: "room-1", enabled: false)

    static var m2Fixture: String {
        m1Fixture.replacingOccurrences(of: #","removed":false"#, with: #","relay":{"enabled":false,"#
            + #""room":"room-1","url":"https://signal.example.net/v1"},"removed":false"#)
    }

    @Test func m1JSONDecodesWithoutRelayAndReencodesByteForByte() throws {
        let r = try HostRecordV1.decode(json: Data(Self.m1Fixture.utf8))
        #expect(r.relay == nil)
        #expect(r == studio())
        #expect(String(decoding: try r.jsonData(), as: UTF8.self) == Self.m1Fixture)
        #expect(try studio().jsonData() == Data(Self.m1Fixture.utf8)) // nil relay writes no key
    }

    @Test func m2JSONRoundTrips() throws {
        var expected = studio()
        expected.relay = Self.relay
        let r = try HostRecordV1.decode(json: Data(Self.m2Fixture.utf8))
        #expect(r == expected && r.relay == Self.relay)
        #expect(String(decoding: try r.jsonData(), as: UTF8.self) == Self.m2Fixture)
        #expect(try HostRecordV1.decode(json: r.jsonData()) == r)
        // Partial overrides: each nil field stays absent.
        var partial = studio()
        partial.relay = RelayConfig(enabled: true)
        let text = String(decoding: try partial.jsonData(), as: UTF8.self)
        #expect(text.contains(#""relay":{"enabled":true}"#))
        #expect(try HostRecordV1.decode(json: Data(text.utf8)).relay == RelayConfig(enabled: true))
        let empty = try HostRecordV1.decode(json: Data(Self.m1Fixture.replacingOccurrences(
            of: #""removed":false"#, with: #""relay":{},"removed":false"#).utf8))
        #expect(empty.relay == RelayConfig())
        // The initializer takes it too.
        let made = HostRecordV1(fp: fpA, name: "Studio", editedAt: t0, relay: Self.relay)
        #expect(made.relay == Self.relay)
    }

    @Test func anM1BuildReadsAnM2Record() throws {
        let m1 = try HostRecordV1.makeDecoder().decode(M1HostRecord.self, from: Data(Self.m2Fixture.utf8))
        #expect(m1.fp == fpA && m1.name == "Studio" && m1.addrs.count == 3 && m1.editedAt == t0 && !m1.removed)
        // An M1 device that edits the record writes it back without `relay`.
        let rewritten = try HostRecordV1.makeEncoder().encode(m1)
        #expect(String(decoding: rewritten, as: UTF8.self) == Self.m1Fixture)
    }

    /// F8: an M1 device that edits an M2 record drops `relay`; the newest edit wins, and nil means the defaults,
    /// so nothing breaks.
    @Test func mergeWhenAnM1EditDropsRelay() throws {
        var mine = studio(editedAt: t0)
        mine.relay = Self.relay
        // The M1 device reads it, renames the Host later, and writes it back.
        var m1 = try HostRecordV1.makeDecoder().decode(M1HostRecord.self, from: mine.jsonData())
        m1.name = "Renamed"
        m1.editedAt = t0 + 10
        let fromM1 = try HostRecordV1.decode(json: HostRecordV1.makeEncoder().encode(m1))
        #expect(fromM1.relay == nil)
        #expect(HostDirectoryRules.decide(local: mine, remote: fromM1) == .takeRemote)
        let merged = HostDirectoryRules.merged(local: mine, remote: fromM1)
        #expect(merged.name == "Renamed" && merged.relay == nil && merged.addrs == mine.addrs)
        #expect(HostDirectoryRules.merge([mine], [fromM1]).map(\.relay) == [nil])
        // An older M1 edit loses to the M2 record, relay and all.
        m1.editedAt = t0 - 10
        let stale = try HostRecordV1.decode(json: HostRecordV1.makeEncoder().encode(m1))
        #expect(HostDirectoryRules.merged(local: mine, remote: stale).relay == Self.relay)
        // A tombstone drops the overrides with the addresses.
        #expect(HostDirectoryRules.tombstone(mine, at: t0 + 60).relay == nil)
    }

    @Test func fingerprintSpellingIsShared() {
        #expect(HostRecordV1.canonicalFingerprint(" " + fpA.uppercased() + "\n") == HostFingerprint.canonical(fpA))
        #expect(HostFingerprint.canonical(" AbC\t") == "abc")
    }
}
