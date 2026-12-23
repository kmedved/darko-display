// Copyright 2026 darko-display contributors. Licensed under the Apache License 2.0.
// SPDX-License-Identifier: Apache-2.0
//
// A stand-in Mac for SillWindowResize's tests: windows with the habits real apps have (a minimum size,
// a fixed size, full screen, a lock that refuses writes), displays with UUIDs, a process table, a boot
// session, a cursor and a clock that only moves when the code under test sleeps. Plus a stand-in for
// the app's StageDisplayProviding: extended displays placed to the right of the others, whose removal
// dumps any window still on them onto the main display, as the window server does.

#if os(macOS)
import CoreGraphics
import DarkoCore
import Foundation
import SillWindowResize

func R(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect { CGRect(x: x, y: y, width: w, height: h) }

@MainActor
final class FakeMac: @MainActor WindowAaSystem {
    typealias W = CGWindowID

    struct Win {
        var frame: CGRect
        var pid: pid_t = 100
        var app = "App"
        var title = "Doc"
        var minSize = CGSize.zero
        /// Its size cannot be written (AXUIElementIsAttributeSettable says no).
        var fixed = false
        var fullScreen = false
        var closed = false
    }

    struct Display {
        var bounds: CGRect
        var visible: CGRect
        var uuid: String
    }

    var wins: [CGWindowID: Win] = [:]
    var displays: [CGDirectDisplayID: Display] = [1: Display(bounds: R(0, 0, 1512, 982), visible: R(0, 25, 1512, 920), uuid: "MAIN-UUID")]
    let mainID: CGDirectDisplayID = 1
    var trusted = true
    var locked = false
    /// While locked, every Accessibility write is refused (the window server keeps the lock screen up).
    var lockedRefusesWrites = true
    var boot: String? = "BOOT-A"
    var processStarts: [pid_t: UInt64] = [100: 1_000_000, 200: 2_000_000]
    /// Windows `matchWindow` cannot tell apart from another.
    var ambiguous: Set<CGWindowID> = []
    var cursor = CGPoint(x: 700, y: 400)
    var clock = 0.0
    /// Every Accessibility write, cursor warp and exit-time snapshot arm/disarm, in order.
    var calls: [String] = []
    /// Called before every Accessibility write (write-ahead checks).
    var beforeWrite: ((String) -> Void)?
    /// The window server's view when it lags Accessibility's (an app that commits a move late): a frame
    /// here is what the list shows instead of the window's own.
    var listedBounds: ((CGWindowID) -> CGRect?)?
    var emergency: (id: CGWindowID, frame: CGRect)?
    /// A busy app: the size write times out (kAXErrorCannotComplete) and nothing changes.
    var sizeTimesOut = false
    /// A beach ball: the app answers no Accessibility call at all (reads give nothing, writes time out).
    var busy = false

    init() {}

    @discardableResult
    func add(_ id: CGWindowID, _ frame: CGRect, pid: pid_t = 100, app: String = "App", title: String = "Doc",
             minSize: CGSize = .zero, fixed: Bool = false) -> CGWindowID {
        wins[id] = Win(frame: frame, pid: pid, app: app, title: title, minSize: minSize, fixed: fixed)
        return id
    }

    func frameOf(_ id: CGWindowID) -> CGRect? { wins[id].flatMap { $0.closed ? nil : $0.frame } }

    private func write(_ what: String) -> Bool {
        calls.append(what)
        beforeWrite?(what)
        return !(locked && lockedRefusesWrites)
    }

    private func takes(_ id: CGWindowID, _ s: CGSize) -> CGSize {
        let m = wins[id]?.minSize ?? .zero
        return CGSize(width: max(s.width, m.width), height: max(s.height, m.height))
    }

    private func onSomeDisplay(_ r: CGRect) -> Bool { displays.values.contains { $0.bounds.intersects(r) } }

    // MARK: WindowRestore.Access

    func frame(_ w: CGWindowID) -> CGRect? { busy ? nil : frameOf(w) }
    func isFullScreen(_ w: CGWindowID) -> Bool { wins[w]?.fullScreen ?? false }
    func isListed(_ w: CGWindowID) -> Bool { frameOf(w) != nil }

    func visibleArea(around r: CGRect) -> CGRect? {
        func overlap(_ a: CGRect) -> CGFloat { let i = a.intersection(r); return i.isNull ? 0 : i.width * i.height }
        let all = displays.sorted { $0.key < $1.key }.map(\.value.visible)
        guard var best = all.first else { return nil }
        for a in all.dropFirst() where overlap(a) > overlap(best) { best = a }
        return best
    }

    func setPosition(_ w: CGWindowID, _ p: CGPoint) -> WindowRestore.Write {
        guard write("position \(w) \(Int(p.x)),\(Int(p.y))") else { return .refused(-25200) }
        if busy { return .timedOut }
        guard let win = wins[w], !win.closed else { return .refused(-25202) }
        if win.fullScreen { return .refused(-25200) }
        wins[w]?.frame.origin = p
        return .done
    }

    func setSize(_ w: CGWindowID, _ s: CGSize) -> WindowRestore.Write {
        guard write("size \(w) \(Int(s.width))×\(Int(s.height))") else { return .refused(-25200) }
        if busy { return .timedOut }
        guard let win = wins[w], !win.closed else { return .refused(-25202) }
        if win.fullScreen || win.fixed { return .refused(-25200) }
        if sizeTimesOut { return .timedOut }
        let took = takes(w, s)
        wins[w]?.frame.size = took
        return .done
    }

    /// As WindowSizer.restore: gone is nothing to move; never left off every display.
    func put(_ w: CGWindowID, at f: CGRect) -> Bool {
        guard let win = wins[w], !win.closed else { return true }
        guard write("put \(w) \(WindowRestore.text(f))") else { return false }
        if busy { return false }
        if win.fullScreen { return false }
        var frame = CGRect(origin: f.origin, size: win.fixed ? win.frame.size : takes(w, f.size))
        if !onSomeDisplay(frame), let main = displays[mainID] { frame.origin = WindowRestore.keep(frame, in: main.visible) }
        wins[w]?.frame = frame
        return true
    }

    func name(_ w: CGWindowID) -> String { WindowRestore.name(app: wins[w]?.app ?? "?", title: wins[w]?.title ?? "") }

    // MARK: WindowAaSystem

    func isTrusted() -> Bool { trusted }
    func isScreenLocked() -> Bool { locked }

    func handle(for windowID: CGWindowID) -> CGWindowID? {
        guard !busy, frameOf(windowID) != nil, !ambiguous.contains(windowID) else { return nil }
        return windowID
    }

    func listedWindow(_ id: CGWindowID) -> ListedWindow? {
        guard let w = wins[id], !w.closed else { return nil }
        return ListedWindow(windowID: id, pid: w.pid, ownerName: w.app, title: w.title, bounds: listedBounds?(id) ?? w.frame)
    }

    func onScreenWindows() -> [ListedWindow] { wins.keys.sorted().compactMap(listedWindow) }
    func isSizeSettable(_ w: CGWindowID) -> Bool { !busy && !(wins[w]?.fixed ?? true) }

    func identity(of w: CGWindowID) -> WindowIdentity {
        let win = wins[w]
        return WindowIdentity(pid: win?.pid ?? 0, pidStartTime: win.flatMap { processStarts[$0.pid] } ?? 0,
                              appName: win?.app ?? "?", titleHash: WindowTitleHash.hash(win?.title ?? ""))
    }

    func matchWindow(windowID: CGWindowID, pid: pid_t, frame: CGRect, titleHash: String?) -> CGWindowID? {
        guard !ambiguous.contains(windowID) else { return nil }
        let candidates = wins.filter { !$0.value.closed && $0.value.pid == pid }.sorted { $0.key < $1.key }
        let read = candidates.map { AXWindowMatch.Candidate(title: $0.value.title, frame: $0.value.frame) }
        return AXWindowMatch.pick(read, frame: frame, titleHash: titleHash).map { candidates[$0].key }
    }

    func move(_ w: CGWindowID, to f: CGRect) -> WindowRestore.Write {
        guard write("move \(w) \(WindowRestore.text(f))") else { return .refused(-25200) }
        if busy { return .timedOut }
        guard let win = wins[w], !win.closed else { return .refused(-25202) }
        if win.fullScreen { return .refused(-25200) }
        wins[w]?.frame.origin = f.origin
        if win.fixed { return .refused(-25200) }
        let took = takes(w, f.size)
        wins[w]?.frame.size = took
        return .done
    }

    func ownProcessID() -> pid_t { 1 }
    func processStartTime(pid: pid_t) -> UInt64? { processStarts[pid] }
    func bootSessionUUID() -> String? { boot }

    func displayUUID(around frame: CGRect) -> String? {
        var best: (uuid: String, area: CGFloat)?
        for (_, d) in displays.sorted(by: { $0.key < $1.key }) {
            let i = d.bounds.intersection(frame)
            guard !i.isNull, i.width > 0, i.height > 0 else { continue }
            if best.map({ i.width * i.height > $0.area }) ?? true { best = (d.uuid, i.width * i.height) }
        }
        return best?.uuid
    }

    func displayExists(uuid: String) -> Bool { displays.values.contains { $0.uuid == uuid } }
    func mainDisplayBounds() -> CGRect { displays[mainID]?.bounds ?? .zero }
    func mainVisibleArea() -> CGRect? { displays[mainID]?.visible }
    func displayBounds(_ id: CGDirectDisplayID) -> CGRect { displays[id]?.bounds ?? .zero }
    func usableArea(ofDisplay id: CGDirectDisplayID) -> CGRect? { displays[id]?.visible }
    func backingScale(around frame: CGRect) -> CGFloat { 2 }

    func cursorLocation() -> CGPoint? { cursor }
    func warpCursor(to point: CGPoint) { calls.append("warp \(Int(point.x)),\(Int(point.y))"); cursor = point }

    func armEmergencyRestore(_ w: CGWindowID, to frame: CGRect) { calls.append("arm \(w)"); emergency = (w, frame) }
    func disarmEmergencyRestore() { calls.append("disarm"); emergency = nil }

    func now() -> Double { clock }
    func sleep(seconds: Double) async {
        clock += seconds
        await Task.yield()
    }

    /// The Accessibility writes alone.
    var writes: [String] { calls.filter { !$0.hasPrefix("warp") && !$0.hasPrefix("arm") && $0 != "disarm" } }
}

@MainActor
final class FakeStageDisplay: StageDisplay {
    let displayID: CGDirectDisplayID
    let widthPoints: Int
    let heightPoints: Int
    let scale: Int
    init(displayID: CGDirectDisplayID, widthPoints: Int, heightPoints: Int, scale: Int) {
        self.displayID = displayID
        self.widthPoints = widthPoints
        self.heightPoints = heightPoints
        self.scale = scale
    }
}

@MainActor
final class FakeStageProvider: StageDisplayProviding {
    let mac: FakeMac
    var isAvailable = true
    var hostVirtualDisplayActive = false
    var failMake = false
    var made: [FakeStageDisplay] = []
    var removed: [CGDirectDisplayID] = []
    /// Where the window server dumps a window still on a removed display (nil: the main display's corner).
    var dumpFrame: CGRect?
    var dumped: [CGWindowID] = []
    private var nextID: CGDirectDisplayID = 50
    static let menuBar: CGFloat = 24

    init(mac: FakeMac) { self.mac = mac }

    func makeStageDisplay(widthPoints: Int, heightPoints: Int, scale: Int) -> (any StageDisplay)? {
        guard !failMake else { return nil }
        let id = nextID
        nextID += 1
        let x = (mac.displays.values.map(\.bounds.maxX).max() ?? 0) + 100
        let b = R(x, 0, CGFloat(widthPoints), CGFloat(heightPoints))
        mac.displays[id] = FakeMac.Display(bounds: b, visible: R(b.minX, b.minY + Self.menuBar, b.width, b.height - Self.menuBar), uuid: "STAGE-\(id)")
        let d = FakeStageDisplay(displayID: id, widthPoints: widthPoints, heightPoints: heightPoints, scale: scale)
        made.append(d)
        return d
    }

    func waitUntilOnline(_ display: any StageDisplay, timeout: Double) async -> Bool { mac.displays[display.displayID] != nil }
    func isAlive(_ display: any StageDisplay) -> Bool { mac.displays[display.displayID] != nil }

    func removeStageDisplay(_ display: any StageDisplay) {
        guard let gone = mac.displays.removeValue(forKey: display.displayID) else { return }
        removed.append(display.displayID)
        // The window server moves a window it still lists on a display that goes to the main display; the app's
        // own late commit is lost.
        for id in mac.wins.keys.sorted() {
            guard let listed = mac.listedWindow(id), listed.bounds.intersects(gone.bounds) else { continue }
            mac.wins[id]?.frame = dumpFrame ?? CGRect(origin: CGPoint(x: 0, y: 25), size: listed.bounds.size)
            dumped.append(id)
        }
        if !dumped.isEmpty { mac.listedBounds = nil }
    }
}

/// A fresh ledger file in a directory of its own.
@MainActor
func temporaryLedger(clock: @escaping () -> Date = { Date(timeIntervalSince1970: 1_800_000_000) }) -> WindowLedgerStore {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("darko-window-ledger-\(UUID().uuidString)", isDirectory: true)
    return WindowLedgerStore(url: dir.appendingPathComponent("Host", isDirectory: true).appendingPathComponent(WindowLedgerStore.fileName), now: clock)
}

/// Window 7 as the person has it.
let home = R(100, 100, 1200, 800)

/// A Mac with window 7 at `home`, shared by Glass Act; no stage.
@MainActor
func shared(store: WindowLedgerStore = temporaryLedger(), _ configure: (FakeMac) -> Void = { _ in })
    async -> (FakeMac, WindowAaResizer<FakeMac>) {
    let mac = FakeMac()
    mac.add(7, home)
    configure(mac)
    let resizer = WindowAaResizer(system: mac, store: store)
    await resizer.captureTargetChanged(windowID: 7)
    return (mac, resizer)
}

/// The same with a stage to put it on.
@MainActor
func staging(store: WindowLedgerStore = temporaryLedger(), preferStage: Bool = true,
             _ configure: (FakeMac, FakeStageProvider) -> Void = { _, _ in })
    async -> (FakeMac, FakeStageProvider, WindowAaResizer<FakeMac>) {
    let mac = FakeMac()
    mac.add(7, home)
    let provider = FakeStageProvider(mac: mac)
    configure(mac, provider)
    let resizer = WindowAaResizer(system: mac, store: store, stageProvider: provider, preferStage: preferStage)
    await resizer.captureTargetChanged(windowID: 7)
    return (mac, provider, resizer)
}

func aa(_ aa: UInt16, _ w: UInt16 = 1200, _ h: UInt16 = 750, seq: UInt16 = 1, window: CGWindowID = 7) -> DarkoWindowAaSet {
    DarkoWindowAaSet(seq: seq, windowID: window, enabled: true, aaX100: aa, paneWidth: w, paneHeight: h)
}

func off(_ window: CGWindowID = 7, seq: UInt16 = 2) -> DarkoWindowAaSet {
    DarkoWindowAaSet(seq: seq, windowID: window, enabled: false, aaX100: 100, paneWidth: 1200, paneHeight: 750)
}

extension DarkoWindowAaState {
    var staged: Bool { flags.contains(.staged) }
    var restorePending: Bool { flags.contains(.restorePending) }
}
#endif
