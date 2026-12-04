// Adapted from Duo Desktop app/DuoDesktop/SessionModel.swift (lines 1158–1330: the screen overview loop and the
// trackpad's edge crossing) at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes (extras blueprint §3.3): a model of its own beside `SessionModel`, fed upstream's
// DISPLAY_LIST / DISPLAY_SELECTED and darko's OVERVIEW_STATE / OVERVIEW_THUMB; the Mac's screens as DuoDerived's
// `ScreenInfo` (the Per-Window Aa stage display left out); while All Screens is open, one display's snapshot is asked
// for every 3 s, round-robin, over darko's bulk stream (a stock Glass Act Host: its DISPLAY_LIST's own thumbnails,
// asked for every 3 s); a trackpad push past the shown screen's edge (`EdgeCrossingResolver`) switches to the screen
// there with the pointer placed at the same spot, and the deck carries on from the Host's answer (`switchEnded`),
// or stays put on a refusal or after 3 s. Fable review: behind the app lock the 3 s refresh stops (nothing is asked
// of the Mac for a map nobody can see), and starts again as the lock opens if All Screens is still open.
import CoreGraphics
import DarkoCore
import DuoDerived
import Foundation
import GlassActWire
import ImageIO
import Observation

@MainActor @Observable
final class MultiScreenModel {
    /// How long a crossing waits for the Host's answer, and how often All Screens refreshes one snapshot.
    static let answerTimeout: TimeInterval = 3
    static let overviewInterval: TimeInterval = 3

    /// The Mac's screens from its last DISPLAY_LIST, the stage display left out.
    private(set) var screens: [ScreenInfo] = []
    /// All Screens is open.
    private(set) var showsOverview = false
    /// The screen the Host shows now.
    private(set) var shownScreenID: UInt32?
    /// A screen asked for (a tap on the map or a crossing) and not answered yet.
    private(set) var choosingScreenID: UInt32?
    /// Each screen's last picture for the map.
    private(set) var snapshots: [UInt32: CGImage] = [:]
    /// A trackpad edge crossing is waiting for the Host.
    private(set) var crossing = false
    /// The screen the crossing goes to (said while it runs).
    private(set) var crossingName: String?
    /// The Host's last refusal or failure, in words (nil: nothing to say).
    private(set) var problem: String?
    /// The app lock is up: All Screens asks the Mac for nothing (`setAppLocked`).
    private(set) var appLocked = false

    /// Several of the Mac's own displays: All Screens is offered.
    var offersAllScreens: Bool { screens.count >= 2 }

    // MARK: The session's side (set by `SessionModel`)

    /// Asks the Host for a screen (0: its list), the pointer placed at a global point. False: not sent.
    @ObservationIgnored var selectDisplay: ((UInt32, (x: Int32, y: Int32)?) -> Bool)?
    /// darko's OVERVIEW_REQUEST / OVERVIEW_CANCEL (false: the Host doesn't take them).
    @ObservationIgnored var requestOverview: ((DarkoOverviewRequest) -> Bool)?
    @ObservationIgnored var cancelOverview: (() -> Void)?
    /// The Host offers darko's overview (`DarkoFeatures.overview`).
    @ObservationIgnored var supportsOverview: () -> Bool = { false }
    /// A crossing can start (a physical display shown, not the cover, input open).
    @ObservationIgnored var edgeCrossingAvailable: () -> Bool = { false }
    /// The Host now shows this screen (a successful DISPLAY_SELECTED): the session keeps it as its Source.
    @ObservationIgnored var onShown: ((UInt32) -> Void)?
    /// The crossing is over: the pointer the Host placed in the new picture, or nil (`TrackpadEngine.switchEnded`).
    @ObservationIgnored var onSwitchEnded: (((x: Int, y: Int, width: Int, height: Int)?) -> Void)?
    /// The picture slides in from the side the pointer went (`CanvasView.crossingSlide`).
    @ObservationIgnored var onCrossingSlide: ((Int, Int) -> Void)?

    /// The Per-Window Aa stage display (`WINDOW_AA_CAPS.stageDisplayID`, 0: none): never one of the screens.
    @ObservationIgnored var stageDisplayID: UInt32 = 0 {
        didSet { if stageDisplayID != oldValue { screens.removeAll { $0.id == stageDisplayID && $0.id != 0 } } }
    }

    @ObservationIgnored private var crossingDirection: (dx: Int, dy: Int) = (0, 0)
    @ObservationIgnored private var answerTimer: Task<Void, Never>?
    @ObservationIgnored private var overviewTask: Task<Void, Never>?
    @ObservationIgnored private var overviewSeq: UInt16 = 0
    @ObservationIgnored private var nextOverviewIndex = 0

