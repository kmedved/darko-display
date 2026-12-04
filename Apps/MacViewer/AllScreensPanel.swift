// Darko Viewer: All Screens (extras blueprint §3.2). A panel maps the Mac's displays as they are arranged
// (`DisplayMapLayout`), each with a live snapshot (`OVERVIEW_REQUEST`, every display at first, then one display every
// 3 s in turn while the panel is open), and `DISPLAY_LIST`'s own thumbnails until a snapshot arrives. A click shares
// that display, with the pointer in its middle. View › Next Screen / Previous Screen step to the neighbouring display
// (`EdgeCrossingResolver.neighbor`). The display per-window Aa stages a window on (`WINDOW_AA_CAPS.stageDisplayID`)
// is never listed.

import AppKit
import CoreGraphics
import DarkoCore
import DarkoViewerEngine
import DuoDerived
import Foundation
import GlassActSession
import GlassActWire
import ImageIO
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// What the map shows.
@MainActor
@Observable
final class AllScreensModel {
    var screens: [ScreenInfo] = []
    var shownID: UInt32 = 0
    var pendingID: UInt32?
    var thumbnails: [UInt32: NSImage] = [:]
    /// Why snapshots aren't coming (nil: nothing to say).
    var notice: String?
    @ObservationIgnored var onPick: ((ScreenInfo) -> Void)?
}

// MARK: - The panel

@MainActor
final class AllScreensPanel: NSObject, NSWindowDelegate {
    /// One display's snapshot is asked for this often, in turn, while the panel is open.
    static let refreshInterval: Duration = .seconds(3)

    let model = AllScreensModel()
    private weak var darko: DarkoViewerSession?
    private weak var viewer: ViewerController?
    private var panel: NSPanel?
    private var refreshTask: Task<Void, Never>?
    private var nextSeq: UInt16 = 0
    private var turn = 0
    /// Displays with a live snapshot (the list's thumbnail no longer replaces it).
    private var liveSnapshots: Set<UInt32> = []
    /// The list thumbnail each display's image was decoded from (its bytes' hash).
    private var listThumbHashes: [UInt32: Int] = [:]

    init(darko: DarkoViewerSession) {
        self.darko = darko
        super.init()
        model.onPick = { [weak self] screen in self?.pick(screen) }
    }

    // MARK: Session

    func attach(_ viewer: ViewerController) {
        self.viewer = viewer
        liveSnapshots = []
        listThumbHashes = [:]
        model.thumbnails = [:]
        model.notice = nil
        displaysChanged()
    }

    func sessionEnded() {
        stopRefreshing(cancelOnHost: false)
        panel?.orderOut(nil)
        viewer = nil
        model.screens = []
        model.thumbnails = [:]
        model.shownID = 0
        model.pendingID = nil
        liveSnapshots = []
        listThumbHashes = [:]
    }

    /// The Mac's displays, without the per-window Aa stage display.
    var screens: [ScreenInfo] {
        guard let viewer else { return [] }
        let picker = viewer.displayPicker
        let stage = darko?.windowAaCaps?.stageDisplayID ?? 0
        return picker.displays
            .filter { stage == 0 || $0.displayID != stage }
            .map { Self.screenInfo($0, shownID: picker.shownID) }
    }

    /// Picking a display can work now, and there is more than one.
    var canPick: Bool {
        guard let viewer, viewer.displayPicker.isVisible else { return false }
        return screens.count >= 2
    }

    var isOpen: Bool { panel?.isVisible == true }

    /// The display list, the shown display or the stage display changed.
    func displaysChanged() {
        guard let viewer else { return }
        let picker = viewer.displayPicker
        let screens = self.screens
        model.screens = screens
        model.shownID = picker.shownID
        model.pendingID = picker.pendingID
        let ids = Set(screens.map(\.id))
        for display in picker.displays where ids.contains(display.displayID) && !liveSnapshots.contains(display.displayID) {
            let hash = display.thumb.hashValue
            guard listThumbHashes[display.displayID] != hash else { continue }
            listThumbHashes[display.displayID] = hash
            if let image = Self.listThumbnail(display) { model.thumbnails[display.displayID] = image }
        }
        model.thumbnails = model.thumbnails.filter { ids.contains($0.key) }
        liveSnapshots.formIntersection(ids)
        listThumbHashes = listThumbHashes.filter { ids.contains($0.key) }
    }

