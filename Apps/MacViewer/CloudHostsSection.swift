// Darko Viewer: the host directory (UI blueprint §13) in the connect window. Hosts are saved once a session with
// them proves their key, and dialed pinned to that key, never trusting a new key on first use. A key that differs
// from this Mac's pin, or from the directory's, is shown as "Key Changed" and changes only once confirmed here.
// Synced through the user's private CloudKit database in team-signed builds (`DARKO_CLOUDKIT`), else kept on
// this Mac.

import AppKit
import DarkoSync
import Foundation
import GlassActTransport
import Observation
import Security
import SwiftUI

/// A session proved a key for an address that the directory holds under another key.
struct KeyConflict: Identifiable, Equatable {
    var address: HostAddress
    var savedName: String
    var savedFingerprint: String
    var presentedFingerprint: String
    var id: String { address.pinKey }
}

/// A directory host's address is pinned on this Mac to another key than the directory's.
struct PinConflict: Identifiable, Equatable {
    var record: HostRecordV1
    var address: HostAddress
    var localFingerprint: String
    var id: String { address.pinKey }
}

/// The host directory as the connect window shows it.
@MainActor
@Observable
final class HostDirectoryModel {
    private(set) var hosts: [HostRecordV1] = []
    /// Where the directory lives: "Synced with iCloud", "Saved on this Mac", or why sync is off.
    private(set) var syncStatus: String?
    private(set) var problem: String?
    /// Sessions whose key differs from the directory's for their address; the directory keeps its key meanwhile.
    private(set) var keyConflicts: [KeyConflict] = []
    /// A directory connect waiting for "Key Changed" to be confirmed.
    var pendingPinConflict: PinConflict?
    /// The "Key Changed" alert for a `keyConflicts` entry.
    var shownKeyConflict: KeyConflict?

    @ObservationIgnored private var backend: (any HostDirectoryBackend)?
    @ObservationIgnored private weak var app: (any ViewerAppControls)?
    @ObservationIgnored private var activeObserver: (any NSObjectProtocol)?

    init() {
        do {
            let store = HostDirectoryStore(url: try HostDirectoryStore.defaultURL())
            backend = try Self.makeBackend(store: store)
        } catch {
            problem = "Your Macs couldn’t be read: \(error.localizedDescription)"
        }
        backend?.onChange = { [weak self] in self?.reload() }
        reload()
    }

