// darko-display (MIT). My Hosts: the saved Macs (synced through iCloud in team-signed builds, on this device only
// otherwise), as the connect screen's section and the cover display's list, and the "Key Changed" confirmation.
import AppIntents
import DarkoCore
import DarkoDirect
import DarkoSync
import DuoDerived
import Foundation
import GlassActSession
import GlassActTransport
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
                Image(systemName: MacDeviceSymbol.symbol(name: record.name, addresses: record.addrs))
                    .font(.title2)
                    .symbolRenderingMode(.hierarchical)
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

/// Subtle press feedback for cover host cards without using `.glassEffect(.regular.interactive())` (which races
/// `.contextMenu` on iOS 27.2).
private struct CoverCardButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Compact, honest status pill inside a cover card (soft translucent fill — never glass inside glass).
private struct CoverStatusBadge: View {
    let badge: CoverHostCatalog.Badge
    @Environment(\.colorScheme) private var colorScheme

    private var greenText: Color {
        colorScheme == .dark ? .green : Color(red: 0.07, green: 0.48, blue: 0.21)
    }

    private var tealText: Color {
        colorScheme == .dark ? .teal : Color(red: 0.05, green: 0.45, blue: 0.52)
    }

    var body: some View {
        Group {
            switch badge {
            case .connected:
                Label("Connected", systemImage: "checkmark.circle.fill")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(greenText)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.green.opacity(colorScheme == .dark ? 0.18 : 0.14), in: .capsule)
            case .wired:
                Label("Wired", systemImage: "cable.connector")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tint)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.tint.opacity(0.15), in: .capsule)
            case .nearby:
                HStack(spacing: 4) {
                    Circle()
                        .fill(greenText)
                        .frame(width: 6, height: 6)
                    Text("Nearby")
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(greenText)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.green.opacity(colorScheme == .dark ? 0.18 : 0.14), in: .capsule)
            case .direct:
                Label("Direct", systemImage: "antenna.radiowaves.left.and.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(tealText)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.teal.opacity(colorScheme == .dark ? 0.18 : 0.14), in: .capsule)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    var accessibilityText: String {
        switch badge {
        case .connected: "Connected"
        case .wired: "Wired over USB"
        case .nearby: "Nearby"
        case .direct: "Direct Wireless"
        }
    }
}

/// Shared card layout for both saved Macs and unmatched Nearby / Direct Macs on the cover display.
private struct CoverMacCardLabel: View {
    let symbol: String
    let title: String
    let subtitle: String
    let badge: CoverHostCatalog.Badge?
    var showsChevron = true

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.title2)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.tint)
                .frame(width: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 4)
            if let badge {
                CoverStatusBadge(badge: badge)
            } else if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
        .contentShape(.rect(cornerRadius: 20))
    }
}

@MainActor
private enum CoverCatalogBuilder {
    static func build(for model: SessionModel, includeNearby: Bool) -> CoverHostCatalog {
        let nearbyEntries: [CoverNearbyEntry] = includeNearby
            ? model.nearby.hosts.map {
                CoverNearbyEntry(name: $0.name, host: $0.host, port: $0.port, isLaptop: $0.isLaptop,
                                 isWired: model.isWired($0))
            }
            : []
        let wiredFingerprints = Set(model.directory.hosts.filter { model.isWired($0) }.map(\.fp))
        var directFingerprints = Set<String>()
        if let rows = model.directLinks?.directRows {
            for row in rows {
                if case .saved(let fp) = row.match { directFingerprints.insert(fp) }
            }
        }
        return CoverHostCatalog.build(saved: model.directory.hosts,
                                      nearby: nearbyEntries,
                                      wiredFingerprints: wiredFingerprints,
                                      directFingerprints: directFingerprints,
                                      connectedFingerprint: model.connectedHostFingerprint)
    }

    static func subtitle(for row: CoverHostCatalog.SavedRow) -> String {
        let base = HostDirectoryModel.addressLine(row.record)
        guard row.hasDuplicateName else { return base }
        return "\(base) · \(shortKeyTail(row.record.fp))"
    }

