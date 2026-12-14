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
// Carbon Tiers 1–3: an address's kind is `RelayPathLabel.inferredKind` (Tailscale's IPv6 fd7a:115c:a1e0::/48 too, so
// it is never taken for the LAN and skipped on cellular); a row's IPv6 address with a port is bracketed; a Mac paired
// over Direct Wireless is saved with its key and no address (its Bonjour name is no address); no alert or sheet here
// shows over the app lock; the cover's list says when a Mac is asking its user or wants a sign-in, and in a session
// ends it before dialing another Mac.
import DarkoCore
import DarkoRelay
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

    /// The saved Macs as diagnostics: counts and the sync's state (`RedactedDiagnostics`, Copy Diagnostics (for AI)…).
    var diagnostics: RedactedDiagnostics.Directory { RedactedDiagnostics.Directory(backend: backend) }

    // MARK: Addresses

    /// The address a Connect tries first (a LAN one, then Tailscale, then MagicDNS); the dial goes on to the others
    /// (`SessionModel.connect(to:)`, `DirectoryDial`).
    static func preferredAddress(of record: HostRecordV1) -> HostAddress? {
        DirectoryDial.ordered(record.addrs, lastWorking: nil).first
    }

    /// The kind of a typed or discovered address (`RelayPathLabel.inferredKind`): Tailscale's 100.64/10 range and its
    /// IPv6 prefix fd7a:115c:a1e0::/48, a MagicDNS name, else the LAN.
    static func address(host: String, port: UInt16) -> HostAddress {
        HostAddress(kind: RelayPathLabel.inferredKind(forHost: host), host: host, port: port)
    }

    /// A saved Mac's row: its first address (an IPv6 one bracketed before a port other than 4433), and how many more.
    static func addressLine(_ record: HostRecordV1) -> String {
        guard let address = preferredAddress(of: record) else { return "No address" }
        return SessionModel.formatRecent(host: address.host, port: address.port)
            + (record.addrs.count > 1 ? " +\(record.addrs.count - 1)" : "")
    }

    // MARK: Edits

    /// A connection verified `fingerprint` at `address`: add the host, or add the address to it. Addresses compare
    /// by `pinKey` (trimmed, lower-cased host and port), as the Mac Viewer's. When other entries list this address
    /// under a different key, nothing is saved and they are returned (a "Key changed" for the person to look at;
    /// they are left alone), so two entries never claim one address. `address` nil: a Mac reached only over a nearby
    /// link (a Direct Wireless pairing), saved with its key and no address (its Bonjour name is no address).
    @discardableResult
    func recordConnection(fingerprint: String, name: String, address: HostAddress?, prefs: HostPrefs,
                          restoringRemoved: Bool = true) -> [HostRecordV1] {
        guard let backend else { return [] }
        let fp = HostRecordV1.canonicalFingerprint(fingerprint)
        let conflicts = address.map { address in
            backend.hosts.filter { $0.fp != fp && $0.addrs.contains { $0.pinKey == address.pinKey } }
        } ?? []
        guard conflicts.isEmpty else { return conflicts }
        // A Mac whose old key Forget Saved Key removed comes back under the key just proved, named and set up as it
        // was, with its other addresses (`ForgottenHosts`); this connection's own bookkeeping follows.
        if let address {
            _ = try? forgotten.restore(at: address, fingerprint: fp, in: backend, restoringRemoved: restoringRemoved)
        }
        let existing = backend.record(fingerprint: fp)
        if existing?.removed == true, !restoringRemoved { return [] }
        var record = existing
            ?? HostRecordV1(fp: fp, name: name.isEmpty ? (address?.host ?? "Mac") : name, editedAt: Date())
        var changed = false
        if record.removed {
            record.removed = false
            changed = true
        }
        if let address, !record.addrs.contains(address) {
            record.addrs.removeAll { $0.pinKey == address.pinKey }
            record.addrs.insert(address, at: 0)
            changed = true
        }
        if record.prefs != prefs {
            record.prefs = prefs
            changed = true
        }
        if existing == nil { changed = true }
        guard changed else { return [] }
        record.editedAt = HostRecordV1.quantized(Date())
        try? backend.save(record, restoringRemoved: restoringRemoved)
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

    // MARK: Forget Saved Key

    /// Saved Macs a Forget Saved Key removed, waiting for a session that proves their new key (`recordConnection`).
    @ObservationIgnored private var forgotten = ForgottenHosts()

    /// Forget Saved Key for `host:port`, which presented another key than `fingerprint`, the key its dial pinned
    /// (`SessionModel.forgetSavedKey`): every saved Mac under that key leaves My Hosts (a tombstone, on every device),
    /// with its saved Mac password and Auto-Unlock switch on this device. Its name, addresses and settings wait, in
    /// memory, for a session that proves a key at one of its addresses (`recordConnection`). Returns what was removed
    /// and the addresses whose pins the caller forgets (`ForgottenHostKey.pinsToForget`); nil without a directory.
    @discardableResult
    func forgetKey(_ fingerprint: String, host: String, port: UInt16) -> ForgottenHostKey? {
        guard let backend else { return nil }
        let result = try? forgotten.forgetKey(fingerprint, host: host, port: port, in: backend)
        for record in result?.removed ?? [] {
            AutoUnlockSetting.turnOff(fingerprint: record.fp, vault: passwordVault, defaults: passwordDefaults)
        }
        reload()
        return result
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
        .sheet(isPresented: Binding(get: { settingsFor != nil && !appLocked },
                                    set: { if !$0 { settingsFor = nil } })) {
            if let record = settingsFor { MacSettingsSheet(model: model, record: record) }
        }
        .onChange(of: appLocked) { _, locked in
            guard locked else { return }
            renaming = nil
            settingsFor = nil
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

/// The cover display with no session: the saved and nearby hosts in one list, big targets, nothing else. While a
/// Mac is being reached it says how (connecting, the code its user is asked to check, or the sign-in it wants).
/// In a session (the cover's Hosts sheet), `leaveCurrent` ends it before another Mac is dialed.
struct CoverHostList: View {
    @Bindable var model: SessionModel
    /// A session is up (the cover's Hosts sheet): called before a dial, to end it first.
    var leaveCurrent: (() -> Void)?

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
                if model.phase.isBusy { progress }
            }
            .navigationTitle("Darko")
            .navigationBarTitleDisplayMode(.inline)
        }
        .keyChangedAlert(model: model)
        .accessibilityIdentifier("darko.coverHosts")
    }

    private var reconnecting: Bool {
        if case .reconnecting = model.phase { true } else { false }
    }

    /// What the dial is doing: connecting, the Mac asking its user (with the code both screens show), or its sign-in.
    @ViewBuilder private var progress: some View {
        Section {
            switch model.phase {
            case let .awaitingApproval(code):
                Label("Waiting for “\(model.sessionName)” to allow this device", systemImage: "hand.raised")
                    .accessibilityIdentifier("darko.cover.awaitingApproval")
                Text("Check that the Mac shows the code \(code), then click Allow there.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text(code)
                    .font(.title2.monospaced().weight(.semibold))
                    .accessibilityLabel("Code \(code)")
            case .signingIn:
                Label("Sign in to “\(model.sessionName)”", systemImage: "person.badge.key")
                    .accessibilityIdentifier("darko.cover.signingIn")
                TextField("Mac account name", text: $model.signInUser)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .frame(minHeight: 44)
                SecureField("Password", text: $model.signInPassword)
                    .textContentType(.password)
                    .submitLabel(.go)
                    .onSubmit { model.signIn() }
                    .frame(minHeight: 44)
                if let error = model.signInError {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
                Button(model.signInBusy ? "Signing In…" : "Sign In") { model.signIn() }
                    .disabled(!model.canSignIn)
                    .frame(minHeight: 44)
            default:
                HStack(spacing: 10) {
                    ProgressView()
                    Text(reconnecting ? "Reconnecting to “\(model.sessionName)”…"
                                      : "Connecting to “\(model.sessionName)”…")
                }
                if let hint = model.connectHint {
                    Text(hint).font(.footnote).foregroundStyle(.secondary)
                }
            }
            Button("Cancel", role: .cancel) { model.cancel() }
                .frame(minHeight: 44)
        }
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
