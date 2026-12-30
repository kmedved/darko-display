import PhotosUI
import SwiftUI

enum FileDropPicker {
    case photos, files
    /// Get from Mac: nothing to pick here.
    case fromMac
}

extension EnvironmentValues {
    /// The session's Mac sends what is copied there (`FileDropMenu` offers it, on the cover's sheet too).
    @Entry var offersFileFetch = false
}

struct FileDropMenu: View {
    let pick: (FileDropPicker) -> Void
    @Environment(\.offersFileFetch) private var offersFileFetch

    var body: some View {
        Menu(offersFileFetch ? "Send or Get Files" : "Send to Mac",
             systemImage: offersFileFetch ? "arrow.up.arrow.down" : "square.and.arrow.up") {
            if offersFileFetch {
                Section("Send to Mac") { sends }
                Button("Get from Mac", systemImage: "square.and.arrow.down") { pick(.fromMac) }
                    .accessibilityIdentifier("darko.getFromMac")
            } else {
                sends
            }
        }
        .accessibilityIdentifier("darko.sendToMac")
    }

    @ViewBuilder private var sends: some View {
        Button("Photo or Screenshot…", systemImage: "photo") { pick(.photos) }
        Button("File…", systemImage: "doc") { pick(.files) }
    }
}

struct FileDropPickers: ViewModifier {
    let sender: FileDropSender
    let fetcher: FileFetcher
    @Binding var picker: FileDropPicker?
    @State private var photos: [PhotosPickerItem] = []
    @Environment(\.appLocked) private var appLocked

    func body(content: Content) -> some View {
        content
            .photosPicker(isPresented: showing(.photos), selection: $photos, maxSelectionCount: FileDropSender.selectionLimit,
                          matching: .images, preferredItemEncoding: .compatible)
            .onChange(of: photos) { _, items in
                guard !items.isEmpty else { return }
                photos = []
                if !appLocked { sender.sendPhotos(items) }
            }
            .fileImporter(isPresented: showing(.files), allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
                guard !appLocked else { return }
                switch result {
                case .success(let urls): sender.sendFiles(urls)
                case .failure: sender.pickerFailed()
                }
            }
            .onChange(of: picker) { _, picked in
                guard picked == .fromMac else { return }
                picker = nil
                if !appLocked { fetcher.ask() }
            }
    }

    private func showing(_ kind: FileDropPicker) -> Binding<Bool> {
        Binding(get: { picker == kind && !appLocked },
                set: { if !$0, picker == kind { picker = nil } })
    }
}

struct FileDropBanners: View {
    let sender: FileDropSender
    let connected: Bool
    let offered: Bool
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        if scenePhase == .active {
            if !sender.waiting.isEmpty { waiting }
            if let progress = sender.progress {
                sending(progress)
            } else if !sender.receipts.isEmpty {
                result
                    .task(id: sender.receiptVersion) {
                        do { try await Task.sleep(for: .seconds(8)) } catch { return }
                        if !sender.resultTouched { sender.dismissResult() }
                    }
            }
        }
    }

    private var waiting: some View {
        let count = sender.waiting.count
        let title = count == 1 ? "1 file waiting" : "\(count) files waiting"
        let connect = count == 1 ? "connect to a Mac to send it" : "connect to a Mac to send them"
        return FileBanner {
            Text(connected ? title : "\(title): \(connect)")
            if connected && !offered {
                Text("This Mac doesn’t accept files.").font(.footnote)
            }
            HStack {
                Button("Discard", role: .destructive) { sender.discardWaiting() }
                if offered {
                    Button("Send to Mac") { sender.sendWaiting() }
                        .disabled(sender.progress != nil)
                }
            }
        }
        .accessibilityIdentifier("darko.fileDrop.waiting")
    }

    private func sending(_ progress: FileDropSender.Progress) -> some View {
        FileBanner {
            HStack {
                switch progress {
                case .preparing:
                    ProgressView().accessibilityLabel("Preparing file")
                    Text("Preparing file…")
                case .sending(let received, let total):
                    ProgressView(value: Double(received), total: Double(total)) { Text("Sending to your Mac…") }
                }
                Button("Cancel") { sender.interrupt("Sending cancelled.") }
            }
        }
        .accessibilityIdentifier("darko.fileDrop.banner")
    }

    private var result: some View {
        FileBanner {
            HStack {
                if sender.receipts.count > 1 {
                    Button("Previous file", systemImage: "chevron.left") {
                        sender.showReceipt(at: sender.receiptIndex - 1)
                    }
                    .labelStyle(.iconOnly)
                    .disabled(sender.receiptIndex == 0)
                }
                switch sender.receipts[sender.receiptIndex] {
                case .saved(_, let name): Text("On your Mac: \(name)").lineLimit(2)
                case .notice(let notice): Text(notice)
                }
                if sender.receipts.count > 1 {
                    Button("Next file", systemImage: "chevron.right") {
                        sender.showReceipt(at: sender.receiptIndex + 1)
                    }
                    .labelStyle(.iconOnly)
                    .disabled(sender.receiptIndex + 1 == sender.receipts.count)
                }
                Button("Dismiss", systemImage: "xmark") { sender.dismissResult() }.labelStyle(.iconOnly)
            }
            if case .saved(let id, _) = sender.receipts[sender.receiptIndex] {
                HStack {
                    Button("Paste") { sender.act(.paste, on: id) }
                    Button("Copy") { sender.act(.copy, on: id) }
                    Button("Copy Path") { sender.act(.copyPath, on: id) }
                }
                .disabled(sender.actionPending)
            }
            if let notice = sender.actionNotice { Text(notice).font(.footnote) }
        }
        .simultaneousGesture(TapGesture().onEnded { sender.touchResult() })
        .accessibilityIdentifier("darko.fileDrop.banner")
    }
}

/// One file's news over the picture, going either way.
struct FileBanner<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 5) { content }
            .font(.callout.weight(.semibold))
            .buttonStyle(.bordered)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .frame(maxWidth: 420)
            .glassEffect(.regular, in: .rect(cornerRadius: 20))
            .accessibilityElement(children: .contain)
    }
}
