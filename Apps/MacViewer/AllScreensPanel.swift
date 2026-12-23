// Darko Viewer: All Screens. A panel maps the Mac's displays as they are arranged (`DisplayMapLayout`), each with a
// live snapshot (`MultiScreenModel`); a click shares that display, with the pointer in its middle. View › Next Screen /
// Previous Screen step to the neighbouring display (`EdgeCrossingResolver.neighbor`).

import AppKit
import DarkoCore
import DarkoViewerEngine
import DuoDerived
import GlassActSession
import SwiftUI

@MainActor
final class AllScreensPanel: NSObject, NSWindowDelegate {
    let model = MultiScreenModel()
    private weak var viewer: ViewerController?
    private var panel: NSPanel?

    init(darko: DarkoViewerSession) {
        super.init()
        model.selectDisplay = { [weak self] id, point in
            guard let viewer = self?.viewer else { return false }
            viewer.selectDisplay(id, pointerAt: point)
            return true
        }
        model.requestOverview = { [weak darko] request in darko?.requestOverview(request) ?? false }
        model.cancelOverview = { [weak darko] in _ = darko?.cancelOverview() }
        model.supportsOverview = { [weak darko] in darko?.activeFeatures.contains(.overview) ?? false }
    }

    // MARK: Session

    func attach(_ viewer: ViewerController) {
        model.sessionEnded()
        self.viewer = viewer
        viewer.onDisplayList = { [model] displays in model.displayListArrived(displays) }
        viewer.onDisplaySelected = { [model] answer in model.displaySelected(answer) }
    }

    func sessionEnded() {
        viewer = nil
        model.sessionEnded()
        panel?.orderOut(nil)
    }

    /// Picking a display can work now, and there is more than one.
    var canPick: Bool { viewer?.displayPicker.isVisible == true && model.offersAllScreens }

    // MARK: Open and close

    func open() {
        guard viewer != nil else { return }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        panel.makeKeyAndOrderFront(nil)
        model.openOverview()
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 360),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow, .fullSizeContentView],
                            backing: .buffered, defer: false)
        panel.title = "All Screens"
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.contentMinSize = NSSize(width: 360, height: 240)
        panel.contentView = NSHostingView(rootView: AllScreensView(model: model) { [weak self] in self?.pick($0) })
        panel.delegate = self
        panel.center()
        panel.setFrameAutosaveName("DarkoAllScreens")
        return panel
    }

    func windowWillClose(_ notification: Notification) {
        model.closeOverview()
    }

    // MARK: Picking

    private func pick(_ screen: ScreenInfo) {
        guard screen.id != model.shownScreenID else { return }
        _ = model.choose(screen.id)
    }

    /// Next Screen (`forward`): to the right, else below. Previous Screen: to the left, else above.
    func neighbor(forward: Bool) -> ScreenInfo? {
        guard let shown = model.screens.first(where: { $0.id == model.shownScreenID }) else { return nil }
        let directions: [EdgeCrossingResolver.Direction] = forward ? [.right, .down] : [.left, .up]
        for direction in directions {
            if let next = EdgeCrossingResolver.neighbor(of: shown, in: model.screens, direction: direction) {
                return next
            }
        }
        return nil
    }

    func step(forward: Bool) {
        guard canPick, let next = neighbor(forward: forward) else { return NSSound.beep() }
        pick(next)
    }
}

extension MultiScreenModel.Problem {
    /// Why snapshots aren't coming (nil: nothing to say).
    var notice: String? {
        switch self {
        case .noSnapshots(.locked): "The Mac is locked. Snapshots resume once it’s unlocked."
        case .noSnapshots(.noScreenRecording): "Darko Host needs Screen Recording on the Mac for live snapshots."
        case .noSnapshots(.notOffered): "This Mac doesn’t send live snapshots."
        case .noSnapshots(.failed): "A snapshot couldn’t be taken."
        case .noSnapshots, .notShown: nil
        }
    }
}

// MARK: - The map

struct AllScreensView: View {
    let model: MultiScreenModel
    let onPick: (ScreenInfo) -> Void

    var body: some View {
        VStack(spacing: 8) {
            GeometryReader { geometry in
                let placed = DisplayMapLayout.place(model.screens, in: geometry.size, labelHeight: 0)
                ZStack(alignment: .topLeading) {
                    Color.clear
                    ForEach(model.screens) { screen in
                        if let rect = placed[screen.id] {
                            ScreenTile(screen: screen, image: model.snapshots[screen.id],
                                       shown: screen.id == model.shownScreenID,
                                       pending: screen.id == model.choosingScreenID) { onPick(screen) }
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
            if let notice = model.problem?.notice {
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
    let image: CGImage?
    let shown: Bool
    let pending: Bool
    let onPick: () -> Void
    @State private var hovering = false

    var body: some View {
        ZStack {
            Rectangle().fill(Color.black.opacity(0.85))
            if let image {
                Image(decorative: image, scale: 1)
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
