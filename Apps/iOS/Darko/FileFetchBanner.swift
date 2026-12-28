import SwiftUI
import UIKit

/// Get from Mac, over the picture: what is copied there, its progress, then the system's share sheet, which saves it
/// to Files too. The app lock takes it away, share sheet and all.
struct FileFetchBanner: View {
    let fetcher: FileFetcher
    /// Empty: no session.
    let macName: String
    @State private var sharing = false

    var body: some View {
        FileBanner {
            switch fetcher.state {
            case .idle: EmptyView()
            case .asking:
                HStack {
                    ProgressView().accessibilityHidden(true)
                    Text("Checking what’s copied on your Mac…")
                    Button("Cancel") { fetcher.dismiss() }
                }
            case .offered(let offer):
                Text(offer.name).lineLimit(2)
                Text(detail(offer)).font(.footnote).foregroundStyle(.secondary)
                HStack {
                    Button("Cancel") { fetcher.dismiss() }
                    Button("Get") { fetcher.accept() }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("darko.fileFetch.get")
                }
            case .receiving(let offer, let received):
                HStack {
                    ProgressView(value: Double(received), total: Double(offer.size)) {
                        Text("Getting \(offer.name)…").lineLimit(1)
                    }
                    Button("Cancel") { fetcher.dismiss() }
                }
            case .ready(let url):
                Text("From your Mac: \(url.lastPathComponent)").lineLimit(2)
                HStack {
                    Button("Dismiss", role: .cancel) { fetcher.dismiss() }
                    Button("Share or Save…", systemImage: "square.and.arrow.up") { sharing = true }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("darko.fileFetch.share")
                }
                .sheet(isPresented: $sharing) { ShareSheet(url: url).presentationDetents([.medium, .large]) }
            case .notice(let notice):
                HStack {
                    Text(notice)
                    Button("Dismiss", systemImage: "xmark") { fetcher.dismiss() }.labelStyle(.iconOnly)
                }
            }
        }
        .accessibilityIdentifier("darko.fileFetch.banner")
    }

    private func detail(_ offer: FileFetcher.Offer) -> String {
        let size = Int64(offer.size).formatted(.byteCount(style: .file))
        return macName.isEmpty ? size : "\(size) · \(macName)"
    }
}

private struct ShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
