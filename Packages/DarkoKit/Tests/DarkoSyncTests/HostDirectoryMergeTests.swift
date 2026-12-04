import DarkoSync
import Foundation
import Testing

/// The per-field directory merge (M3 review F): `HostFieldStamps`, sticky removals, address union.
@Suite("Host directory per-field merge")
struct HostDirectoryMergeTests {
    static let fp = String(repeating: "ab", count: 32)
    static let base = HostRecordV1(fp: fp, name: "Studio", addrs: [HostAddress(kind: .lan, host: "studio.local")],
                                   editedAt: t0)

    /// One device: its snapshot, and what it sends (the record it holds, as `CloudHostDirectory` does).
    struct Device {
        var directory: HostDirectorySnapshot
        init(_ records: HostRecordV1...) { directory = HostDirectorySnapshot(records: records) }
        var held: HostRecordV1 { directory.record(fingerprint: HostDirectoryMergeTests.fp)! }
        mutating func edit(at time: TimeInterval, _ change: (inout HostRecordV1) -> Void) {
            var r = held
            change(&r)
            r.editedAt = t0 + time
            directory.upsert(r)
        }
    }

    /// Copies go back and forth until neither side has anything new to send.
    static func sync(_ a: inout Device, _ b: inout Device) {
        for _ in 0..<4 {
            let fromA = a.held, fromB = b.held
            let decisionB = b.directory.receive(fromA)
            let decisionA = a.directory.receive(fromB)
            if decisionA != .keepLocal && decisionB != .keepLocal { break }
        }
        #expect(a.held.isIdentical(to: b.held), "the two devices didn't converge")
    }

    /// Fable's `review_F_staleDeviceRevertsCurtainAndSkewedClockUndoesRemoval`, adapted: each device sends the record
    /// its directory holds (as `CloudHostDirectory.ckRecord` does), not the value it passed to `upsert`.
    @Test func review_F_staleDeviceKeepsTheCurtainAndASkewedClockCantUndoARemoval() throws {
        let fp = Self.fp, base = Self.base
        var mac = HostDirectorySnapshot(records: [base])
        var phone = HostDirectorySnapshot(records: [base])

        // 1. The Mac Viewer turns the curtain on (t0 + 60 s); the phone hasn't fetched and connects (t0 + 120 s),
        //    `recordConnection` rewriting its stale copy with the session's prefs.
        var curtained = base
        curtained.curtainOnConnect = true
        curtained.editedAt = t0.addingTimeInterval(60)
        let macSaved = mac.upsert(curtained)
        #expect(macSaved)
        var stale = base
        stale.prefs = HostPrefs(source: "display", view: "fit", fidelity: 0, aa: 1, audio: true)
        stale.editedAt = t0.addingTimeInterval(120)
        let phoneSaved = phone.upsert(stale)
        #expect(phoneSaved)
        let fromPhone = try #require(phone.record(fingerprint: fp)), fromMac = try #require(mac.record(fingerprint: fp))
        mac.receive(fromPhone)
        phone.receive(fromMac)
        #expect(mac.record(fingerprint: fp)?.curtainOnConnect == true, "the curtain choice made on the Mac is gone")
        #expect(phone.record(fingerprint: fp)?.curtainOnConnect == true)
        #expect(mac.record(fingerprint: fp)?.prefs == stale.prefs && phone.record(fingerprint: fp)?.prefs == stale.prefs)
        #expect(try #require(mac.record(fingerprint: fp)).isIdentical(to: try #require(phone.record(fingerprint: fp))))

        // 2. A device whose clock runs a day ahead edited the record; another device removes the Mac.
        var ahead = base
        ahead.name = "Studio (renamed on the device with the fast clock)"
        ahead.editedAt = t0.addingTimeInterval(86_400)
        var a = HostDirectorySnapshot(records: [ahead])
        var b = HostDirectorySnapshot(records: [ahead])
        let removal = a.remove(fingerprint: fp, at: t0.addingTimeInterval(300))
        let tombstone = try #require(removal)
        let decision = b.receive(tombstone)
        let fromB = try #require(b.record(fingerprint: fp))
        a.receive(fromB)
        #expect(decision == .takeRemote)
        #expect(a.visible.isEmpty, "the removed Mac is back in the list")
        #expect(b.visible.isEmpty)
    }

