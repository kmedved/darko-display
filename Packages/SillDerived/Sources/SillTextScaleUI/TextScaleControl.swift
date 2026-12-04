// Derived from Sill (github.com/Saffsanity/sill) iOSClient/StreamScreen.swift (TextScaleControl, from line 2293, and the Palette colours it draws in) at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display: a public view with a public initializer and a Colors parameter (Sill's palette by default); the ruler's arithmetic moved into the pure, cross-platform TextScaleRuler (TextScaleRuler.swift), and the whole file wrapped in #if os(iOS) (it uses UIKit's selection haptics); TextScale's gating comes from SillTextScale's Bool-based API; the drag's start is a @GestureState (its x the drag's own startLocation), so a touch UIKit cancels (Control Center, the scene going inactive), which calls no onEnded, folds the ruler without applying instead of leaving it open with a stale start, and the ruler also folds as the scene leaves the foreground.
// SPDX-License-Identifier: Apache-2.0

#if os(iOS)
public import SillTextScale
public import SwiftUI
import UIKit

/// The Aa control: a bar button that opens into a ruler while the finger is down, the way the
/// camera's zoom button opens into its dial and the Dynamic Island timer scrubs. The thumb stays
/// put at the button's centre and the ruler slides under it: a detent per scale, 0.5× to 1.5× in
/// 0.25 steps (and Off one step below 0.5× when `offered`), a tick of haptic at each. The bar fades
/// the buttons next to it while `open` and brings them back on release, when the chosen value is
/// applied once (every change reconfigures the stream, so nothing is sent mid-drag). A nil scale
/// means the Mac leaves the window alone: the leftmost detent, Off (`TextScale`). Off is not offered
/// on the virtual display, where a nil scale is 1× (`offered`; darko-display passes false). Only
/// what the Mac fits to the panel is sized by it: while anything else streams it is dimmed, its
/// ruler never opens and VoiceOver hears why (`available`, `TextScale.selectable`; Noah, 2026-10-29).
public struct TextScaleControl: View {
    /// What the control draws in: Sill's bar palette by default.
    public struct Colors: Sendable {
        /// "Aa", the ruler's live value and the label of the detent under the thumb.
        public var text: Color
        /// The value under "Aa", the ruler's other labels, its track and ticks.
        public var label: Color
        /// The button.
        public var control: Color
        /// The open ruler.
        public var controlOpen: Color
        /// The thumb.
        public var accent: Color

        public init(text: Color, label: Color, control: Color, controlOpen: Color, accent: Color) {
            self.text = text
            self.label = label
            self.control = control
            self.controlOpen = controlOpen
            self.accent = accent
        }

        /// Sill's Palette: text 0xEEF0F3, barLabel 0xC4C9D1, control 0x23262C, controlOpen 0x2C3550,
        /// accent 0x9BB7FF.
        public static let standard = Colors(text: Color(hex: 0xEEF0F3), label: Color(hex: 0xC4C9D1),
                                            control: Color(hex: 0x23262C), controlOpen: Color(hex: 0x2C3550),
                                            accent: Color(hex: 0x9BB7FF))
    }

    @Binding var scale: Double?
    @Binding var open: Bool
    var width: CGFloat
    var height: CGFloat
    var radius: CGFloat
    /// Finger travel (and ruler spacing) per detent; smaller in the tighter bars so the ruler,
    /// centred on the button, stays inside the screen.
    var pointsPerStep: CGFloat
    /// A fixed height for "Aa", and the space under it, so its value lines up with the labels of
    /// bar buttons whose symbols sit in a box of that height; nil: as tall as the text, 2 pt over the
    /// value.
    var iconBox: CGFloat?
    var iconSpacing: CGFloat
    /// Whether the ruler has an Off detent (`TextScale.detents`, `TextScale.offersOff`).
    var offered: Bool
    /// Whether Aa can be used now (`TextScale.selectable`). Otherwise dimmed, no ruler, a VoiceOver
    /// swipe changes nothing, and VoiceOver hears `unavailableHint`; its value stays, for the next time.
    var available: Bool
    /// What VoiceOver hears while Aa cannot be used.
    var unavailableHint: String
    var colors: Colors

