// Adapted from Duo Desktop app/DuoDesktop/OuterScreen.swift at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes: only `OuterSessionView`'s chrome, `OuterStrip` and `OuterGlassButton` (plus a keyboard
// guide reader like the one it uses), backed by `DuoDerived.CoverWindow` / `CoverStripLayout` /
// `CoverStripMetrics` / `CoverMode` (Packages/DarkoKit). The picture is the caller's view (the session's canvas with
// `PresentationMode.coverDialog`), and what Duo's view computed in place (the display, the touchable area, the
// keyboard's top, the strip's side) is handed to it and to `geometryChanged` as a `CoverGeometry`, so the session's
// presentation model does the `CoverWindow` dialog-spot math (G17-safe) and never this view. Mode and keyboard are the
// caller's bindings; "Macs" is "Hosts"; identifiers `darko.coverStrip`, `darko.cover.*`. Duo's held-picture overlay,
// unlock banner, Mac list sheet and hidden typing field stay with the session (they need GlassActSession).
import DuoDerived
import SwiftUI
import UIKit

/// What the cover-screen chrome measured, in display points, for the session's cover presentation
/// (`CoverWindow.dialogSpot(…, display:, touchable:)`, `verticalClamp(…, keyboardTop:)`, `passwordSpot`).
struct CoverGeometry: Equatable, Sendable {
    /// The whole cover display (466 × 678 pt upright on iPhone Duo): the safe area plus its insets.
    var display: CGSize
    /// The safe area, in display points: what can be touched clear of the status indicators and the strip.
    var touchable: CGRect
    /// The keyboard's top while it is up and the user wants typing; nil while it is down.
    var keyboardTop: CGFloat?
    /// The strip's side: the right upright, the left sideways (whichever side has the larger inset).
    var stripOnRight: Bool
    /// The screen's scale (device pixels per point), for whole-pixel picture frames.
    var screenScale: CGFloat

    static let zero = CoverGeometry(display: .zero, touchable: .zero, keyboardTop: nil, stripOnRight: true,
                                    screenScale: 1)
}

/// iPhone Duo folded: the Mac's picture fills the whole cover display, one Mac point per phone point (the caller
/// draws it); the strip under the time and Wi-Fi holds the view's two choices (Vertical, Free), the keyboard and the
/// host list. The session is kept and the geometry frozen meanwhile (UI blueprint §8): this view never asks the Mac for
/// a new size.
struct CoverSessionView<Picture: View>: View {
    @Binding var mode: CoverMode
    /// The iPhone's keyboard is wanted (the caller makes its text field first responder accordingly).
    @Binding var typing: Bool
    /// Back to the dialog spot: on appearing, on each return to the app, and on choosing Vertical (even when already
    /// chosen, which is Free's way back there).
    let onHome: () -> Void
    let showHosts: () -> Void
    /// Called with the measured geometry at first and whenever it changes.
    let geometryChanged: (CoverGeometry) -> Void
    let picture: (CoverGeometry) -> Picture

    /// The keyboard's top in display points (`KeyboardTopReader`), nil while it is down.
    @State private var keyboardTop: CGFloat?
    /// The strip's free run (`CoverStripLayout.run` from Apple's occlusion regions): the 190 pt floor and no bottom
    /// region until the first read.
    @State private var stripRun = CoverStripLayout.Run()
    /// A run read while a finger is on the strip: applied when it lifts, so the controls never move under a touch.
    @State private var pendingStripRun: CoverStripLayout.Run?
    /// Apple's active occlusion regions in display points; none before iOS 27.1.
    @State private var occlusion: [CGRect] = []
    @GestureState private var stripTouched = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale

    init(mode: Binding<CoverMode>, typing: Binding<Bool>, onHome: @escaping () -> Void = {},
         showHosts: @escaping () -> Void, geometryChanged: @escaping (CoverGeometry) -> Void = { _ in },
         @ViewBuilder picture: @escaping (CoverGeometry) -> Picture) {
        _mode = mode
        _typing = typing
        self.onHome = onHome
        self.showHosts = showHosts
        self.geometryChanged = geometryChanged
        self.picture = picture
    }

    /// The active occlusion regions in the reader's own points (the whole display); none before iOS 27.1.
    static func occlusionFrames(_ proxy: GeometryProxy) -> [CGRect] {
        guard #available(iOS 27.1, *) else { return [] }
        return proxy.reservedRegions(kind: .occlusion).filter(\.isActive).map(\.frame)
    }