    @Test func aStaleDevicesConnectNeverBringsARemovedHostBack() {
        var remover = Device(Self.base), stale = Device(Self.base)
        remover.directory.remove(fingerprint: Self.fp, at: t0 + 60)
        // The stale device (never saw the removal) connects later and rewrites addresses and prefs…
        stale.edit(at: 600) {
            $0.addrs.insert(HostAddress(kind: .tailscale, host: "100.64.0.9"), at: 0)
            $0.prefs = HostPrefs(view: "follow")
        }
        // …and its clock is a day ahead when it renames it, too.
        stale.edit(at: 86_400) { $0.name = "Renamed" }
        Self.sync(&remover, &stale)
        #expect(remover.directory.visible.isEmpty && stale.directory.visible.isEmpty)
        #expect(remover.held.removed && remover.held.addrs.isEmpty && remover.held.prefs == .empty)
    }

    @Test func addingBackOnADeviceThatSawTheRemovalSticks() {
        var a = Device(Self.base), b = Device(Self.base), stale = Device(Self.base)
        a.directory.remove(fingerprint: Self.fp, at: t0 + 60)
        Self.sync(&a, &b)
        #expect(b.directory.visible.isEmpty)
        // A connect's bookkeeping that mustn't undo a removal leaves it removed.
        let fresh = HostRecordV1(fp: Self.fp, name: "Studio", addrs: [HostAddress(kind: .lan, host: "new.local")],
                                 editedAt: t0 + 120)
        let connected = b.directory.upsert(fresh, restoringRemoved: false)
        #expect(!connected)
        #expect(b.directory.visible.isEmpty)
        // The person adds it again on b: back everywhere, the stale copy's old address included only if newer.
        let added = b.directory.upsert(fresh)
        #expect(added)
        Self.sync(&a, &b)
        Self.sync(&b, &stale)
        Self.sync(&a, &stale)
        for d in [a, b, stale] {
            #expect(d.directory.visible.map(\.name) == ["Studio"])
            #expect(d.held.addrs.map(\.host) == ["new.local"]) // studio.local was removed with the Host
        }
        // Removing it again wins over the re-add.
        b.directory.remove(fingerprint: Self.fp, at: t0 + 180)
        Self.sync(&a, &b)
        #expect(a.directory.visible.isEmpty)
    }

    @Test func addressesMergeAsAUnionAndRemovalsStick() {
        let lan = HostAddress(kind: .lan, host: "studio.local")
        let ts = HostAddress(kind: .tailscale, host: "100.64.1.2")
        let dns = HostAddress(kind: .magicDNS, host: "studio.tailnet.ts.net")
        var start = Self.base
        start.addrs = [lan, ts]
        var a = Device(start), b = Device(start), stale = Device(start)
        a.edit(at: 10) { $0.addrs.append(dns) }                     // a adds one
        b.edit(at: 20) { $0.addrs.removeAll { $0.pinKey == ts.pinKey } } // b drops another
        Self.sync(&a, &b)
        #expect(Set(a.held.addrs.map(\.pinKey)) == [lan.pinKey, dns.pinKey])
        // A device that still lists the dropped address (and edits something else later) can't bring it back.
        stale.edit(at: 30) { $0.name = "Studio 2" }
        Self.sync(&a, &stale)
        #expect(Set(stale.held.addrs.map(\.pinKey)) == [lan.pinKey, dns.pinKey] && stale.held.name == "Studio 2")
        // Adding it again later does.
        stale.edit(at: 40) { $0.addrs.insert(ts, at: 0) }
        Self.sync(&a, &stale)
        #expect(a.held.addrs.first == ts)
        #expect(Set(a.held.addrs.map(\.pinKey)) == [lan.pinKey, dns.pinKey, ts.pinKey])
    }

