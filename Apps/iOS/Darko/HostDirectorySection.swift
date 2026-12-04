// darko-display (MIT). The host directory in the app (UI blueprint §13): `CloudHostDirectory` (DarkoSync, CKSyncEngine
// in the user's private database) in team-signed builds, which carry the iCloud entitlement and `DARKO_CLOUDKIT`;
// `LocalHostDirectory` (this device only) in unsigned and Simulator builds. A directory entry always connects with its
// pinned key (never trust on first use), at each of its saved addresses in turn (LAN, Tailscale, MagicDNS: the one
// that last worked first, `DirectoryDial`); a different key pinned on this device is "Key changed", confirmed here and
// never re-pinned by itself, and a session verifying an address another entry holds under another key (compared by
// `pinKey`, as the Mac Viewer) is never saved over it. Syncing starts at the first unlock and fetches on every
// unlocked return (`fetchNow`). The connect screen's section, the cover display's list, and the confirmation alert.
// M2: each saved Mac's Settings… (`MacSettingsSheet`: Unlock Automatically, the Zero-VPN relay for it); removing a Mac
// deletes its saved Mac password too.
import DarkoSync
import DuoDerived
import Foundation
import GlassActSession
import Observation
import SwiftUI

/// The directory's hosts for SwiftUI, over whichever backend this build has.
@MainActor @Observable
final class HostDirectoryModel {
    private(set) var hosts: [HostRecordV1] = []
    /// iCloud's state in words (nil: a local directory, or iCloud is fine).
    private(set) var syncProblem: String?
    /// The directory is synced through iCloud.
    let syncs: Bool
    @ObservationIgnored private var backend: (any HostDirectoryBackend)?
    /// Syncing has started (at the first unlock: `SessionModel` never starts it behind the app lock).
    @ObservationIgnored private(set) var started = false
    /// A start or an iCloud look is under way (another one now would only repeat it).
    @ObservationIgnored private var syncing = false
    /// Where Mac passwords are kept, and their switches: a removed Mac's go with it (`AutoUnlockSetting.turnOff`).
    @ObservationIgnored var passwordVault: any MacPasswordKeeping = MacPasswordVault.shared
    @ObservationIgnored var passwordDefaults: UserDefaults = .standard

