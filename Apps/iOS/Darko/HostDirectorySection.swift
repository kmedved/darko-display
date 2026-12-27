// darko-display (MIT). My Hosts: the saved Macs (synced through iCloud in team-signed builds, on this device only
// otherwise), as the connect screen's section and the cover display's list, and the "Key Changed" confirmation.
import AppIntents
import DarkoCore
import DarkoSync
import DuoDerived
import Foundation
import GlassActSession
import GlassActWire
import Observation
import SwiftUI

/// The saved Macs on this device: which backend this build has, its sync, and what goes with a removed Mac.
@Observable
final class HostDirectoryModel: SavedMacs {
    /// iCloud's state in words (nil: a local directory, or iCloud is fine).
    private(set) var syncProblem: String?
    /// The directory is synced through iCloud.
    let syncs: Bool
    /// Syncing has started (at the first unlock: `SessionModel` never starts it behind the app lock).
    @ObservationIgnored private(set) var started = false
    /// A start or an iCloud look is under way (another one now would only repeat it).
    @ObservationIgnored private var syncing = false
    /// Where Mac passwords are kept, and their switches: a removed Mac's go with it (`AutoUnlockSetting.turnOff`).
    @ObservationIgnored var passwordVault: any MacPasswordKeeping = MacPasswordVault.shared
    @ObservationIgnored var passwordDefaults: UserDefaults = .standard

    init(backend: (any HostDirectoryBackend)?, syncs: Bool = false, problem: String? = nil) {
        self.syncs = syncs
        syncProblem = problem
        super.init(backend: backend, newAddress: .first)
    }

    override func keyRetired(_ fingerprint: String) {
        AutoUnlockSetting.turnOff(fingerprint: fingerprint, vault: passwordVault, defaults: passwordDefaults)
    }

    override func reload() {
        let previous = hosts.map(MacEntity.init)
        super.reload()
        if hosts.map(MacEntity.init) != previous { MacPowerShortcuts.updateAppShortcutParameters() }
    }

    /// This build's directory: CloudKit with a team, this device's file without.
    static func makeDefault() -> HostDirectoryModel {
        let url: URL
        do {
            url = try HostDirectoryStore.defaultURL()
        } catch {
            return HostDirectoryModel(backend: nil, problem: "Saved hosts are unavailable: \(error.localizedDescription)")
        }
        #if DARKO_CLOUDKIT
        do {
            let cloud = try CloudHostDirectory(containerIdentifier: containerIdentifier,
                                               store: HostDirectoryStore(url: url))
            let model = HostDirectoryModel(backend: cloud, syncs: true)
            cloud.onStatusChange = { [weak model] status in model?.cloudStatusChanged(status) }
            return model
        } catch {
            return makeLocal(url: url, problem: "iCloud sync is off: \(error.localizedDescription)")
        }
        #else
        return makeLocal(url: url)
        #endif
    }

    /// A directory on this device only, in `url`.
    static func makeLocal(url: URL, problem: String? = nil) -> HostDirectoryModel {
        do {
            return HostDirectoryModel(backend: try LocalHostDirectory(store: HostDirectoryStore(url: url)),
                                      problem: problem)
        } catch {
            return HostDirectoryModel(backend: nil, problem: "Saved hosts are unavailable: \(error.localizedDescription)")
        }
    }

    #if DARKO_CLOUDKIT
    /// `iCloud.$(DARKO_BUNDLE_PREFIX)` (Config/Signing.xcconfig): this app's bundle ID is the prefix plus ".ios".
    static var containerIdentifier: String {
        let id = Bundle.main.bundleIdentifier ?? "com.kmedved.darko-display.ios"
        let prefix = id.hasSuffix(".ios") ? String(id.dropLast(4)) : id
        return "iCloud." + prefix
    }

    private func cloudStatusChanged(_ status: CloudHostDirectory.Status) {
        switch status {
        case .off, .checking, .on: syncProblem = nil
        case .signedOut: syncProblem = "Sign in to iCloud to see your hosts on all your devices."
        case let .notNow(reason): syncProblem = "iCloud sync is paused: \(reason)"
        }
    }
    #endif

    /// Starts the backend (CloudKit: the account check and `CKSyncEngine`), once.
    func start() {
        guard !started, let backend else { return }
        started = true
        syncing = true
        Task { [weak self] in
            await backend.start()
            self?.syncing = false
        }
    }