    private static func shortKeyTail(_ fingerprint: String) -> String {
        let abbreviated = QUICIdentity.abbreviatedKeyString(fingerprint)
        if let tail = abbreviated.split(separator: "…").last, !tail.isEmpty {
            return "key …\(tail)"
        }
        return "key …\(fingerprint.suffix(6).uppercased())"
    }
}

/// The cover display with no session: compact Liquid Glass Mac cards over the app's edge-to-edge `Backdrop`,
/// deduplicated against live Bonjour/USB sightings, with orientation-aware margins clear of the hardware status strip.
/// Owns no `NavigationStack` and no `.connectionProgress` (applied at the root by `RootRouter`).
struct CoverHostList: View {
    let model: SessionModel
    @State private var stripOnRight = true
    @State private var sleeping: HostRecordV1?
    @State private var removing: HostRecordV1?
    @Environment(\.appLocked) private var appLocked

    private var leadingPadding: CGFloat { stripOnRight ? 14 : 6 }
    private var trailingPadding: CGFloat { stripOnRight ? 6 : 14 }

    var body: some View {
        let catalog = CoverCatalogBuilder.build(for: model, includeNearby: true)
        let nearbyByPinKey = Dictionary(model.nearby.hosts.map {
            (HostAddress(kind: .lan, host: $0.host, port: $0.port).pinKey, $0)
        }, uniquingKeysWith: { first, _ in first })

        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                if let problem = model.directory.syncProblem {
                    Label(problem, systemImage: "exclamationmark.icloud")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                }
                if !catalog.saved.isEmpty {
                    GlassEffectContainer(spacing: 8) {
                        VStack(spacing: 8) {
                            ForEach(catalog.saved) { row in
                                savedRowButton(row)
                            }
                        }
                    }
                }
                nearbySection(catalog: catalog, nearbyByPinKey: nearbyByPinKey)
                if !model.nearby.isBlocked, let links = model.directLinks {
                    directSection(links, savedFingerprints: Set(catalog.saved.map(\.record.fp)))
                }
            }
            .padding(.leading, leadingPadding)
            .padding(.trailing, trailingPadding)
            .padding(.top, 10)
            .padding(.bottom, 22)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let notice = model.notice {
                NoticeBanner(notice: notice, model: model)
                    .padding(.leading, leadingPadding)
                    .padding(.trailing, trailingPadding)
                    .padding(.top, 8)
            }
        }
        .background {
            ZStack {
                Backdrop()
                GeometryReader { proxy in
                    let onRight = proxy.safeAreaInsets.trailing >= proxy.safeAreaInsets.leading
                    Color.clear.onChange(of: onRight, initial: true) { _, new in
                        if stripOnRight != new { stripOnRight = new }
                    }
                }
            }
        }
        .alert("Put “\(sleeping.map(MacPower.name) ?? "")” to sleep?",
               isPresented: Binding(get: { sleeping != nil && !appLocked }, set: { if !$0 { sleeping = nil } }),
               presenting: sleeping) { record in
            Button("Cancel", role: .cancel) {}
            Button("Sleep", role: .destructive) {
                guard !appLocked else { return }
                send(.sleep, to: record)
            }
        } message: { _ in
            Text("You can’t wake it from here. Someone has to do that at the Mac.")
        }
        .alert("Remove “\(removing?.name ?? "")” from My Hosts?",
               isPresented: Binding(get: { removing != nil && !appLocked }, set: { if !$0 { removing = nil } }),
               presenting: removing) { record in
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) {
                guard !appLocked else { return }
                withAnimation { model.removeHost(record) }
            }
        } message: { _ in
            Text(model.directory.syncs
                 ? "It will be removed from My Hosts on all your devices signed in to iCloud, along with any saved password on this device."
                 : "This removes it and any saved password from this device.")
        }
        .onChange(of: appLocked) { _, locked in
            guard locked else { return }
            sleeping = nil
            removing = nil
        }
        .accessibilityIdentifier("darko.coverHosts")
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("Darko")
                .font(.system(.title, design: .rounded, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if model.directory.syncProblem != nil {
                Image(systemName: "exclamationmark.icloud")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
                    .accessibilityLabel("iCloud sync issue")
            } else if model.directory.syncs, !model.directory.hosts.isEmpty {
                Image(systemName: "icloud")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .accessibilityLabel("Synced with iCloud")
            }
        }
        .padding(.horizontal, 4)
    }

    private func savedRowButton(_ row: CoverHostCatalog.SavedRow) -> some View {
        let subtitle = CoverCatalogBuilder.subtitle(for: row)
        let badgeText = row.badge.map { CoverStatusBadge(badge: $0).accessibilityText }
        let labelText = [
            "Connect to \(row.record.name)",
            row.hasDuplicateName ? subtitle : nil,
            badgeText,
        ].compactMap { $0 }.joined(separator: ", ")

        return Button {
            model.connect(to: row.record)
        } label: {
            CoverMacCardLabel(symbol: row.symbol, title: row.record.name, subtitle: subtitle, badge: row.badge)
        }
        .buttonStyle(CoverCardButtonStyle())
        .contentShape(.contextMenuPreview, .rect(cornerRadius: 20))
        .contextMenu {
            Button("Lock", systemImage: "lock") {
                guard !appLocked else { return }
                send(.lock, to: row.record)
            }
            Button("Sleep…", systemImage: "moon") {
                guard !appLocked else { return }
                sleeping = row.record
            }
            Button("Remove from My Hosts…", systemImage: "trash", role: .destructive) {
                guard !appLocked else { return }
                removing = row.record
            }
        }
        .accessibilityLabel(labelText)
    }

    @ViewBuilder
    private func nearbySection(catalog: CoverHostCatalog, nearbyByPinKey: [String: NearbyHost]) -> some View {
        if model.nearby.isBlocked {
            VStack(alignment: .leading, spacing: 8) {
                Label("Local Network Is Off", systemImage: "wifi.exclamationmark")
                    .font(.subheadline.weight(.semibold))
                Text("Allow Darko to find Macs on this network in Settings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
                .buttonStyle(.glassProminent)
                .controlSize(.small)
                .padding(.top, 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .glassEffect(.regular, in: .rect(cornerRadius: 20))
        } else if !catalog.otherNearby.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(catalog.saved.isEmpty ? "Nearby" : "Other Macs Nearby")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)
                    .accessibilityAddTraits(.isHeader)
                GlassEffectContainer(spacing: 8) {
                    VStack(spacing: 8) {
                        ForEach(catalog.otherNearby) { entry in
                            if let host = nearbyByPinKey[entry.pinKey] {
                                Button { model.choose(host) } label: {
                                    CoverMacCardLabel(symbol: entry.symbol, title: entry.name, subtitle: entry.host,
                                                      badge: entry.isWired ? .wired : nil)
                                }
                                .buttonStyle(CoverCardButtonStyle())
                                .accessibilityLabel(entry.isWired
                                    ? "Connect to \(entry.name) over USB"
                                    : "Connect to \(entry.name)")
                            }
                        }
                    }
                }
            }
            .padding(.top, catalog.saved.isEmpty ? 0 : 4)
        } else if catalog.saved.isEmpty {
            HStack(spacing: 12) {
                ProgressView()
                VStack(alignment: .leading, spacing: 2) {
                    Text("Looking for Macs…").font(.headline)
                    Text("Open Darko Host on a Mac on this network.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .glassEffect(.regular, in: .rect(cornerRadius: 20))
        } else if model.nearby.hosts.isEmpty {
            HStack(spacing: 8) {
                ProgressView().controlSize(.mini)
                Text("Checking for nearby Macs…")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 4)
            .padding(.top, 2)
        }
    }

    @ViewBuilder
    private func directSection(_ links: DirectLinks, savedFingerprints: Set<String>) -> some View {
        let extraDirect = links.directRows.filter { row in
            switch row.match {
            case .pairing: true
            case .saved(let fp): !savedFingerprints.contains(HostRecordV1.canonicalFingerprint(fp))
            }
        }
        if !extraDirect.isEmpty {
            GlassEffectContainer(spacing: 8) {
                VStack(spacing: 8) {
                    ForEach(extraDirect) { row in
                        Button { model.choose(direct: row) } label: {
                            CoverMacCardLabel(symbol: "antenna.radiowaves.left.and.right", title: row.name,
                                              subtitle: ConnectScreen.directSubtitle(row), badge: .direct)
                        }
                        .buttonStyle(CoverCardButtonStyle())
                    }
                }
            }
        }
        if links.isBrowsingPeerToPeer, links.directRows.isEmpty {
            HStack(spacing: 8) {
                ProgressView().controlSize(.mini)
                Text("Searching nearby over Wi-Fi…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 4)
        } else if links.showSearchButton, !links.isBrowsingPeerToPeer {
            Button("Search Nearby", systemImage: "antenna.radiowaves.left.and.right") { model.searchNearby() }
                .buttonStyle(.glass)
                .controlSize(.regular)
                .frame(minHeight: 44)
        }
    }

    private func send(_ command: MacCommand, to record: HostRecordV1) {
        Task {
            let result = await MacPower.send(command, to: record, network: model.network)
            model.notice = .init(kind: result.done ? .info : .problem,
                                 title: command == .lock ? "Lock Mac" : "Sleep Mac", text: result.message)
        }
    }
}

/// The in-session cover sheet: one `NavigationStack`, one unified `ScrollView` over `Backdrop`. Shows the connected
/// Mac (and Send to Mac when offered) at top, other saved Macs under "Switch to", and Disconnect separated at the
/// bottom so routine switching never triggers an accidental disconnect.
struct CoverSessionSheet: View {
    let model: SessionModel
    @Binding var showing: Bool
    let onPickFileDrop: (FileDropPicker) -> Void
    @State private var stripOnRight = true

    private var leadingPadding: CGFloat { stripOnRight ? 14 : 6 }
    private var trailingPadding: CGFloat { stripOnRight ? 6 : 14 }

    var body: some View {
        let catalog = CoverCatalogBuilder.build(for: model, includeNearby: false)
        let activeName = catalog.current?.record.name ?? (model.sessionName.isEmpty ? "Mac" : model.sessionName)
        let activeSymbol = catalog.current?.symbol ?? MacDeviceSymbol.symbol(name: activeName)
        let activeSubtitle = catalog.current.map(CoverCatalogBuilder.subtitle(for:)) ?? "Active session"

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        CoverMacCardLabel(symbol: activeSymbol, title: activeName, subtitle: activeSubtitle,
                                          badge: .connected, showsChevron: false)
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel("Connected to \(activeName)")
                        if model.offersFileDrop {
                            FileDropMenu { picker in
                                onPickFileDrop(picker)
                                showing = false
                            }
                            .disabled(model.fileDrop.progress != nil)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .buttonStyle(.glass)
                        }
                    }

                    if !catalog.switchTargets.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Switch to")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.leading, 4)
                                .accessibilityAddTraits(.isHeader)
                            GlassEffectContainer(spacing: 8) {
                                VStack(spacing: 8) {
                                    ForEach(catalog.switchTargets) { row in
                                        let subtitle = CoverCatalogBuilder.subtitle(for: row)
                                        Button {
                                            showing = false
                                            model.endForSwitch()
                                            model.connect(to: row.record)
                                        } label: {
                                            CoverMacCardLabel(symbol: row.symbol, title: row.record.name,
                                                              subtitle: subtitle, badge: row.badge)
                                        }
                                        .buttonStyle(CoverCardButtonStyle())
                                        .accessibilityLabel("Switch to \(row.record.name)")
                                    }
                                }
                            }
                        }
                    }

                    Button(role: .destructive) {
                        showing = false
                        model.disconnect()
                    } label: {
                        Label("Disconnect from “\(activeName)”", systemImage: "xmark.circle")
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.glass)
                    .padding(.top, 10)
                }
                .padding(.leading, leadingPadding)
                .padding(.trailing, trailingPadding)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background {
                ZStack {
                    Backdrop()
                    GeometryReader { proxy in
                        let onRight = proxy.safeAreaInsets.trailing >= proxy.safeAreaInsets.leading
                        Color.clear.onChange(of: onRight, initial: true) { _, new in
                            if stripOnRight != new { stripOnRight = new }
                        }
                    }
                }
            }
            .navigationTitle("Hosts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { showing = false }
                }
            }
        }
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
