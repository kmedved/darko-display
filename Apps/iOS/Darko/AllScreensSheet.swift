// Adapted from Duo Desktop app/DuoDesktop/ScreenOverview.swift at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes (extras blueprint §3.3): a SwiftUI sheet over the session, reached from the Source menu's
// "All Screens…" when the Mac has two or more displays; the map is DuoDerived's `DisplayMapLayout` (every screen
// where it sits on the Mac, scaled together), each with its latest snapshot (`MultiScreenModel`), and a tap on the
// map (`DisplayMapLayout.hitTest`) shows that screen with the pointer in its middle.
import DuoDerived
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
                if let problem = multi.problem {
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