    /// At launch: the app to dial through, and sync.
    func start(app: any ViewerAppControls) {
        self.app = app
        guard backend != nil else { return }
        Task { [weak self] in
            await self?.backend?.start()
            self?.reload()
        }
        #if DARKO_CLOUDKIT
        if backend is CloudHostDirectory {
            // CKSyncEngine's pushes; and a look for changes whenever the Viewer comes forward.
            NSApplication.shared.registerForRemoteNotifications()
            activeObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.fetchNow() }
            }
        }
        #endif
    }

    private func reload() {
        hosts = backend?.hosts ?? []
        #if DARKO_CLOUDKIT
        if let cloud = backend as? CloudHostDirectory {
            syncStatus = Self.describe(cloud.status)
            return
        }
        #endif
        syncStatus = backend == nil ? nil : "Saved on this Mac"
    }

    // MARK: Backends

    private static func makeBackend(store: HostDirectoryStore) throws -> any HostDirectoryBackend {
        #if DARKO_CLOUDKIT
        // A build without the iCloud entitlement would stop at CloudKit's first call: keep it local then.
        if let container = iCloudContainer() {
            return try CloudHostDirectory(containerIdentifier: container, store: store)
        }
        #endif
        return try LocalHostDirectory(store: store)
    }

    #if DARKO_CLOUDKIT
    /// The CloudKit container this build is entitled to (`iCloud.$(DARKO_BUNDLE_PREFIX)`).
    private static func iCloudContainer() -> String? {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(
                  task, "com.apple.developer.icloud-container-identifiers" as CFString, nil),
              let containers = value as? [String] else { return nil }
        return containers.first
    }

    private func fetchNow() {
        guard let cloud = backend as? CloudHostDirectory else { return }
        Task { await cloud.fetchNow() }
    }

    private static func describe(_ status: CloudHostDirectory.Status) -> String {
        switch status {
        case .off: "iCloud sync is off"
        case .checking: "Checking iCloud…"
        case .on: "Synced with iCloud"
        case .signedOut: "Sign in to iCloud to sync"
        case .notNow(let why): why
        }
    }
    #endif

    // MARK: Saving

    /// A session's key was proved (its TLS handshake and HELLO): the Host goes into the directory under that key,
    /// with this address. An address the directory holds under another key is left as it is, as a `KeyConflict`.
    func sessionVerified(host: String, port: UInt16, fingerprint: String) {
        let fp = HostRecordV1.canonicalFingerprint(fingerprint)
        guard let backend, fp.count == 64, fp.allSatisfy(\.isHexDigit) else { return }
        let address = HostAddress(kind: Self.kind(of: host), host: host, port: port)
        if let other = backend.hosts.first(where: { $0.fp != fp && $0.addrs.contains { $0.pinKey == address.pinKey } }) {
            let conflict = KeyConflict(address: address, savedName: other.name, savedFingerprint: other.fp,
                                       presentedFingerprint: fp)
            keyConflicts.removeAll { $0.id == conflict.id }
            keyConflicts.append(conflict)
            return
        }
        keyConflicts.removeAll { $0.id == address.pinKey }
        save(address: address, fingerprint: fp, name: nil)
    }

    /// "Key Changed" confirmed: the address moves to the presented key (keeping the saved name); a record left with
    /// no address is removed everywhere.
    func acceptPresentedKey(_ conflict: KeyConflict) {
        guard let backend else { return }
        let now = Date()
        do {
            for var other in backend.hosts where other.fp != conflict.presentedFingerprint
                && other.addrs.contains(where: { $0.pinKey == conflict.id }) {
                other.addrs.removeAll { $0.pinKey == conflict.id }
                if other.addrs.isEmpty {
                    try backend.remove(fingerprint: other.fp, at: now)
                } else {
                    other.editedAt = HostRecordV1.quantized(now)
                    try backend.save(other)
                }
            }
        } catch {
            problem = "Couldn’t update your Macs: \(error.localizedDescription)"
        }
        keyConflicts.removeAll { $0.id == conflict.id }
        save(address: conflict.address, fingerprint: conflict.presentedFingerprint, name: conflict.savedName)
    }

    func keepSavedKey(_ conflict: KeyConflict) {
        keyConflicts.removeAll { $0.id == conflict.id }
    }

    func keyConflict(for record: HostRecordV1) -> KeyConflict? {
        keyConflicts.first { $0.savedFingerprint == record.fp }
    }

    func remove(_ record: HostRecordV1) {
        do {
            try backend?.remove(fingerprint: record.fp, at: Date())
        } catch {
            problem = "Couldn’t remove “\(record.name)”: \(error.localizedDescription)"
        }
        keyConflicts.removeAll { $0.savedFingerprint == record.fp }
    }

    private func save(address: HostAddress, fingerprint fp: String, name: String?) {
        guard let backend else { return }
        let existing = backend.record(fingerprint: fp)
        if let existing, existing.addrs.contains(where: { $0.pinKey == address.pinKey }), name == nil { return }
        let addrs = (existing?.addrs ?? []).filter { $0.pinKey != address.pinKey } + [address]
        let record = HostRecordV1(fp: fp, name: name ?? existing?.name ?? Self.defaultName(for: address.host),
                                  addrs: addrs, prefs: existing?.prefs ?? .empty, editedAt: Date())
        do {
            try backend.save(record)
            problem = nil
        } catch {
            problem = "Couldn’t save “\(record.name)”: \(error.localizedDescription)"
        }
    }

    // MARK: Connecting

    /// Dials a directory host pinned to its key. An address with no pin here takes the directory's; one pinned
    /// here to another key waits for "Key Changed" to be confirmed.
    func connect(_ record: HostRecordV1, via address: HostAddress) {
        guard let app else { return }
        let local = app.knownHosts.fingerprint(host: address.host, port: address.port)
        switch HostDirectoryRules.checkPin(localFingerprint: local, directoryFingerprint: record.fp) {
        case .matches:
            dial(record, via: address)
        case .newHost:
            try? app.knownHosts.remember(host: address.host, port: address.port, fingerprint: record.fp)
            dial(record, via: address)
        case .keyChanged(let localFP, _):
            pendingPinConflict = PinConflict(record: record, address: address, localFingerprint: localFP)
        }
    }

    /// "Key Changed" confirmed for a directory connect: this Mac's pin becomes the directory's key.
    func useDirectoryKey(_ conflict: PinConflict) {
        guard let app else { return }
        do {
            try app.knownHosts.remember(host: conflict.address.host, port: conflict.address.port,
                                        fingerprint: conflict.record.fp)
        } catch {
            problem = "Couldn’t save the key for \(conflict.address.host): \(error.localizedDescription)"
            return
        }
        dial(conflict.record, via: conflict.address)
    }

    private func dial(_ record: HostRecordV1, via address: HostAddress) {
        app?.connect(host: address.host, port: address.port, fingerprint: record.fp, name: record.name)
    }

    // MARK: Naming

    static func kind(of host: String) -> HostAddress.Kind {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if h.hasSuffix(".ts.net") { return .magicDNS }
        if h.hasPrefix("fd7a:115c:a1e0:") { return .tailscale }   // Tailscale's IPv6 range
        let octets = h.split(separator: ".").compactMap { UInt8($0) }
        if octets.count == 4, octets[0] == 100, (64 ... 127).contains(octets[1]) { return .tailscale } // 100.64/10
        return .lan
    }

    /// "studio.local" → "studio", "studio.tailnet.ts.net" → "studio"; an IP address stays as it is.
    static func defaultName(for host: String) -> String {
        let h = host.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if h.contains(":") || h.split(separator: ".").allSatisfy({ UInt8($0) != nil }) { return h }
        return h.split(separator: ".").first.map(String.init) ?? h
    }
}

// MARK: - View