    /// The geometry from a safe-area reader's size and insets.
    static func geometry(size: CGSize, insets: EdgeInsets, keyboardTop: CGFloat?, typing: Bool,
                         screenScale: CGFloat) -> CoverGeometry {
        CoverGeometry(display: CGSize(width: size.width + insets.leading + insets.trailing,
                                      height: size.height + insets.top + insets.bottom),
                      touchable: CGRect(x: insets.leading, y: insets.top, width: size.width, height: size.height),
                      keyboardTop: typing ? keyboardTop : nil,
                      stripOnRight: insets.trailing >= insets.leading,
                      screenScale: max(1, screenScale))
    }

    var body: some View {
        GeometryReader { proxy in
            let insets = proxy.safeAreaInsets
            let g = Self.geometry(size: proxy.size, insets: insets, keyboardTop: keyboardTop, typing: typing,
                                  screenScale: displayScale)
            picture(g)
                .background(Color.black)
                // The picture spans the whole display, edge to edge, the strip and the bottom inset included.
                .padding(.top, -insets.top)
                .padding(.bottom, -insets.bottom)
                .padding(.leading, -insets.leading)
                .padding(.trailing, -insets.trailing)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .overlay(alignment: .topLeading) {
                    let place = CoverStripLayout.place(display: g.display, stripOnRight: g.stripOnRight,
                                                       keyboardTop: g.keyboardTop, systemEnd: stripRun.systemEnd,
                                                       bottomRegionTop: stripRun.bottomRegionTop)
                    CoverStrip(mode: mode, typing: typing, arrangement: place.arrangement, choose: choose,
                               toggleKeyboard: { typing.toggle() },
                               showHosts: {
                                   typing = false
                                   showHosts()
                               })
                        .fixedSize()
                        // Watches for a finger on the controls without taking it: the buttons still get every tap.
                        .simultaneousGesture(DragGesture(minimumDistance: 0).updating($stripTouched) { _, s, _ in
                            s = true
                        })
                        // `CoverStripLayout.place` is in display points; the overlay's origin is the safe area's.
                        .offset(x: place.frame.minX - insets.leading, y: place.frame.minY - insets.top)
                }
                .onChange(of: CoverStripLayout.run(regions: occlusion, display: g.display,
                                                   stripOnRight: g.stripOnRight), initial: true) { _, new in
                    takeStripRun(new)
                }
                .onChange(of: g, initial: true) { _, new in geometryChanged(new) }
        }
        .ignoresSafeArea(.keyboard)
        // Where the system area ends: Apple's occlusion regions (iOS 27.1), read over the whole display (a reader that
        // stops at the safe area does not overlap the strip and gets none). The read redraws when a region changes
        // (a Live Activity starting or ending), so nothing polls.
        .background {
            GeometryReader { full in
                let frames = Self.occlusionFrames(full)
                Color.clear.onChange(of: frames, initial: true) { _, new in occlusion = new }
            }
            .ignoresSafeArea()
        }
        .background {
            KeyboardTopReader { keyboardTop = $0 }
                .ignoresSafeArea()
                .accessibilityHidden(true)
        }
        .onChange(of: stripTouched) { _, touched in
            if !touched, let run = pendingStripRun {
                pendingStripRun = nil
                stripRun = run
            }
        }
        .onChange(of: scenePhase) { _, new in
            if new == .active { goHome() }
        }
        .onAppear { goHome() }
    }

    private func choose(_ m: CoverMode) {
        // Choosing Vertical (even when already chosen) returns to the dialog spot; Free keeps the picture in place.
        mode = m
        if m == .vertical { onHome() }
    }

    private func goHome() {
        mode = .vertical
        onHome()
    }

    private func takeStripRun(_ run: CoverStripLayout.Run) {
        if stripTouched {
            pendingStripRun = run
        } else if run != stripRun {
            stripRun = run
            pendingStripRun = nil
        }
    }
}

/// The cover screen's controls under the time and Wi-Fi: two glass groups, each the system capsule's width on its
/// centre line, 16 pt apart: the view (Vertical, Free), then the actions (Keyboard, Hosts). One group of four, or a
/// row, where the column is short (`CoverStripLayout.Arrangement`). Every button is 44 × 44 pt. Accessibility
/// identifier `darko.coverStrip`.
struct CoverStrip: View {
    let mode: CoverMode
    let typing: Bool
    var arrangement: CoverStripLayout.Arrangement = .twoGroups
    let choose: (CoverMode) -> Void
    let toggleKeyboard: () -> Void
    let showHosts: () -> Void

