// darko-display (MIT). The Single Window picker (Glass Act §4.10, UI blueprint §7): the host's windows from
// WINDOW_LIST (`SingleWindowFlow` decides when it shows), each with its WebP or AVIF thumbnail decoded by ImageIO.
// Picking sends WINDOW_SELECT; cancelling goes back to the display (mid-session) or ends the connection (at connect).
import GlassActWire
import ImageIO
import SwiftUI

struct WindowPickerSheet: View {
    let model: SessionModel
    let windows: [WireWindow]

    private let columns = [GridItem(.adaptive(minimum: 160, maximum: 240), spacing: 14)]

    var body: some View {
        NavigationStack {
            ScrollView {
                if windows.isEmpty {
                    ContentUnavailableView("No Windows", systemImage: "macwindow",
                                           description: Text("Open a window on the Mac, then try again."))
                        .padding(.top, 40)
                } else {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(windows, id: \.windowID) { window in
                            Button { model.pickWindow(window.windowID) } label: {
                                WindowCard(window: window)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(window.appName): \(window.title)")
                        }
                    }
                    .padding(16)
                }
            }
            .navigationTitle("Choose a Window")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { model.cancelWindowPicker() }
                }
            }
        }
        .interactiveDismissDisabled()
        .accessibilityIdentifier("darko.windowPicker")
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