    init(backend: (any HostDirectoryBackend)?, syncs: Bool = false, problem: String? = nil) {
        self.backend = backend
        self.syncs = syncs
        syncProblem = problem
        hosts = backend?.hosts ?? []
        backend?.onChange = { [weak self] in self?.reload() }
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

    private func reload() { hosts = backend?.hosts ?? [] }

    // MARK: Addresses

    /// The address a Connect tries first (a LAN one, then Tailscale, then MagicDNS); the dial goes on to the others
    /// (`SessionModel.connect(to:)`, `DirectoryDial`).
    static func preferredAddress(of record: HostRecordV1) -> HostAddress? {
        DirectoryDial.ordered(record.addrs, lastWorking: nil).first
    }

    /// The kind of a typed or discovered address: Tailscale's 100.64/10 range, a MagicDNS name, else the LAN.
    static func address(host: String, port: UInt16) -> HostAddress {
        let h = host.lowercased()
        let kind: HostAddress.Kind
        if h.hasSuffix(".ts.net") {
            kind = .magicDNS
        } else if let second = Self.tailscaleSecondOctet(h), (64...127).contains(second) {
            kind = .tailscale
        } else {
            kind = .lan
        }
        return HostAddress(kind: kind, host: host, port: port)
    }

    private static func tailscaleSecondOctet(_ h: String) -> Int? {
        let parts = h.split(separator: ".")
        guard parts.count == 4, parts[0] == "100" else { return nil }
        return Int(parts[1])
    }

    // MARK: Edits

    /// A connection verified `fingerprint` at `address`: add the host, or add the address to it. Addresses compare
    /// by `pinKey` (trimmed, lower-cased host and port), as the Mac Viewer's. When other entries list this address
    /// under a different key, nothing is saved and they are returned (a "Key changed" for the person to look at;
    /// they are left alone), so two entries never claim one address.
    @discardableResult
    func recordConnection(fingerprint: String, name: String, address: HostAddress, prefs: HostPrefs) -> [HostRecordV1] {
        guard let backend else { return [] }
        let fp = HostRecordV1.canonicalFingerprint(fingerprint)
        let conflicts = backend.hosts.filter {
            $0.fp != fp && $0.addrs.contains { $0.pinKey == address.pinKey }
        }
        guard conflicts.isEmpty else { return conflicts }
        var record = backend.record(fingerprint: fp)
            ?? HostRecordV1(fp: fp, name: name.isEmpty ? address.host : name, editedAt: Date())
        if record.removed { record.removed = false }
        var changed = false
        if !record.addrs.contains(address) {
            record.addrs.removeAll { $0.pinKey == address.pinKey }
            record.addrs.insert(address, at: 0)
            changed = true
        }
        if record.prefs != prefs {
            record.prefs = prefs
            changed = true
        }
        if backend.record(fingerprint: fp) == nil { changed = true }
        guard changed else { return [] }
        record.editedAt = HostRecordV1.quantized(Date())
        try? backend.save(record)
        reload()
        return []
    }

    func rename(_ record: HostRecordV1, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let backend, !trimmed.isEmpty, trimmed != record.name else { return }
        var r = record
        r.name = trimmed
        r.editedAt = HostRecordV1.quantized(Date())
        try? backend.save(r)
        reload()
    }

    /// Removes the Mac, and its saved Mac password and Auto-Unlock switch on this device.
    func remove(_ record: HostRecordV1) {
        try? backend?.remove(fingerprint: record.fp, at: Date())
        AutoUnlockSetting.turnOff(fingerprint: record.fp, vault: passwordVault, defaults: passwordDefaults)
        reload()
    }

    /// The Zero-VPN relay for one Mac (`HostRecordV1.relay`, synced with it): `enabled` false turns it off for
    /// this Mac (nil: on, the default), `url` its own signaling server (nil: this device's). No override at all
    /// leaves the record without `relay`, as an M1 record.
    func setRelay(for fingerprint: String, enabled: Bool?, url: String?) {
        let fp = HostRecordV1.canonicalFingerprint(fingerprint)
        guard let backend, var record = backend.record(fingerprint: fp) else { return }
        var relay = record.relay ?? RelayConfig()
        relay.enabled = enabled
        relay.url = url
        let new: RelayConfig? = relay.url == nil && relay.room == nil && relay.enabled == nil ? nil : relay
        guard new != record.relay else { return }
        record.relay = new
        record.editedAt = HostRecordV1.quantized(Date())
        try? backend.save(record)
        reload()
    }

    /// The Privacy Curtain goes up on this Mac as this device connects to it (M3: `HostRecordV1.curtainOnConnect`,
    /// synced; off leaves the record without it, as an M2 record).
    func setCurtainOnConnect(for fingerprint: String, _ on: Bool) {
        let fp = HostRecordV1.canonicalFingerprint(fingerprint)
        guard let backend, var record = backend.record(fingerprint: fp) else { return }
        let new: Bool? = on ? true : nil
        guard new != record.curtainOnConnect else { return }
        record.curtainOnConnect = new
        record.editedAt = HostRecordV1.quantized(Date())
        try? backend.save(record)
        reload()
    }
}

// MARK: - Views

/// "My Hosts" on the connect screen.
struct HostDirectorySection: View {
    let model: SessionModel
    @State private var renaming: HostRecordV1?
    @State private var newName = ""
    @State private var settingsFor: HostRecordV1?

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
                                .contextMenu {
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
        .alert("Rename Host", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) { renaming = nil }
            Button("Rename") {
                if let r = renaming { directory.rename(r, to: newName) }
                renaming = nil
            }
        }
        .sheet(isPresented: Binding(get: { settingsFor != nil }, set: { if !$0 { settingsFor = nil } })) {
            if let record = settingsFor { MacSettingsSheet(model: model, record: record) }
        }
        .accessibilityIdentifier("darko.hostDirectory")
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
                    Text(HostDirectoryModel.preferredAddress(of: record).map { address in
                        (address.port == 4433 ? address.host : "\(address.host):\(address.port)")
                            + (record.addrs.count > 1 ? " +\(record.addrs.count - 1)" : "")
                    } ?? "No address")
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
            .contentShape(.rect(cornerRadius: 22))
        }
        .buttonStyle(.plain)
        // Not `.interactive()`: on iOS 27.2 the interactive glass's touch-down animation races the row's
        // `.contextMenu` as it opens; SwiftUI updates the menu mid-presentation and UIKit aborts the app
        // ("UICollectionView dataSource is not set"). The plain button keeps its own highlight.
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
        .accessibilityLabel("Connect to \(record.name)")
    }
}

/// The cover display with no session: the saved and nearby hosts in one list, big targets, nothing else.
struct CoverHostList: View {
    let model: SessionModel

    var body: some View {
        NavigationStack {
            List {
                if let notice = model.notice {
                    Section {
                        Label(notice.title, systemImage: "exclamationmark.triangle.fill")
                        Text(notice.text).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if !model.directory.hosts.isEmpty {
                    Section("My Hosts") {
                        ForEach(model.directory.hosts, id: \.recordName) { record in
                            Button { model.connect(to: record) } label: {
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
                        Button { model.choose(host) } label: {
                            Label(host.name, systemImage: host.symbol)
                                .frame(minHeight: 44)
                        }
                    }
                }
                if model.phase.isBusy {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Connecting to “\(model.sessionName)”…")
                            Spacer()
                            Button("Cancel") { model.cancel() }
                                .frame(minHeight: 44)
                        }
                    }
                }
            }
            .navigationTitle("Darko")
            .navigationBarTitleDisplayMode(.inline)
        }
        .keyChangedAlert(model: model)
        .accessibilityIdentifier("darko.coverHosts")
    }
}

extension View {
    /// "Key changed": a saved host's key differs from the one this device pinned for its address. Continuing
    /// replaces this device's pin with the saved one, on this device's confirmation only.
    func keyChangedAlert(model: SessionModel) -> some View {
        alert("Key Changed", isPresented: Binding(get: { model.pinConflict != nil },
                                                  set: { if !$0 { model.cancelKeyChange() } }),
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