/// "Your Macs" in the connect window, below Nearby: hidden until a Mac has been saved.
struct CloudHostsSection: View {
    @Bindable var model: HostDirectoryModel
    @State private var removing: HostRecordV1?

    var body: some View {
        if !model.hosts.isEmpty || model.problem != nil {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    SectionLabel("Your Macs")
                    Spacer()
                    if let status = model.syncStatus {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if !model.hosts.isEmpty {
                    Card {
                        ForEach(Array(model.hosts.enumerated()), id: \.element.recordName) { index, record in
                            if index > 0 { Divider().padding(.leading, 50) }
                            DirectoryRow(record: record, conflict: model.keyConflict(for: record),
                                         onConnect: { model.connect(record, via: $0) },
                                         onShowConflict: { model.shownKeyConflict = $0 },
                                         onRemove: { removing = record })
                        }
                    }
                }
                if let problem = model.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .alert(pinConflictTitle, isPresented: isPresented(\.pendingPinConflict),
                   presenting: model.pendingPinConflict) { conflict in
                Button("Cancel", role: .cancel) {}
                Button("Use Saved Key and Connect", role: .destructive) { model.useDirectoryKey(conflict) }
            } message: { conflict in
                Text(Self.pinConflictMessage(conflict))
            }
            .alert(keyConflictTitle, isPresented: isPresented(\.shownKeyConflict),
                   presenting: model.shownKeyConflict) { conflict in
                Button("Keep Saved Key", role: .cancel) { model.keepSavedKey(conflict) }
                Button("Save New Key", role: .destructive) { model.acceptPresentedKey(conflict) }
            } message: { conflict in
                Text(Self.keyConflictMessage(conflict))
            }
            .confirmationDialog(removing.map { "Remove “\($0.name)” from Your Macs?" } ?? "",
                                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                                presenting: removing) { record in
                Button("Remove", role: .destructive) { model.remove(record) }
            } message: { _ in
                Text("It’s removed on every device that syncs Your Macs. Its key stays remembered on this Mac.")
            }
        }
    }

    private var pinConflictTitle: String {
        model.pendingPinConflict.map { "“\($0.record.name)” Key Changed" } ?? "Key Changed"
    }

    private var keyConflictTitle: String {
        model.shownKeyConflict.map { "“\($0.savedName)” Key Changed" } ?? "Key Changed"
    }

    private func isPresented<T>(_ path: ReferenceWritableKeyPath<HostDirectoryModel, T?>) -> Binding<Bool> {
        Binding(get: { model[keyPath: path] != nil }, set: { if !$0 { model[keyPath: path] = nil } })
    }

    static func pinConflictMessage(_ c: PinConflict) -> String {
        """
        This Mac remembers a different key for \(c.address.host) than the one saved for “\(c.record.name)” in \
        Your Macs.

        Remembered here: \(QUICIdentity.abbreviatedKeyString(c.localFingerprint))
        Saved in Your Macs: \(QUICIdentity.abbreviatedKeyString(c.record.fp))

        This happens when the host’s identity was reset, and it’s also exactly what someone listening in \
        between would look like. Only continue if you know why it changed.
        """
    }

    static func keyConflictMessage(_ c: KeyConflict) -> String {
        """
        \(c.address.host) presented a different key than the one saved for “\(c.savedName)” in Your Macs, which \
        keeps the saved key until you confirm the new one.

        Saved: \(QUICIdentity.abbreviatedKeyString(c.savedFingerprint))
        Presented: \(QUICIdentity.abbreviatedKeyString(c.presentedFingerprint))

        Only save the new key if you know why the host’s identity changed.
        """
    }
}

/// One saved Mac: double-click or Connect dials its first address; the context menu offers the others.
private struct DirectoryRow: View {
    let record: HostRecordV1
    let conflict: KeyConflict?
    let onConnect: (HostAddress) -> Void
    let onShowConflict: (KeyConflict) -> Void
    let onRemove: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 20))
                .foregroundStyle(.secondary)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(record.name)
                    .fontWeight(.medium)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if let conflict {
                Button {
                    onShowConflict(conflict)
                } label: {
                    Label("Key Changed", systemImage: "exclamationmark.shield.fill")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.orange)
            }
            Button("Connect", action: connect)
                .disabled(record.addrs.isEmpty)
        }
        .padding(.horizontal, 12)
        .frame(height: 48)
        .background(hovering ? Color.primary.opacity(0.04) : .clear)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(count: 2, perform: connect)
        .contextMenu {
            ForEach(record.addrs, id: \.self) { address in
                Button("Connect via \(address.host)") { onConnect(address) }
            }
            Divider()
            Button("Remove from Your Macs…", role: .destructive, action: onRemove)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: "Connect", connect)
    }

    private var subtitle: String {
        let more = record.addrs.count > 1 ? " +\(record.addrs.count - 1)" : ""
        let address = record.addrs.first.map { "\($0.host)\(more) · " } ?? ""
        return address + "key " + QUICIdentity.abbreviatedKeyString(record.fp)
    }

    private func connect() {
        if let address = record.addrs.first { onConnect(address) }
    }
}