    /// - Parameters:
    ///   - scale: Aa's scale, device points per Mac point; nil for Off (only when `offered`).
    ///   - open: whether the ruler is open (the finger is down), for the bar to fade its neighbours.
    ///   - offered: whether the ruler has Off (`TextScale.offersOff`); darko-display passes false.
    ///   - available: whether Aa can be used now (`TextScale.selectable`).
    ///   - unavailableHint: what VoiceOver hears while it cannot.
    public init(scale: Binding<Double?>, open: Binding<Bool>,
                width: CGFloat = 66, height: CGFloat = 66, radius: CGFloat = 16, pointsPerStep: CGFloat = 44,
                iconBox: CGFloat? = nil, iconSpacing: CGFloat = 2,
                offered: Bool = true, available: Bool = true,
                unavailableHint: String = TextScale.unavailableHint, colors: Colors = .standard) {
        _scale = scale
        _open = open
        self.width = width
        self.height = height
        self.radius = radius
        self.pointsPerStep = pointsPerStep
        self.iconBox = iconBox
        self.iconSpacing = iconSpacing
        self.offered = offered
        self.available = available
        self.unavailableHint = unavailableHint
        self.colors = colors
    }

    var steps: [Double] { TextScale.detents(offered: offered) }
    var sliderWidth: CGFloat { TextScaleRuler.width(pointsPerStep: pointsPerStep) }

    @State private var live: Double = 1.0
    /// The ruler's value where the finger came down, while it is down. A @GestureState, not a @State: UIKit
    /// cancelling the touch (Control Center pulled down, the scene going inactive, a call) calls no `onEnded`,
    /// but resets this, so the ruler folds (`onChange(of: dragging)`) instead of staying open with a stale
    /// start for the next drag. Where the finger came down is the drag's own `startLocation`.
    @GestureState private var dragStart: Double?
    @Environment(\.scenePhase) private var scenePhase
    /// Where the ruler has the scale now.
    private var position: Double { TextScale.position(of: scale, offered: offered) }
    /// A finger is on the control now.
    private var dragging: Bool { dragStart != nil }