    private static let spacing: CGFloat = 4

    var body: some View {
        Group {
            switch arrangement {
            case .twoGroups:
                VStack(spacing: CoverStripMetrics.gap) {
                    glass(VStack(spacing: Self.spacing) { modeButtons })
                    glass(VStack(spacing: Self.spacing) { actionButtons })
                }
            case .oneGroup:
                glass(VStack(spacing: Self.spacing) {
                    modeButtons
                    actionButtons
                })
            case .row:
                HStack(spacing: CoverStripMetrics.gap) {
                    glass(HStack(spacing: Self.spacing) { modeButtons })
                    glass(HStack(spacing: Self.spacing) { actionButtons })
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Session controls")
        .accessibilityIdentifier("darko.coverStrip")
    }

    private var modeButtons: some View {
        ForEach(CoverMode.allCases) { m in
            CoverGlassButton(symbol: m.systemImage, on: mode == m, label: m.title,
                             id: "darko.cover.mode.\(m.rawValue)") { choose(m) }
        }
    }

    private var actionButtons: some View {
        Group {
            CoverGlassButton(symbol: typing ? "keyboard.chevron.compact.down" : "keyboard", on: typing,
                             label: typing ? "Hide Keyboard" : "Keyboard", id: "darko.cover.keyboard",
                             action: toggleKeyboard)
            CoverGlassButton(symbol: "desktopcomputer", on: false, label: "Hosts", id: "darko.cover.hosts",
                             action: showHosts)
        }
    }

    private func glass<C: View>(_ c: C) -> some View {
        c.padding(CoverStripMetrics.padding)
            .glassEffect(.regular.tint(Color.black.opacity(0.45)), in: .capsule)
    }
}

/// One 44 pt glass button of the strip: a white symbol; on = an accent circle (the chosen view, the keyboard up).
/// White symbols on dark-tinted glass read over white and dark pictures, in light and dark mode.
struct CoverGlassButton: View {
    let symbol: String
    let on: Bool
    let label: String
    let id: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(Color.white)
                .frame(width: CoverStripMetrics.button, height: CoverStripMetrics.button)
                .background { if on { Circle().fill(Color.accentColor) } }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityIdentifier(id)
    }
}

/// Reports the keyboard's top in its own points, nil while the keyboard is down, from UIKit's keyboard layout guide.
/// Spanning the whole display (`.ignoresSafeArea()`), its points are display points. Measured directly rather than
/// from safe-area sums, which Duo found ~38 pt off sideways on the cover display.
private struct KeyboardTopReader: UIViewRepresentable {
    let onChange: (CGFloat?) -> Void

    func makeUIView(context: Context) -> KeyboardTopView {
        let v = KeyboardTopView()
        v.onChange = onChange
        return v
    }

    func updateUIView(_ v: KeyboardTopView, context: Context) { v.onChange = onChange }
}

private final class KeyboardTopView: UIView {
    var onChange: ((CGFloat?) -> Void)?
    /// Pinned to the keyboard layout guide: its frame is the keyboard's, in this view's points.
    private let probe = UIView()
    private var reported: CGFloat??

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        probe.isHidden = true
        probe.translatesAutoresizingMaskIntoConstraints = false
        addSubview(probe)
        // The guide is the keyboard alone (zero tall while it is down), not the keyboard plus the bottom safe area.
        keyboardLayoutGuide.usesBottomSafeArea = false
        NSLayoutConstraint.activate([
            probe.leadingAnchor.constraint(equalTo: leadingAnchor),
            probe.trailingAnchor.constraint(equalTo: trailingAnchor),
            probe.topAnchor.constraint(equalTo: keyboardLayoutGuide.topAnchor),
            probe.bottomAnchor.constraint(equalTo: keyboardLayoutGuide.bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let top: CGFloat? = probe.frame.height > 1 ? probe.frame.minY : nil
        guard reported != .some(top) else { return }
        reported = .some(top)
        // Not during layout: SwiftUI state changes there would be "modifying state during view update".
        Task { @MainActor [weak self] in self?.onChange?(top) }
    }
}
