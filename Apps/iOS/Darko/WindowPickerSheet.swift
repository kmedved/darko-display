// darko-display (MIT). The Single Window picker (`SingleWindowFlow` decides when it first shows): the windows used this
// session, the Mac's other open windows from WINDOW_LIST, and its installed apps, all searched at once
// (`WindowPickerState`). Choosing an app opens it on the Mac and shares its window. Cancelling keeps a window that is
// still shared, goes back to the display (mid-session) or ends the connection (at connect).
import DarkoCore
import GlassActWire
import ImageIO
import SwiftUI

struct WindowPickerSheet: View {
    @Bindable var model: SessionModel
    let windows: [WireWindow]

    private let columns = [GridItem(.adaptive(minimum: 160, maximum: 240), spacing: 14)]

    private var offersApps: Bool { model.offers(.appLaunch) }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if let problem = model.launchProblem {
                        Label(problem, systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .accessibilityIdentifier("darko.launchProblem")
                    }
                    if model.phase == .inSession {
                        Button("Show Full Display", systemImage: "display") { model.showFullDisplay() }
                            .buttonStyle(.glass)
                            .controlSize(.large)
                            .frame(minHeight: 44)
                            .accessibilityIdentifier("darko.showFullDisplay")
                    }
                    cards("Recent", model.picker.recents)
                    cards("Open Windows", model.picker.others)
                    apps
                    if isEmpty { empty }
                }
                .padding(16)
            }
            // One app at a time: its window takes the picker's place.
            .disabled(model.launchingApp != nil)
            .navigationTitle("Choose a Window")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $model.picker.query, prompt: offersApps ? "Windows and Apps" : "Windows")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { model.cancelWindowPicker() }
                }
                if model.windowsLoading {
                    ToolbarItem(placement: .topBarTrailing) { ProgressView() }
                }
            }
        }
        .interactiveDismissDisabled()
        .accessibilityIdentifier("darko.windowPicker")
    }

    private var isEmpty: Bool {
        model.picker.recents.isEmpty && model.picker.others.isEmpty && (!offersApps || model.picker.launchable.isEmpty)
    }

    @ViewBuilder private var empty: some View {
        if model.windowsLoading {
            ProgressView("Asking the Mac…").frame(maxWidth: .infinity).padding(.top, 40)
        } else if !model.picker.query.isEmpty {
            ContentUnavailableView.search(text: model.picker.query)
        } else {
            ContentUnavailableView("No Windows", systemImage: "macwindow",
                                   description: Text("Open a window on the Mac, then try again."))
                .padding(.top, 40)
        }
    }

    @ViewBuilder private func cards(_ title: String, _ shown: [WindowPickerState.Window]) -> some View {
        let shown = shown.compactMap { item in windows.first { $0.windowID == item.id } }
        if !shown.isEmpty {
            Section {
                LazyVGrid(columns: columns, spacing: 14) {
                    ForEach(shown, id: \.windowID) { window in
                        Button { model.pickWindow(window.windowID) } label: { WindowCard(window: window) }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(window.appName): \(window.title)")
                            .accessibilityAddTraits(window.windowID == model.switcher.currentID ? .isSelected : [])
                    }
                }
            } header: {
                header(title)
            }
        }
    }

    @ViewBuilder private var apps: some View {
        let shown = offersApps ? model.picker.launchable : []
        if !shown.isEmpty {
            Section {
                LazyVStack(spacing: 0) {
                    ForEach(shown) { app in
                        Button { model.launch(app) } label: {
                            HStack {
                                Label(app.name, systemImage: "app.dashed")
                                Spacer()
                                if model.launchingApp == app {
                                    Text("Opening…").foregroundStyle(.secondary)
                                    ProgressView()
                                }
                            }
                            .frame(minHeight: 44)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Opens it on the Mac and shows its window.")
                        .accessibilityIdentifier("darko.launch.\(app.bundleID)")
                        Divider()
                    }
                }
            } header: {
                header("Launch App")
            }
        }
    }

    private func header(_ title: String) -> some View {
        Text(title).font(.headline).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
    }
}

private struct WindowCard: View {
    let window: WireWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(.quaternary)
                if let image = Self.thumbnail(window) {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .padding(6)
                } else {
                    Image(systemName: "macwindow").font(.largeTitle).foregroundStyle(.secondary)
                }
            }
            .aspectRatio(16 / 10, contentMode: .fit)
            Text(window.appName.isEmpty ? "Window" : window.appName)
                .font(.headline)
                .lineLimit(1)
            Text(window.title.isEmpty ? " " : window.title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .frame(minHeight: 44)
        .padding(10)
        .contentShape(.rect(cornerRadius: 16))
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 16))
    }

    /// WebP (1) and AVIF (2) thumbnails: ImageIO decodes both.
    static func thumbnail(_ window: WireWindow) -> CGImage? {
        guard window.thumbFormat == WindowThumbFormat.webpLossy || window.thumbFormat == WindowThumbFormat.avif,
              !window.thumb.isEmpty,
              let source = CGImageSourceCreateWithData(Data(window.thumb) as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}