    init() {}

    // MARK: The Host's screens

    /// The Host's DISPLAY_LIST. Its thumbnails (WebP or AVIF, 320×200 at most) fill the map until a darko snapshot
    /// replaces them.
    func displayListArrived(_ displays: [WireDisplay]) {
        screens = Self.screens(from: displays, stageDisplayID: stageDisplayID)
        if let shown = screens.first(where: \.isShown) { shownScreenID = shown.id }
        for d in displays where snapshots[d.displayID] == nil || !supportsOverview() {
            if let image = Self.thumbnail(d) { snapshots[d.displayID] = image }
        }
        let ids = Set(screens.map(\.id))
        snapshots = snapshots.filter { ids.contains($0.key) }
    }

    /// The list as DuoDerived's screens: global points, the stage display left out.
    static func screens(from displays: [WireDisplay], stageDisplayID: UInt32) -> [ScreenInfo] {
        displays.filter { stageDisplayID == 0 || $0.displayID != stageDisplayID }.map { d in
            ScreenInfo(id: d.displayID, name: d.name,
                       frame: CGRect(x: CGFloat(d.x), y: CGFloat(d.y), width: CGFloat(d.width),
                                     height: CGFloat(d.height)),
                       isMain: d.isMain, isShown: d.isShown, pixelsPerPoint100: d.pixelsPerPoint100)
        }
    }

    /// A DISPLAY_LIST thumbnail (WebP-lossy 1, AVIF 2): ImageIO decodes both.
    static func thumbnail(_ d: WireDisplay) -> CGImage? {
        guard d.thumbFormat == 1 || d.thumbFormat == 2, !d.thumb.isEmpty else { return nil }
        return decode(Data(d.thumb))
    }

    static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// The Host's answer to a screen choice (DISPLAY_SELECTED).
    func displaySelected(_ answer: WireDisplaySelection) {
        let wasCrossing = crossing
        choosingScreenID = nil
        answerTimer?.cancel()
        answerTimer = nil
        guard answer.status == .ok else {
            problem = Self.refusal(answer.status)
            if wasCrossing { endCrossing(at: nil) }
            return
        }
        problem = nil
        shownScreenID = answer.displayID
        for i in screens.indices { screens[i].isShown = screens[i].id == answer.displayID }
        onShown?(answer.displayID)
        guard wasCrossing else { return }
        var point: (x: Int, y: Int, width: Int, height: Int)?
        let width = Int(answer.pictureWidth), height = Int(answer.pictureHeight)
        if answer.pointerPlaced, width > 0, height > 0 {
            let placed = ScreenInfo(id: answer.displayID, name: crossingName ?? "",
                                    frame: CGRect(x: CGFloat(answer.x), y: CGFloat(answer.y),
                                                  width: CGFloat(answer.width), height: CGFloat(answer.height)),
                                    isMain: false)
            let p = EdgeCrossingResolver.pixel(answer.pointerX, answer.pointerY, on: placed, width: width,
                                               height: height)
            point = (p.0, p.1, width, height)
        }
        onCrossingSlide?(crossingDirection.dx, crossingDirection.dy)
        endCrossing(at: point)
    }

    static func refusal(_ status: WireDisplaySelection.Status) -> String? {
        switch status {
        case .ok: nil
        case .notOffered: "The Mac doesn’t offer that screen now."
        case .notNow: "The Mac can’t switch screens right now."
        case .failed: "The Mac couldn’t switch screens."
        case .connectionLost: nil
        }
    }

    // MARK: Edge crossing

    /// The trackpad pushed the pointer to canvas (`x`, `y`) of a `width` × `height` picture, outside it: true when a
    /// switch to the screen on that side starts (`TrackpadEngine.onPushPastEdge`).
    func pushPastEdge(x: Double, y: Double, width: Int, height: Int) -> Bool {
        guard !crossing, choosingScreenID == nil, edgeCrossingAvailable(),
              let shownID = shownScreenID, let shown = screens.first(where: { $0.id == shownID }),
              let target = EdgeCrossingResolver.target(from: shown, in: screens, px: x, py: y, width: width,
                                                       height: height) else { return false }
        guard selectDisplay?(target.screen.id, (target.x, target.y)) == true else { return false }
        crossing = true
        crossingName = target.screen.name
        choosingScreenID = target.screen.id
        crossingDirection = EdgeCrossingResolver.direction(px: x, py: y, width: width, height: height)
        startAnswerTimer()
        return true
    }

    private func endCrossing(at point: (x: Int, y: Int, width: Int, height: Int)?) {
        crossing = false
        crossingName = nil
        onSwitchEnded?(point)
    }