    /// The app is in front and unlocked: start the first time; after that, look for iCloud changes now and send
    /// what iCloud hasn't taken (as the Mac Viewer does whenever it comes forward). CKSyncEngine's pushes cover the
    /// time in between.
    func fetchNow() {
        guard started else { return start() }
        #if DARKO_CLOUDKIT
        guard !syncing, let cloud = backend as? CloudHostDirectory else { return }
        syncing = true
        Task { [weak self] in
            await cloud.fetchNow()
            self?.syncing = false
        }
        #endif
    }

    // MARK: Addresses

    /// A typed or discovered address, its kind told from the host.
    static func address(host: String, port: UInt16) -> HostAddress {
        HostAddress(kind: .inferred(forHost: host), host: host, port: port)
    }

    /// A saved Mac's row: its LAN address if it has one (an IPv6 one bracketed before a port other than 4433), and how many more.
    static func addressLine(_ record: HostRecordV1) -> String {
        let ordered = HostDialOrder.ordered(record.addrs, lastWorking: nil, onLink: { _ in false })
        guard let address = ordered.first else { return "No address" }
        return SessionModel.formatRecent(host: address.host, port: address.port)
            + (record.addrs.count > 1 ? " +\(record.addrs.count - 1)" : "")
    }

    /// A connection verified `fingerprint` at `address` (nil: a Direct Wireless pairing, whose Bonjour name is no
    /// address). Returns the saved Macs that hold the address under another key, if any (`recordVerified`).
    @discardableResult
    func recordConnection(fingerprint: String, name: String, address: HostAddress?, prefs: HostPrefs,
                          restoringRemoved: Bool = true) -> [HostRecordV1] {
        recordVerified(fingerprint: fingerprint, name: name.isEmpty ? (address?.host ?? "Mac") : name,
                       address: address, prefs: prefs, restoringRemoved: restoringRemoved).conflicts
    }
}

// MARK: - Views

/// "My Hosts" on the connect screen.
struct HostDirectorySection: View {
    let model: SessionModel
    @State private var renaming: HostRecordV1?
    @State private var newName = ""
    @State private var settingsFor: HostRecordV1?
    @State private var sleeping: HostRecordV1?
    @Environment(\.appLocked) private var appLocked

    var body: some View {
        let directory = model.directory
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("My Hosts")
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Label(directory.syncs ? "iCloud" : "This device",
                      systemImage: directory.syncs ? "icloud" : "iphone")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let problem = directory.syncProblem {
                Label(problem, systemImage: "exclamationmark.icloud")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if directory.hosts.isEmpty {
                Text("Macs you connect to are saved here with their keys"
                     + (directory.syncs ? ", on all your devices." : "."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .glassEffect(.regular, in: .rect(cornerRadius: 24))
            } else {
                GlassEffectContainer(spacing: 10) {
                    VStack(spacing: 10) {
                        ForEach(directory.hosts, id: \.recordName) { record in
                            HostRow(record: record) { model.connect(to: record) }
                                .contentShape(.contextMenuPreview, .rect(cornerRadius: 22))
                                .contextMenu {
                                    Button("Lock", systemImage: "lock") { send(.lock, to: record) }
                                    Button("Sleep…", systemImage: "moon") { sleeping = record }
                                    Button("Settings…", systemImage: "gearshape") { settingsFor = record }
                                    Button("Rename…", systemImage: "pencil") {
                                        newName = record.name
                                        renaming = record
                                    }
                                    Button("Remove from My Hosts", systemImage: "trash", role: .destructive) {
                                        withAnimation { model.removeHost(record) }
                                    }
                                }
                        }
                    }
                }
            }
        }
        // Neither shows over the app lock.
        .alert("Rename Host", isPresented: Binding(get: { renaming != nil && !appLocked },
                                                   set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) { renaming = nil }
            Button("Rename") {
                if let r = renaming { directory.rename(r, to: newName) }
                renaming = nil
            }
        }
        // Nothing here can wake it again: a slip of the finger would put it out of reach.
        .alert("Put “\(sleeping.map(MacPower.name) ?? "")” to sleep?",
               isPresented: Binding(get: { sleeping != nil && !appLocked }, set: { if !$0 { sleeping = nil } }),
               presenting: sleeping) { record in
            Button("Cancel", role: .cancel) {}
            Button("Sleep", role: .destructive) { send(.sleep, to: record) }
        } message: { _ in
            Text("You can’t wake it from here. Someone has to do that at the Mac.")
        }
        .sheet(isPresented: Binding(get: { settingsFor != nil && !appLocked },
                                    set: { if !$0 { settingsFor = nil } })) {
            if let record = settingsFor { MacSettingsSheet(model: model, record: record) }
        }
        .onChange(of: appLocked) { _, locked in
            guard locked else { return }
            renaming = nil
            settingsFor = nil
            sleeping = nil
        }
        .accessibilityIdentifier("darko.hostDirectory")
    }

    private func send(_ command: MacCommand, to record: HostRecordV1) {
        Task {
            let result = await MacPower.send(command, to: record, network: model.network)
            model.notice = .init(kind: result.done ? .info : .problem,
                                 title: command == .lock ? "Lock Mac" : "Sleep Mac", text: result.message)
        }
    }
}

/// One saved host: a 44 pt+ target with its name, address and pinned key.
private struct HostRow: View {
    let record: HostRecordV1
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: "desktopcomputer")
                    .font(.title2)
                    .foregroundStyle(.tint)
                    .frame(width: 36)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(record.name).font(.headline).lineLimit(1)
                    Text(HostDirectoryModel.addressLine(record))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "key.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Key pinned")
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            // Not `.interactive()`: on iOS 27.2 interactive glass's touch-down animation races `.contextMenu` as it
            // opens and UIKit aborts ("UICollectionView dataSource is not set"). Keep `.glassEffect` inside the plain
            // button's label so `.contextMenu` attaches directly to the button.
            .glassEffect(.regular, in: .rect(cornerRadius: 22))
            .contentShape(.rect(cornerRadius: 22))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Connect to \(record.name)")
    }
}