    public var body: some View {
        VStack(spacing: iconBox == nil ? 2 : iconSpacing) {
            if let iconBox {
                Text("Aa")
                    .font(.system(size: height >= 60 ? 19 : 17, weight: .semibold))
                    .foregroundStyle(colors.text)
                    .frame(height: iconBox)
            } else {
                Text("Aa")
                    .font(.system(size: height >= 60 ? 19 : 17, weight: .semibold))
                    .foregroundStyle(colors.text)
            }
            Text(TextScale.title(at: position))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(colors.label)
        }
        .opacity(available ? 1 : TextScaleRuler.unavailableOpacity)     // dimmed: nothing Aa sizes streams
        .frame(width: width, height: height)
        .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(colors.control))
        .opacity(open ? 0 : 1)
        .overlay {
            // Centred on the button: the thumb is where the finger came down.
            slider
                .opacity(open ? 1 : 0)
                .scaleEffect(open ? 1 : 0.6)
                .allowsHitTesting(false)
        }
        .zIndex(open ? 1 : 0)
        // A ruler asked open while Aa cannot be used (a harness opening it over something Aa does not
        // size) folds at once; one open when that stream stops folds without applying
        // (`onChange(of: available)`, and `onEnded` applies nothing while Aa cannot be used).
        .onChange(of: open, initial: true) { _, isOpen in
            guard isOpen else { return }
            if available { live = position } else { open = false }
        }
        .onChange(of: available) { _, now in if !now, open { withAnimation(.easeOut(duration: 0.2)) { open = false } } }
        // The touch cancelled (no `onEnded`): the gesture state reset, so the ruler folds, applying nothing.
        // After a normal release `onEnded` has applied and folded it already.
        .onChange(of: dragging) { _, down in
            if !down, open { withAnimation(.easeOut(duration: 0.2)) { open = false } }
        }
        // The scene left the foreground mid-drag: folded, applying nothing.
        .onChange(of: scenePhase) { _, phase in
            if phase != .active, open { open = false }
        }
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .updating($dragStart) { _, start, _ in
                    if start == nil { start = position }
                }
                .onChanged { g in
                    let from = dragStart ?? position
                    if !open {
                        live = from
                        withAnimation(.spring(duration: 0.22, bounce: 0.15)) { open = true }
                    }
                    // The ruler follows the finger: dragging right raises the value, and the ticks
                    // slide left under the fixed thumb.
                    let snapped = TextScaleRuler.detent(from: from, drag: g.location.x - g.startLocation.x,
                                                        pointsPerStep: pointsPerStep, offered: offered)
                    if snapped != live {
                        UISelectionFeedbackGenerator().selectionChanged()
                        withAnimation(.easeOut(duration: 0.1)) { live = snapped }
                    }
                }
                .onEnded { _ in
                    // A plain tap on an untouched control changes nothing, and nor does a drag the
                    // stream stopped being sizable during.
                    if TextScaleRuler.commits(live: live, position: position, available: available) {
                        scale = TextScale.scale(at: live)
                    }
                    withAnimation(.easeOut(duration: 0.2)) { open = false }
                },
            including: available ? .all : .none      // dimmed: a touch opens nothing
        )
        .onDisappear { open = false }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Text size")
        .accessibilityValue(TextScale.spoken(at: position))
        .accessibilityHint(available ? "" : unavailableHint)
        // Always adjustable, so Aa stays one view and one accessibility element when what streams
        // changes: VoiceOver keeps its place on it, and the ruler's fold above runs. Dimmed, it is what
        // a disabled slider is ("dimmed, adjustable"): a swipe changes nothing. (Adding the action
        // only while Aa can be used made a new view and element at every change: Sill's review of #181.)
        .accessibilityAdjustableAction { direction in
            guard available else { return }
            switch direction {
            case .increment: scale = TextScale.scale(at: TextScale.step(from: position, up: true, offered: offered))
            case .decrement: scale = TextScale.scale(at: TextScale.step(from: position, up: false, offered: offered))
            @unknown default: break
            }
        }
        .disabled(!available)     // VoiceOver: "dimmed"
    }

    /// The ruler: a track with a tick and a label at each detent that slides so the live value sits
    /// under the fixed thumb; the ends fade out where they run past the frame (two detents each side).
    private var slider: some View {
        let w = sliderWidth
        let step = pointsPerStep
        let midX = w / 2
        let midY = height / 2 + 4
        let live = self.live
        func x(_ value: Double) -> CGFloat { TextScaleRuler.tickX(value, live: live, midX: midX, pointsPerStep: step) }
        let steps = self.steps
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: radius, style: .continuous).fill(colors.controlOpen)
            ZStack(alignment: .topLeading) {
                Capsule().fill(colors.label.opacity(0.35))
                    .frame(width: step * CGFloat(steps.count - 1), height: 3)
                    .offset(x: x(steps[0]), y: midY - 1.5)
                ForEach(steps, id: \.self) { value in
                    Rectangle().fill(colors.label.opacity(0.6))
                        .frame(width: 2, height: 9)
                        .offset(x: x(value) - 1, y: midY - 4.5)
                    Text(value == TextScale.off ? "Off" : TextScale.number(value))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(value == live ? colors.text : colors.label)
                        .frame(width: step, alignment: .center)
                        .offset(x: x(value) - step / 2, y: midY + 9)
                }
            }
            .frame(width: w, height: height, alignment: .topLeading)   // the mask below is sized to this
            .mask(
                LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.12),
                                       .init(color: .black, location: 0.88), .init(color: .clear, location: 1)],
                               startPoint: .leading, endPoint: .trailing)
            )
            Circle().fill(colors.accent)
                .frame(width: 22, height: 22)
                .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                .offset(x: midX - 11, y: midY - 11)
            // The live value over the thumb, where the finger does not cover it. In a 50 pt ruler
            // `midY - 34` put the top of its digits 2 pt outside the clip; it sits where the 58 pt
            // bars put it (1 pt above the frame's top, the digits 2 pt inside), and in the taller bars
            // as it always has.
            Text(TextScale.title(at: live))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(colors.text)
                .frame(width: 60, alignment: .center)
                .offset(x: midX - 30, y: max(midY - 34, -1))
        }
        .frame(width: w, height: height, alignment: .topLeading)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }

    /// 0.5, 0.75, 1, 1.25, 1.5: trailing zeros dropped, and "1" rather than "1.0".
    public static func label(_ scale: Double) -> String { TextScale.number(scale) }
}

private extension Color {
    /// Sill's `Color(hex:)`: an sRGB colour from 0xRRGGBB.
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: opacity)
    }
}
#endif