    /// No answer in time: the deck keeps its pointer.
    private func startAnswerTimer() {
        answerTimer?.cancel()
        answerTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.answerTimeout))
            guard !Task.isCancelled, let self else { return }
            self.answerTimer = nil
            self.choosingScreenID = nil
            if self.crossing { self.endCrossing(at: nil) }
        }
    }

    // MARK: All Screens

    /// A tap on the map: that screen, with the pointer in its middle. The session first moves its Source to it
    /// (`SessionModel.pickMonitor`).
    func choose(_ id: UInt32) -> Bool {
        guard let screen = screens.first(where: { $0.id == id }) else { return false }
        guard selectDisplay?(id, screen.middle) == true else { return false }
        choosingScreenID = id
        startAnswerTimer()
        return true
    }

    /// All Screens opened: the list now (it also works under Fit to Screen), then one snapshot every 3 s (once the
    /// app lock opens, if it is up).
    func openOverview() {
        guard !showsOverview else { return }
        showsOverview = true
        if !appLocked { startRefreshing() }
    }

    func closeOverview() {
        guard showsOverview else { return }
        showsOverview = false
        stopRefreshing()
    }

    /// The app lock locked (or opened): All Screens' refresh stops behind it (the Mac's outstanding snapshot is
    /// cancelled) and starts again as it opens, while All Screens is still open.
    func setAppLocked(_ on: Bool) {
        guard on != appLocked else { return }
        appLocked = on
        guard showsOverview else { return }
        if on { stopRefreshing() } else { startRefreshing() }
    }

    /// The overview's 3 s refresh is running (tests).
    var refreshing: Bool { overviewTask != nil }

    private func startRefreshing() {
        _ = selectDisplay?(0, nil)
        nextOverviewIndex = 0
        overviewTask?.cancel()
        overviewTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.overviewTick()
                try? await Task.sleep(for: .seconds(Self.overviewInterval))
            }
        }
    }

    private func stopRefreshing() {
        let wasRefreshing = overviewTask != nil
        overviewTask?.cancel()
        overviewTask = nil
        if wasRefreshing, supportsOverview() { cancelOverview?() }
    }

    /// One round: the next screen's snapshot from a darko Host; a stock Host's list (with its thumbnails).
    private func overviewTick() {
        guard showsOverview, !appLocked else { return }
        guard supportsOverview(), !screens.isEmpty else {
            _ = selectDisplay?(0, nil)
            return
        }
        let screen = screens[nextOverviewIndex % screens.count]
        nextOverviewIndex = (nextOverviewIndex + 1) % max(1, screens.count)
        overviewSeq &+= 1
        if overviewSeq == DarkoOverviewCancel.all { overviewSeq = 1 }
        if requestOverview?(DarkoOverviewRequest(seq: overviewSeq, displayID: screen.id)) != true {
            _ = selectDisplay?(0, nil)
        }
    }

    func overviewStateArrived(_ state: DarkoOverviewState) {
        switch state.status {
        case .sending: problem = nil
        case .locked: problem = "The Mac is locked."
        case .noScreenRecording: problem = "The Mac’s host app needs Screen Recording to show its screens."
        case .notOffered, .busy, .failed, .tooLarge: break
        }
    }

    func overviewThumbArrived(_ thumb: OverviewThumbAssembler.Thumbnail) {
        guard screens.contains(where: { $0.id == thumb.displayID }), let image = Self.decode(thumb.image) else { return }
        snapshots[thumb.displayID] = image
    }

    /// The session ended (or a new dial started): nothing is shown or waited for.
    func sessionEnded() {
        closeOverview()
        answerTimer?.cancel()
        answerTimer = nil
        if crossing { endCrossing(at: nil) }
        screens = []
        snapshots = [:]
        shownScreenID = nil
        choosingScreenID = nil
        problem = nil
        stageDisplayID = 0
    }

    #if DEBUG
    /// `--darko-fake-displays N`: N screens side by side, the first shown, each answer immediate.
    func fake(displays count: Int) {
        let n = max(1, min(count, 6))
        screens = (0..<n).map { i in
            ScreenInfo(id: UInt32(i + 1), name: i == 0 ? "Built-in Display" : "Display \(i + 1)",
                       frame: CGRect(x: CGFloat(i) * 1920, y: 0, width: 1920, height: 1080), isMain: i == 0,
                       isShown: i == 0, pixelsPerPoint100: 200)
        }
        shownScreenID = 1
        selectDisplay = { [weak self] id, _ in
            guard let self, id != 0 else { return true }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.displaySelected(WireDisplaySelection(requestedID: id, status: .ok, displayID: id))
                }
            }
            return true
        }
    }
    #endif
}