/// The cover display with no session: the saved and nearby hosts in one list, big targets, nothing else but how a Mac
/// is being reached (`connectionProgress`). In a session (the cover's Hosts sheet), `leaveCurrent` ends it before
/// another Mac is dialed.
struct CoverHostList: View {
    let model: SessionModel
    /// A session is up (the cover's Hosts sheet): called before a dial, to end it first.
    var leaveCurrent: (() -> Void)?

    var body: some View {
        NavigationStack {
            List {
                if let notice = model.notice {
                    NoticeBanner(notice: notice, model: model)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
                if !model.directory.hosts.isEmpty {
                    Section("My Hosts") {
                        ForEach(model.directory.hosts, id: \.recordName) { record in
                            Button {
                                leaveCurrent?()
                                model.connect(to: record)
                            } label: {
                                Label(record.name, systemImage: "desktopcomputer")
                                    .frame(minHeight: 44)
                            }
                        }
                    }
                }
                Section("Nearby") {
                    if model.nearby.hosts.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Looking for Macs…").foregroundStyle(.secondary)
                        }
                    }
                    ForEach(model.nearby.hosts) { host in
                        Button {
                            leaveCurrent?()
                            model.choose(host)
                        } label: {
                            Label(host.name, systemImage: host.symbol)
                                .frame(minHeight: 44)
                        }
                    }
                }
            }
            .navigationTitle("Darko")
            .navigationBarTitleDisplayMode(.inline)
        }
        .connectionProgress(model)
        .accessibilityIdentifier("darko.coverHosts")
    }
}

extension View {
    /// "Key changed": a saved host's key differs from the one this device pinned for its address. Continuing
    /// replaces this device's pin with the saved one, on this device's confirmation only. Never over the app lock.
    func keyChangedAlert(model: SessionModel) -> some View {
        modifier(KeyChangedAlert(model: model))
    }
}

private struct KeyChangedAlert: ViewModifier {
    let model: SessionModel
    @Environment(\.appLocked) private var appLocked

    func body(content: Content) -> some View {
        content.alert("Key Changed", isPresented: Binding(get: { model.pinConflict != nil && !appLocked },
                                                          set: { if !$0, !appLocked { model.cancelKeyChange() } }),
                      presenting: model.pinConflict) { _ in
            Button("Cancel", role: .cancel) { model.cancelKeyChange() }
            Button("Use Saved Key", role: .destructive) { model.confirmKeyChange() }
        } message: { conflict in
            Text("“\(conflict.record.name)” is saved with a different key than the one this device trusts for "
                 + "\(conflict.address.host). That happens when a Mac’s identity is reset, and it’s also what someone "
                 + "listening in between would look like. Only continue if you know why it changed.")
        }
    }
}
