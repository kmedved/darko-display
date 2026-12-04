// darko-display (MIT). Source and View (UI blueprint §7). Source is what the Mac shares: a display — Fit to Screen
// (a virtual display sized to this pane ÷ Aa), Scale or Native (a physical display, and which monitor) — or a single
// window. View is how this device shows it: Fit, or Follow Pointer (zoomed, centred on the pointer). The rules are
// DarkoCore's `SourceViewRules`: Follow Pointer moves Fit to Screen to Scale; picking a monitor moves Fit to Screen to
// that monitor at Scale (the virtual display mirrors them all); Strict Lossless never asks for Scale.
// M2 (extras blueprint §3.2): with two or more screens on the Mac, "All Screens…" opens the map of them
// (`AllScreensSheet`), where a tap shows that screen.
import DarkoCore
import GlassActSession
import SwiftUI

struct SourceMenu: View {
    let model: SessionModel
    @State private var showingWindows = false

    private var supportsVirtualDisplay: Bool { model.controller?.hostSupportsVirtualDisplay() ?? true }
    private var supportsWindowList: Bool { model.controller?.hostSupportsWindowList() ?? true }

    var body: some View {
        Menu {
            Section("Display") {
                choice("Fit to Screen", detail: "Sized to this screen", symbol: "rectangle.inset.filled",
                       on: model.source.isFitted) {
                    model.chooseSource(.display(.fitted(aa: model.aa)))
                }
                .disabled(!supportsVirtualDisplay)
                choice("Scale", detail: model.strictLossless ? "Not with Strict Lossless" : "The Mac’s display, scaled",
                       symbol: "arrow.down.right.and.arrow.up.left", on: sizing == .scaleToFit) {
                    model.chooseSource(.display(.physical(displayID: shownDisplayID, sizing: .scaleToFit)))
                }
                .disabled(model.strictLossless)
                choice("Native", detail: "Every pixel of the Mac’s display", symbol: "square.grid.3x3",
                       on: sizing == .native) {
                    model.chooseSource(.display(.physical(displayID: shownDisplayID, sizing: .native)))
                }
            }
            monitors
            if model.multiScreen.offersAllScreens {
                Section {
                    Button("All Screens…", systemImage: "rectangle.3.group") { model.multiScreen.openOverview() }
                        .accessibilityIdentifier("darko.allScreensItem")
                }
            }
            Section {
                Button("Single Window…", systemImage: "macwindow") {
                    model.chooseSingleWindow()
                }
                .disabled(!supportsWindowList)
            }
        } label: {
            Label("Source: \(Self.title(model.source))", systemImage: Self.symbol(model.source))
        }
        .menuOrder(.fixed)
        .accessibilityIdentifier("darko.sourceMenu")
    }

    private var sizing: PhysicalSizing? {
        if case let .display(.physical(_, s)) = model.source { return s }
        return nil
    }

    private var shownDisplayID: UInt32? {
        if case let .display(.physical(id, _)) = model.source { return id }
        return nil
    }

    /// The Mac's monitors (DISPLAY_LIST), when a pick can take effect: only for a physical Source. On Fit to Screen,
    /// "Choose a Monitor" moves to Scale, after which the host lists them.
    @ViewBuilder private var monitors: some View {
        if model.displayPicker.isVisible, SourceViewRules.monitorPickerAvailable(source: model.source) {
            Section("Monitor") {
                ForEach(model.displayPicker.items) { item in
                    Toggle(isOn: Binding(get: { item.isShown }, set: { if $0 { model.pickMonitor(item.id) } })) {
                        Text(item.name)
                        Text(item.isPending ? "Switching…" : item.detail)
                    }
                }
            }
        } else if model.source.isFitted, model.controller?.hostSupportsDisplayList() == true {
            Section("Monitor") {
                Button("Choose a Monitor…", systemImage: "display.2") {
                    model.chooseSource(.display(.physical(displayID: nil, sizing: .scaleToFit)))
                }
                .disabled(model.strictLossless)
            }
        }
    }

    private func choice(_ title: String, detail: String, symbol: String, on: Bool,
                        action: @escaping () -> Void) -> some View {
        Toggle(isOn: Binding(get: { on }, set: { if $0 { action() } })) {
            Label(title, systemImage: symbol)
            Text(detail)
        }
    }

    static func title(_ source: SourceSelection) -> String {
        switch source {
        case .display(.fitted): "Fit to Screen"
        case .display(.physical(_, .scaleToFit)): "Scale"
        case .display(.physical(_, .native)): "Native"
        case .window: "Single Window"
        }
    }

    static func symbol(_ source: SourceSelection) -> String {
        switch source {
        case .display(.fitted): "rectangle.inset.filled"
        case .display(.physical): "display"
        case .window: "macwindow"
        }
    }
}

struct ViewMenu: View {
    let model: SessionModel

    var body: some View {
        Menu {
            Picker("View", selection: Binding(get: { model.view }, set: { model.chooseView($0) })) {
                Label("Fit", systemImage: "arrow.down.right.and.arrow.up.left").tag(ViewMode.fit)
                Label("Follow Pointer", systemImage: "scope").tag(ViewMode.followPointer)
            }
            .pickerStyle(.inline)
            if model.source.isFitted {
                Text("Follow Pointer shows the Mac’s display at Scale.")
            }
        } label: {
            Label(model.view == .fit ? "View: Fit" : "View: Follow Pointer",
                  systemImage: model.view == .fit ? "arrow.down.right.and.arrow.up.left" : "scope")
        }
        .accessibilityIdentifier("darko.viewMenu")
    }
}