    // MARK: Snapshots

    func thumbnailArrived(_ thumbnail: OverviewThumbAssembler.Thumbnail) {
        guard viewer != nil, model.screens.contains(where: { $0.id == thumbnail.displayID }),
              let image = Self.snapshot(thumbnail) else { return }
        model.thumbnails[thumbnail.displayID] = image
        liveSnapshots.insert(thumbnail.displayID)
        model.notice = nil
    }

    func overviewStateArrived(_ state: DarkoOverviewState) {
        switch state.status {
        case .sending, .busy, .tooLarge:
            return
        case .locked:
            model.notice = "The Mac is locked. Snapshots resume once it’s unlocked."
        case .noScreenRecording:
            model.notice = "Darko Host needs Screen Recording on the Mac for live snapshots."
        case .notOffered:
            model.notice = "This Mac doesn’t send live snapshots."
        case .failed:
            model.notice = "A snapshot couldn’t be taken."
        }
    }

    // MARK: Open and close

    func open() {
        guard viewer != nil else { return }
        displaysChanged()
        let panel = self.panel ?? makePanel()
        self.panel = panel
        panel.makeKeyAndOrderFront(nil)
        startRefreshing()
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 360),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow, .fullSizeContentView],
                            backing: .buffered, defer: false)
        panel.title = "All Screens"
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.contentMinSize = NSSize(width: 360, height: 240)
        panel.contentView = NSHostingView(rootView: AllScreensView(model: model))
        panel.delegate = self
        panel.center()
        panel.setFrameAutosaveName("DarkoAllScreens")
        return panel
    }

    func windowWillClose(_ notification: Notification) {
        stopRefreshing(cancelOnHost: true)
    }

    /// Every display at once, then one display at a time, in turn.
    private func startRefreshing() {
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            var all = true
            while !Task.isCancelled {
                guard self?.requestSnapshot(all: all) == true else { return }
                all = false
                try? await Task.sleep(for: AllScreensPanel.refreshInterval)
            }
        }
    }

    private func stopRefreshing(cancelOnHost: Bool) {
        refreshTask?.cancel()
        refreshTask = nil
        if cancelOnHost { _ = darko?.cancelOverview() }
    }

    /// False once there is no session to ask.
    private func requestSnapshot(all: Bool) -> Bool {
        guard let darko, let viewer else { return false }
        let screens = model.screens
        guard !screens.isEmpty else { return true }
        let displayID: UInt32
        if all {
            displayID = DarkoOverviewRequest.allDisplays
        } else {
            turn = (turn + 1) % screens.count
            displayID = screens[turn].id
        }
        nextSeq = nextSeq == .max ? 1 : nextSeq + 1
        if !darko.requestOverview(DarkoOverviewRequest(seq: nextSeq, displayID: displayID)) {
            // A Host without snapshots: its display list (with its own thumbnails) again.
            viewer.selectDisplay(0)
        }
        return true
    }

    // MARK: Picking

    func pick(_ screen: ScreenInfo) {
        guard let viewer, screen.id != viewer.displayPicker.shownID else { return }
        viewer.selectDisplay(screen.id, pointerAt: screen.middle)
        displaysChanged()
    }

    /// Next Screen (`forward`): to the right, else below. Previous Screen: to the left, else above.
    func neighbor(forward: Bool) -> ScreenInfo? {
        guard let viewer else { return nil }
        let screens = self.screens
        guard let shown = screens.first(where: { $0.id == viewer.displayPicker.shownID }) else { return nil }
        let directions: [EdgeCrossingResolver.Direction] = forward ? [.right, .down] : [.left, .up]
        for direction in directions {
            if let next = EdgeCrossingResolver.neighbor(of: shown, in: screens, direction: direction) { return next }
        }
        return nil
    }

    func step(forward: Bool) {
        guard canPick, let next = neighbor(forward: forward) else { return NSSound.beep() }
        pick(next)
    }

    // MARK: Pure

    static func screenInfo(_ display: WireDisplay, shownID: UInt32) -> ScreenInfo {
        ScreenInfo(id: display.displayID, name: display.name,
                   frame: CGRect(x: CGFloat(display.x), y: CGFloat(display.y), width: CGFloat(display.width),
                                 height: CGFloat(display.height)),
                   isMain: display.isMain, isShown: display.displayID == shownID,
                   pixelsPerPoint100: display.pixelsPerPoint100)
    }

    /// `DISPLAY_LIST`'s thumbnail, through the decoder for the format it claims only (WebP or AVIF), as the Viewer's
    /// window picker reads its thumbnails.
    static func listThumbnail(_ display: WireDisplay) -> NSImage? {
        let expected: UTType
        switch display.thumbFormat {
        case WindowThumbFormat.webpLossy: expected = .webP
        case WindowThumbFormat.avif: expected = UTType("public.avif") ?? .heif
        default: return nil
        }
        return decode(Data(display.thumb), as: expected, maxSide: 1024)
    }

    /// An `OVERVIEW_THUMB` snapshot: JPEG or HEIC, as `OVERVIEW_STATE` said.
    static func snapshot(_ thumbnail: OverviewThumbAssembler.Thumbnail) -> NSImage? {
        let expected: UTType
        switch thumbnail.format {
        case .jpeg: expected = .jpeg
        case .heic: expected = .heic
        }
        return decode(thumbnail.image, as: expected, maxSide: 2048)
    }

    /// Host bytes go only through the decoder for `expected`, and only at thumbnail size.
    private static func decode(_ data: Data, as expected: UTType, maxSide: Int) -> NSImage? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData,
                                                       [kCGImageSourceTypeIdentifierHint: expected.identifier] as CFDictionary),
              let type = CGImageSourceGetType(source) as String?, type == expected.identifier,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              (1 ... maxSide).contains(width), (1 ... maxSide).contains(height),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: width, height: height))
    }
}

