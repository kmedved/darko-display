// Adapted from Duo Desktop app/DuoDesktop/ScreenOverview.swift at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes: a SwiftUI sheet over the session, the map DuoDerived's `DisplayMapLayout` with each screen's
// latest snapshot (`MultiScreenModel`).
import DarkoCore
import DarkoViewerEngine
import DuoDerived
import GlassActWire
import SwiftUI

struct AllScreensSheet: View {
    let model: SessionModel

    private static let labelHeight: CGFloat = 22

    var body: some View {
        let multi = model.multiScreen
        NavigationStack {
            GeometryReader { geo in
                let placed = DisplayMapLayout.place(multi.screens, in: geo.size, margin: 20,
                                                    labelHeight: Self.labelHeight)
                ZStack(alignment: .topLeading) {
                    Color.clear
                    ForEach(multi.screens) { screen in
                        if let rect = placed[screen.id] {
                            ScreenTile(screen: screen, image: multi.snapshots[screen.id],
                                       shown: screen.id == multi.shownScreenID,
                                       choosing: screen.id == multi.choosingScreenID,
                                       labelHeight: Self.labelHeight)
                                .frame(width: rect.width, height: rect.height + Self.labelHeight)
                                .position(x: rect.midX, y: rect.midY + Self.labelHeight / 2)
                                .accessibilityAction { model.showScreen(screen.id) }
                        }
                    }
                }
                .contentShape(Rectangle())
                .gesture(SpatialTapGesture().onEnded { tap in
                    if let id = DisplayMapLayout.hitTest(tap.location, in: placed) { model.showScreen(id) }
                })
            }
            .overlay(alignment: .bottom) {
                if let problem = multi.problem?.text {
                    Text(problem)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(12)
                        .glassEffect(.regular, in: .capsule)
                        .padding(.bottom, 16)
                }
            }
            .navigationTitle("All Screens")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { multi.closeOverview() }
                        .accessibilityIdentifier("darko.allScreens.done")
                }
            }
        }
        .accessibilityIdentifier("darko.allScreens")
    }
}

/// One screen on the map: its snapshot (or a plain panel until one comes), the shown one outlined, its name below.
private struct ScreenTile: View {
    let screen: ScreenInfo
    let image: CGImage?
    let shown: Bool
    let choosing: Bool
    let labelHeight: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                RoundedRectangle(cornerRadius: 6).fill(.quaternary)
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .clipShape(.rect(cornerRadius: 6))
                } else {
                    Image(systemName: "display").font(.title2).foregroundStyle(.secondary)
                }
                if choosing { ProgressView() }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(shown ? Color.accentColor : Color.secondary.opacity(0.4), lineWidth: shown ? 3 : 1)
            }
            Text(screen.name)
                .font(.caption)
                .lineLimit(1)
                .frame(height: labelHeight)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(screen.name)
        .accessibilityValue(shown ? "Shown" : choosing ? "Switching" : "")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("darko.screen.\(screen.id)")
    }
}

extension MultiScreenModel.Problem {
    /// Nil: nothing to say.
    var text: String? {
        switch self {
        case .notShown(.notOffered): "The Mac doesn’t offer that screen now."
        case .notShown(.notNow): "The Mac can’t switch screens right now."
        case .notShown(.failed): "The Mac couldn’t switch screens."
        case .noSnapshots(.locked): "The Mac is locked."
        case .noSnapshots(.noScreenRecording): "The Mac’s host app needs Screen Recording to show its screens."
        case .notShown, .noSnapshots: nil
        }
    }
}

#if DEBUG
extension MultiScreenModel {
    /// `--darko-fake-displays N`: N screens side by side, the first shown, each answer immediate.
    func fake(displays count: Int) {
        displayListArrived((0..<max(1, min(count, 6))).map { i in
            WireDisplay(displayID: UInt32(i + 1), name: i == 0 ? "Built-in Display" : "Display \(i + 1)",
                        x: Int32(i) * 1920, y: 0, width: 1920, height: 1080, pixelsPerPoint100: 200, isMain: i == 0,
                        isShown: i == 0)
        })
        selectDisplay = { [weak self] id, _ in
            guard id != 0 else { return true }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.displaySelected(WireDisplaySelection(requestedID: id, status: .ok, displayID: id))
                }
            }
            return true
        }
    }
}
#endif
