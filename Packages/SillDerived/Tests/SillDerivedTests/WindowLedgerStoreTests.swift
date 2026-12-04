// Copyright 2026 darko-display contributors. Licensed under the Apache License 2.0.
// SPDX-License-Identifier: Apache-2.0
//
// WindowLedgerStore: the write-ahead order (on disk before the first Accessibility write), the file
// (versioned JSON, atomic, 0600, gone when empty), and every way recoverAtLaunch can go: each safety gate
// that discards an entry, Sill's rules for what is untouched, the staged rule, a home display that is
// gone, the attempts cap, and a crash at each point of a fit.

#if os(macOS)
import CoreGraphics
import Foundation
import SillWindowResize
import Testing

@MainActor
@Suite("WindowLedgerStore: write-ahead, the file, and recovery at launch")
struct WindowLedgerStoreTests {
    let original = R(100, 100, 1200, 800)
    let fitted = R(100, 100, 800, 500)
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func entry(_ id: CGWindowID = 7, record: WindowRestore.Record? = nil, pendingAsked: CGSize? = nil, staged: Bool = false,
               pid: pid_t = 100, start: UInt64 = 1_000_000, boot: String = "BOOT-A", home: String? = "MAIN-UUID",
               savedAt: Date? = nil, attempts: Int = 0) -> WindowLedgerEntry {
        let r = record ?? WindowRestore.Record(original: original, set: fitted, asked: fitted.size, moved: false)
        return WindowLedgerEntry(windowID: id, identity: WindowIdentity(pid: pid, pidStartTime: start, appName: "App", titleHash: WindowTitleHash.hash("Doc")),
                                 record: r, pendingAsked: pendingAsked, staged: staged, homeDisplayUUID: home, bootSessionUUID: boot,
                                 savedAt: savedAt ?? now, attempts: attempts)
    }

    /// A store at a fresh path holding `entries`, read back from disk as the next launch would.
    func relaunched(_ entries: [WindowLedgerEntry], clock: Date? = nil) -> WindowLedgerStore {
        let first = temporaryLedger()
        for e in entries { first.begin(e) }
        let at = clock ?? now
        return WindowLedgerStore(url: first.url, now: { at })
    }

    // MARK: The file