// MARK: - The map

struct AllScreensView: View {
    let model: AllScreensModel

    var body: some View {
        VStack(spacing: 8) {
            GeometryReader { geometry in
                let placed = DisplayMapLayout.place(model.screens, in: geometry.size, labelHeight: 0)
                ZStack(alignment: .topLeading) {
                    Color.clear
                    ForEach(model.screens) { screen in
                        if let rect = placed[screen.id] {
                            ScreenTile(screen: screen, image: model.thumbnails[screen.id],
                                       shown: screen.id == model.shownID, pending: screen.id == model.pendingID) {
                                model.onPick?(screen)
                            }
                            .frame(width: rect.width, height: rect.height)
                            .position(x: rect.midX, y: rect.midY)
                        }
                    }
                }
            }
            if model.screens.isEmpty {
                Text("The Mac hasn’t listed its displays yet.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let notice = model.notice {
                Label(notice, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(.top, 28)
        .padding([.horizontal, .bottom], 12)
        .frame(minWidth: 360, minHeight: 240)
    }
}

private struct ScreenTile: View {
    let screen: ScreenInfo
    let image: NSImage?
    let shown: Bool
    let pending: Bool
    let onPick: () -> Void
    @State private var hovering = false

    var body: some View {
        ZStack {
            Rectangle().fill(Color.black.opacity(0.85))
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "display")
                    .font(.title2)
                    .foregroundStyle(.secondary)
            }
            if pending {
                ProgressView().controlSize(.small)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay(alignment: .bottom) {
            Text(shown ? "\(screen.name) · Shown" : screen.name)
                .font(.caption2.weight(.medium))
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.regularMaterial, in: Capsule())
                .padding(4)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 4)
                .strokeBorder(shown ? Color.accentColor : Color.primary.opacity(hovering ? 0.6 : 0.2),
                              lineWidth: shown ? 3 : 1)
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: onPick)
        .help(shown ? "\(screen.name) is shown" : "Show \(screen.name)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(screen.name + (screen.isMain ? ", main display" : ""))
        .accessibilityValue(shown ? "Shown" : "")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: "Show", onPick)
    }
}