    @Test func theNewestOrderLeads() {
        let lan = HostAddress(kind: .lan, host: "studio.local")
        let ts = HostAddress(kind: .tailscale, host: "100.64.1.2")
        var start = Self.base
        start.addrs = [lan, ts]
        var a = Device(start), b = Device(start)
        a.edit(at: 10) { $0.addrs = [ts, lan] }             // the working address moves to the front
        b.edit(at: 20) { $0.prefs = HostPrefs(audio: false) } // a later edit of something else keeps a's order
        Self.sync(&a, &b)
        #expect(b.held.addrs == [ts, lan] && b.held.prefs == HostPrefs(audio: false))
    }

    @Test func mergeIsCommutativeAndIdempotent() {
        let variants: [HostRecordV1] = {
            var out = [Self.base]
            var r = Self.base
            r.name = "Renamed"; r.editedAt = t0 + 5; out.append(r)
            r = Self.base; r.curtainOnConnect = true; r.editedAt = t0 + 5; out.append(r) // a tie with a rename
            r = Self.base; r.relay = RelayConfig(enabled: false); r.editedAt = t0 + 9; out.append(r)
            r = Self.base; r.addrs.append(HostAddress(kind: .tailscale, host: "100.64.0.1")); r.editedAt = t0 + 7
            out.append(r)
            out.append(HostDirectoryRules.tombstone(Self.base, at: t0 + 8))
            if let back = HostDirectoryRules.edited(out.last!, to: Self.base.with(editedAt: t0 + 12)) { out.append(back) }
            return out
        }()
        for x in variants {
            #expect(HostDirectoryRules.merged(local: x, remote: x).isIdentical(to: x))
            for y in variants {
                let xy = HostDirectoryRules.merged(local: x, remote: y)
                let yx = HostDirectoryRules.merged(local: y, remote: x)
                #expect(xy.isIdentical(to: yx), "\(x.name)/\(x.editedAt) vs \(y.name)/\(y.editedAt)")
                #expect(HostDirectoryRules.merged(local: xy, remote: y).isIdentical(to: xy))
                #expect(HostDirectoryRules.merged(local: x, remote: xy).isIdentical(to: xy))
            }
        }
        // Every order of meeting ends with the same directory.
        let all = HostDirectoryRules.merge(variants, [])
        let reversed = HostDirectoryRules.merge(variants.reversed(), [])
        #expect(all.count == 1 && reversed.count == 1 && all[0].isIdentical(to: reversed[0]))
    }

    @Test func stampsTravelInJSONAndOlderBuildsIgnoreThem() throws {
        var d = Device(Self.base)
        d.edit(at: 60) { $0.curtainOnConnect = true }
        let held = d.held
        let json = try held.jsonData()
        let text = String(decoding: json, as: UTF8.self)
        #expect(text.contains(#""stamps":{"#) && text.contains(#""curtain":"2026-12-03T12:01:00.000Z""#))
        let back = try HostRecordV1.decode(json: json)
        #expect(back.isIdentical(to: held) && back.stamps == held.stamps)
        // An M1 reader takes the record and drops the key, which reads as "everything as of editedAt".
        let m1 = try HostRecordV1.makeDecoder().decode(M1HostRecord.self, from: json)
        #expect(m1.editedAt == t0 + 60 && m1.name == "Studio")
        // A record never edited since it was added writes no stamps (an M3 record, byte for byte).
        #expect(!String(decoding: try Self.base.jsonData(), as: UTF8.self).contains("stamps"))
    }

    @Test func aRemovalsLifetimeCountsFromTheRemoval() {
        var ahead = Self.base
        ahead.editedAt = t0 + 86_400 // a fast clock's edit
        let t = HostDirectoryRules.tombstone(ahead, at: t0)
        #expect(t.editedAt == t0 + 86_400 && t.effectiveStamps.removed == t0 + 86_400)
        #expect(!HostDirectoryRules.isGarbageCollectable(t, now: t0 + 30 * 86_400))
        #expect(HostDirectoryRules.isGarbageCollectable(t, now: t0 + 31 * 86_400))
    }
}

private extension HostRecordV1 {
    func with(editedAt: Date) -> HostRecordV1 {
        var r = self
        r.editedAt = editedAt
        return r
    }
}