    @Test("JSON round trip: what is written is what the next launch reads")
    func roundTrip() throws {
        let store = temporaryLedger()
        let a = entry(7, pendingAsked: CGSize(width: 640, height: 400))
        let b = entry(9, staged: true, home: nil, attempts: 2)
        store.begin(a)
        store.begin(b)
        let again = WindowLedgerStore(url: store.url)
        #expect(again.entries == [7: a, 9: b])
        let data = try Data(contentsOf: store.url)
        let file = try #require(WindowLedgerFile.decode(data))
        #expect(file.version == WindowLedgerFile.currentVersion && file.entries == [a, b])
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("\"Doc\""), "never the title, only its hash")
        #expect(text.contains(WindowTitleHash.hash("Doc")))
    }

    @Test("another version, or no ledger at all, reads as empty")
    func versions() throws {
        let store = temporaryLedger()
        store.begin(entry())
        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: store.url)) as? [String: Any])
        json["version"] = WindowLedgerFile.currentVersion + 1
        try JSONSerialization.data(withJSONObject: json).write(to: store.url)
        #expect(WindowLedgerStore(url: store.url).isEmpty, "a newer layout is never misread")
        try Data("not json".utf8).write(to: store.url)
        #expect(WindowLedgerStore(url: store.url).isEmpty)
        #expect(WindowLedgerFile.decode(Data("{\"version\":1}".utf8)) == nil, "version 1 without entries is no ledger")
    }

    @Test("written atomically with mode 0600 in a 0700 directory; removed when empty")
    func fileMode() throws {
        let store = temporaryLedger()
        store.begin(entry())
        let attributes = try FileManager.default.attributesOfItem(atPath: store.url.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let dir = try FileManager.default.attributesOfItem(atPath: store.url.deletingLastPathComponent().path)
        #expect((dir[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: store.url.deletingLastPathComponent().path)
        #expect(leftovers.sorted() == [WindowLedgerStore.fileName, store.lockURL.lastPathComponent],
                "no temporary file left behind (the lock's file stays): \(leftovers)")
        let lock = try FileManager.default.attributesOfItem(atPath: store.lockURL.path)
        #expect((lock[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        store.remove(7)
        #expect(!FileManager.default.fileExists(atPath: store.url.path))
        #expect(store.lastWriteError == nil)
    }

    @Test("willAsk, fitted, abandon and remove keep the file in step")
    func protocolSteps() {
        let store = temporaryLedger()
        let r0 = WindowRestore.Record(original: original, set: original, asked: original.size, moved: false)
        store.begin(entry(record: r0, pendingAsked: fitted.size))
        store.fitted(7, record: WindowRestore.Record(original: original, set: fitted, asked: fitted.size, moved: false))
        var read = WindowLedgerStore(url: store.url).entry(7)
        #expect(read?.set == fitted && read?.pendingAsked == nil)
        store.willAsk(7, size: CGSize(width: 640, height: 400))
        read = WindowLedgerStore(url: store.url).entry(7)
        #expect(read?.pendingAsked == CGSize(width: 640, height: 400) && read?.set == fitted)
        store.abandon(7, hadRecord: true)
        #expect(WindowLedgerStore(url: store.url).entry(7)?.pendingAsked == nil, "a refused re-fit keeps the record")
        store.begin(entry(9, record: r0, pendingAsked: fitted.size))
        store.abandon(9, hadRecord: false)
        #expect(WindowLedgerStore(url: store.url).entry(9) == nil, "a refused first fit leaves nothing behind")
        #expect(!store.willAsk(42, size: .zero) && !store.fitted(42, record: r0), "nothing to update for a window never begun")
    }

    @Test("write-ahead: the entry is on disk before the first Accessibility write of a fit")
    func writeAhead() async {
        let mac = FakeMac()
        mac.add(7, original)
        let store = temporaryLedger()
        let resizer = WindowAaResizer(system: mac, store: store)
        await resizer.captureTargetChanged(windowID: 7)
        var seenAtFirstWrite: WindowLedgerEntry?
        var order: [String] = []
        store.onPersist = { file in order.append("persist \(file.entries.count)") }
        mac.beforeWrite = { [store] what in
            order.append(what)
            if seenAtFirstWrite == nil { seenAtFirstWrite = WindowLedgerStore(url: store.url).entry(7) }
        }
        let result = resizer.applyInPlace(WindowAaRequest(windowID: 7, enabled: true, aaX100: 100, paneWidth: 800, paneHeight: 500))
        #expect(result.status == .applied)
        let ahead = seenAtFirstWrite
        #expect(ahead != nil, "something was on disk at the first write")
        #expect(ahead?.original == original, "the original frame was on disk before anything moved")
        #expect(ahead?.pendingAsked == CGSize(width: 800, height: 500), "with the size about to be asked")
        #expect(order.first == "persist 1", "persisted first: \(order)")
        #expect(order.last == "persist 1" && store.entry(7)?.pendingAsked == nil, "and the fit recorded after: \(order)")
    }

    // MARK: Recovery: the safety gates

    @Test("a different boot: discarded, the window untouched")
    func differentBoot() {
        let mac = FakeMac()
        mac.add(7, fitted)
        mac.boot = "BOOT-B"
        let store = relaunched([entry()])
        #expect(store.recoverAtLaunch(on: mac) == [WindowLedgerRecovery(windowID: 7, outcome: .discarded(.differentBoot))])
        #expect(mac.frameOf(7) == fitted && mac.writes.isEmpty && store.isEmpty)
        #expect(WindowLedgerStore(url: store.url).isEmpty, "and gone from disk")
    }

    @Test("a dead process, or its pid reused: discarded")
    func processGates() {
        let mac = FakeMac()
        mac.add(7, fitted)
        mac.processStarts[100] = nil
        #expect(relaunched([entry()]).recoverAtLaunch(on: mac).map(\.outcome) == [.discarded(.processGone)])
        mac.processStarts[100] = 9_999_999
        #expect(relaunched([entry()]).recoverAtLaunch(on: mac).map(\.outcome) == [.discarded(.processReused)])
        mac.processStarts[100] = 1_000_000
        #expect(relaunched([entry(start: 0)]).recoverAtLaunch(on: mac).map(\.outcome) == [.discarded(.processReused)],
                "a start time never known cannot vouch for the process")
        #expect(mac.writes.isEmpty)
    }

    @Test("the window gone, owned by another process, older than 7 days, or ambiguous: discarded")
    func windowGates() {
        let mac = FakeMac()
        mac.add(7, fitted)
        mac.wins[7]?.closed = true
        #expect(relaunched([entry()]).recoverAtLaunch(on: mac).map(\.outcome) == [.discarded(.windowGone)])
        mac.wins[7]?.closed = false
        mac.wins[7]?.pid = 200
        #expect(relaunched([entry()]).recoverAtLaunch(on: mac).map(\.outcome) == [.discarded(.windowGone)])
        mac.wins[7]?.pid = 100
        let old = now.addingTimeInterval(-WindowLedgerStore.maxAge - 60)
        #expect(relaunched([entry(savedAt: old)]).recoverAtLaunch(on: mac).map(\.outcome) == [.discarded(.tooOld)])
        mac.ambiguous = [7]
        #expect(relaunched([entry()]).recoverAtLaunch(on: mac).map(\.outcome) == [.discarded(.ambiguous)])
        mac.ambiguous = []
        mac.add(8, fitted)                                      // a second window of the app at the same frame…
        mac.wins[8]?.title = "Other"
        #expect(relaunched([entry()]).recoverAtLaunch(on: mac).map(\.outcome) == [.restored(original, whole: true)],
                "…told apart by the title hash")
        mac.wins[8]?.title = "Doc"
        mac.wins[7]?.frame = fitted
        #expect(relaunched([entry()]).recoverAtLaunch(on: mac).map(\.outcome) == [.discarded(.ambiguous)], "same frame, same title: ambiguous")
        #expect(mac.frameOf(8) == fitted)
    }

    @Test("without Accessibility: kept for a launch that has it")
    func untrusted() {
        let mac = FakeMac()
        mac.add(7, fitted)
        mac.trusted = false
        let store = relaunched([entry()])
        #expect(store.recoverAtLaunch(on: mac).map(\.outcome) == [.kept])
        #expect(store.entry(7) != nil && mac.writes.isEmpty)
        mac.trusted = true
        #expect(store.recoverAtLaunch(on: mac).map(\.outcome) == [.restored(original, whole: true)])
    }

    // MARK: Recovery: what is put back

    @Test("staged and still at the stage's size: macOS dumped it as the stage died; back whole")
    func stagedAtOurSize() {
        let mac = FakeMac()
        mac.add(7, R(0, 25, 800, 500))                          // dumped on the main display at the staged size
        let staged = WindowRestore.Record(original: original, set: R(1612, 24, 800, 500), asked: CGSize(width: 800, height: 500), moved: false)
        let store = relaunched([entry(record: staged, staged: true)])
        #expect(store.recoverAtLaunch(on: mac).map(\.outcome) == [.restored(original, whole: true)])
        #expect(mac.frameOf(7) == original && store.isEmpty)
    }

    @Test("staged, but resized on the Mac since: left")
    func stagedResized() {
        let mac = FakeMac()
        mac.add(7, R(0, 25, 1000, 700))
        let staged = WindowRestore.Record(original: original, set: R(1612, 24, 800, 500), asked: CGSize(width: 800, height: 500), moved: false)
        #expect(relaunched([entry(record: staged, staged: true)]).recoverAtLaunch(on: mac).map(\.outcome) == [.left(.resized)])
        #expect(mac.frameOf(7) == R(0, 25, 1000, 700))
    }

    @Test("in place, untouched: back whole")
    func inPlaceUntouched() {
        let mac = FakeMac()
        mac.add(7, fitted)
        #expect(relaunched([entry()]).recoverAtLaunch(on: mac).map(\.outcome) == [.restored(original, whole: true)])
        #expect(mac.frameOf(7) == original)
    }

    @Test("in place, moved on the Mac: its own size where it was moved")
    func inPlaceMoved() {
        let mac = FakeMac()
        mac.add(7, R(300, 200, 800, 500))
        #expect(relaunched([entry()]).recoverAtLaunch(on: mac).map(\.outcome) == [.restored(R(300, 145, 1200, 800), whole: false)])
        #expect(mac.frameOf(7) == R(300, 145, 1200, 800), "kept on its display")
    }

    @Test("in place, resized on the Mac: left alone")
    func inPlaceResized() {
        let mac = FakeMac()
        mac.add(7, R(100, 100, 1000, 700))
        #expect(relaunched([entry()]).recoverAtLaunch(on: mac).map(\.outcome) == [.left(.resized)])
        #expect(mac.frameOf(7) == R(100, 100, 1000, 700) && mac.writes.isEmpty)
    }

    @Test("full screen: left alone")
    func fullScreen() {
        let mac = FakeMac()
        mac.add(7, R(0, 0, 1512, 982))
        mac.wins[7]?.fullScreen = true
        #expect(relaunched([entry()]).recoverAtLaunch(on: mac).map(\.outcome) == [.left(.fullScreen)])
    }

    @Test("the home display is gone: its own size, kept on the main display")
    func homeDisplayGone() {
        let mac = FakeMac()
        let external = R(2000, 100, 1200, 800)                  // was on an external display, now unplugged
        mac.add(7, R(0, 25, 800, 500))                          // dumped on the main display at the Host's size
        let staged = WindowRestore.Record(original: external, set: R(1612, 24, 800, 500), asked: CGSize(width: 800, height: 500), moved: false)
        let store = relaunched([entry(record: staged, staged: true, home: "EXTERNAL-UUID")])
        let main = R(312, 100, 1200, 800)                       // keep((2000,100,1200×800), in: (0,25,1512×920))
        #expect(store.recoverAtLaunch(on: mac).map(\.outcome) == [.restored(main, whole: true)])
        #expect(mac.frameOf(7) == main)
        // In place too.
        let mac2 = FakeMac()
        mac2.add(7, R(312, 100, 800, 500))
        let inPlace = WindowRestore.Record(original: external, set: R(312, 100, 800, 500), asked: CGSize(width: 800, height: 500), moved: false)
        #expect(relaunched([entry(record: inPlace, home: "EXTERNAL-UUID")]).recoverAtLaunch(on: mac2).map(\.outcome) == [.restored(main, whole: true)])
        // The home display still there: the original, wherever it is.
        let mac3 = FakeMac()
        mac3.displays[2] = FakeMac.Display(bounds: R(1512, 0, 1920, 1080), visible: R(1512, 25, 1920, 1055), uuid: "EXTERNAL-UUID")
        mac3.add(7, R(312, 100, 800, 500))
        #expect(relaunched([entry(record: inPlace, home: "EXTERNAL-UUID")]).recoverAtLaunch(on: mac3).map(\.outcome) == [.restored(external, whole: true)])
    }

    @Test("a restore that fails: kept with one more attempt; the third failure drops it")
    func attempts() {
        let mac = FakeMac()
        mac.add(7, fitted)
        mac.locked = true                                       // every write refused
        let store = relaunched([entry()])
        #expect(store.recoverAtLaunch(on: mac).map(\.outcome) == [.failed(attempts: 1)])
        #expect(WindowLedgerStore(url: store.url).entry(7)?.attempts == 1, "the count is on disk")
        #expect(store.recoverAtLaunch(on: mac).map(\.outcome) == [.failed(attempts: 2)])
        #expect(store.recoverAtLaunch(on: mac).map(\.outcome) == [.dropped])
        #expect(store.isEmpty && WindowLedgerStore(url: store.url).isEmpty)
        #expect(relaunched([entry(attempts: 2)]).recoverAtLaunch(on: mac).map(\.outcome) == [.dropped])
        mac.locked = false
        #expect(relaunched([entry(attempts: 2)]).recoverAtLaunch(on: mac).map(\.outcome) == [.restored(original, whole: true)],
                "the last attempt that works restores")
    }

    // MARK: Recovery: a crash at each point of a fit

    @Test("a crash between begin and the first write: home, and the entry dropped")
    func crashBeforeFirstWrite() async {
        let mac = FakeMac()
        mac.add(7, original)
        let store = temporaryLedger()
        let resizer = WindowAaResizer(system: mac, store: store)
        await resizer.captureTargetChanged(windowID: 7)
        // The Host dies at its first Accessibility write: the file is as it was then.
        var atCrash: Data?
        mac.beforeWrite = { [store] _ in if atCrash == nil { atCrash = try? Data(contentsOf: store.url) } }
        _ = resizer.applyInPlace(WindowAaRequest(windowID: 7, enabled: true, aaX100: 100, paneWidth: 800, paneHeight: 500))
        let crashed = FakeMac()
        crashed.add(7, original)                                // nothing moved before the crash
        let url = temporaryLedger().url
        try? WindowLedgerStore.atomicWrite(atCrash ?? Data(), to: url)
        let next = WindowLedgerStore(url: url, now: { Date() })
        #expect(next.entry(7)?.pendingAsked == CGSize(width: 800, height: 500))
        #expect(next.recoverAtLaunch(on: crashed).map(\.outcome) == [.home])
        #expect(next.isEmpty && crashed.writes.isEmpty)
    }

    @Test("a crash after the size went through, before the fit was recorded: back whole")
    func crashAfterSizeWrite() {
        let mac = FakeMac()
        mac.add(7, fitted)                                      // the app took the size asked
        let r0 = WindowRestore.Record(original: original, set: original, asked: original.size, moved: false)
        let store = relaunched([entry(record: r0, pendingAsked: fitted.size)])
        #expect(store.recoverAtLaunch(on: mac).map(\.outcome) == [.restored(original, whole: true)])
        #expect(mac.frameOf(7) == original)
    }

    @Test("a crash before a re-fit's write: the earlier fit's frame still goes back whole")
    func crashBeforeRefit() {
        let mac = FakeMac()
        mac.add(7, R(100, 100, 640, 400))                       // the re-fit's size landed
        let store = relaunched([entry(pendingAsked: CGSize(width: 640, height: 400))])
        #expect(store.recoverAtLaunch(on: mac).map(\.outcome) == [.restored(original, whole: true)])
    }

    @Test("several entries: each decided on its own, in window ID order")
    func several() {
        let mac = FakeMac()
        mac.add(3, fitted)
        mac.add(9, R(100, 100, 1000, 700), pid: 200)
        let store = relaunched([entry(9, pid: 200, start: 2_000_000), entry(3), entry(5, boot: "BOOT-OLD")])
        #expect(store.recoverAtLaunch(on: mac) == [
            WindowLedgerRecovery(windowID: 3, outcome: .restored(original, whole: true)),
            WindowLedgerRecovery(windowID: 5, outcome: .discarded(.differentBoot)),
            WindowLedgerRecovery(windowID: 9, outcome: .left(.resized)),
        ])
        #expect(store.isEmpty)
    }

    @Test("the rules recovery adds to Sill's")
    func rules() {
        let r = WindowRestore.Record(original: original, set: R(1612, 24, 800, 500), asked: CGSize(width: 800, height: 500), moved: false)
        #expect(WindowLedgerRecoveryRule.stagedDecision(r, current: nil, fullScreen: false) == .gone)
        #expect(WindowLedgerRecoveryRule.stagedDecision(r, current: original, fullScreen: false) == .home)
        #expect(WindowLedgerRecoveryRule.stagedDecision(r, current: R(5, 5, 800, 500), fullScreen: true) == .leave(.fullScreen))
        #expect(WindowLedgerRecoveryRule.stagedDecision(r, current: R(5, 5, 801, 502), fullScreen: false) == .restore(original, whole: true))
        #expect(WindowLedgerRecoveryRule.stagedDecision(r, current: R(5, 5, 900, 500), fullScreen: false) == .leave(.resized))
        let e = entry(record: r, pendingAsked: CGSize(width: 640, height: 400))
        #expect(WindowLedgerRecoveryRule.record(for: e, current: R(0, 0, 640, 400)).asked == CGSize(width: 640, height: 400))
        #expect(WindowLedgerRecoveryRule.record(for: e, current: R(0, 0, 800, 500)).asked == CGSize(width: 800, height: 500))
        #expect(WindowLedgerRecoveryRule.onMainDisplay(R(2000, 100, 1200, 800), mainArea: R(0, 25, 1512, 920)) == R(312, 100, 1200, 800))
        #expect(WindowTitleHash.hash("") == "cbf29ce484222325", "FNV-1a 64's offset basis")
        #expect(WindowTitleHash.hash("a") == "af63dc4c8601ec8c")
    }
}
#endif
