// Darko Viewer: the host directory (UI blueprint §13) in the connect window. Hosts are saved once a session with
// them proves their key, and dialed pinned to that key, never trusting a new key on first use. A key that differs
// from this Mac's pin, or from the directory's, is shown as "Key Changed" and changes only once confirmed here.
// Connect tries every saved address (LAN, Tailscale, MagicDNS; the one that last worked here first): each is asked
// at once, pinned to the key, and the first that answers is dialed (an address ahead of it gets a 200 ms Happy
// Eyeballs grace), so a Mac saved at home is reachable away from it. With the Zero-VPN relay on, an ICE session
// pre-warms over the relay meanwhile and carries the session when no address answers (`ConnectionPathSelector`).
// For a Mac reached over Direct Wireless before, or once the user chose Search Nearby, a peer-to-peer Wi-Fi (AWDL)
// link is looked for between the LAN and the other addresses (`DirectLinks`; the Mac Host advertises it only while
// idle and only with Direct Wireless on). Auto-Unlock and "Curtain Screen While Connected" are set per Mac from the
// context menu (`AutoUnlockSheet`; `HostRecordV1.curtainOnConnect`, synced with the record).
// A Connect for a typed address that is plainly one saved Mac runs that Mac's race too, the typed address among its
// addresses and its fallback (`connectTyped`, Wave 10B-2): a saved endpoint always pinned to the Mac's key, a name
// only once the typed endpoint proved it holds that key; a newer Connect or Cancel ends the probe for an older one.
// Synced through the user's private CloudKit database in team-signed builds (`DARKO_CLOUDKIT`), else kept on
// this Mac. The Viewer owns the directory while it runs (`directory.lock`) and hands it to the fleet command line on
// request (`DirectoryHandoffCoordinator`), taking the command line's edits back from the file.

import AppKit
import DarkoCore
import DarkoDirect
import DarkoRelay
import DarkoSync
import DuoDerived
import Foundation
import GlassActSession
import GlassActTransport
import GlassActWire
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
    /// "Auto-Unlock…" is open for this saved Mac.
    var autoUnlockRecord: HostRecordV1?
    /// Bumped when a Mac's Auto-Unlock may have changed (the rows read it from the defaults).
    private(set) var autoUnlockRevision = 0

    @ObservationIgnored private var backend: (any HostDirectoryBackend)?
    /// The owner lock and the fleet command line's handoff (nil without a directory).
    @ObservationIgnored private var handoff: DirectoryHandoffCoordinator?
    /// After every reload (the fleet status file).
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored private weak var app: (any ViewerAppControls)?
    @ObservationIgnored private var activeObserver: (any NSObjectProtocol)?

    init() {
        // Direct Wireless only: the peer-to-peer browse runs while not connected, when the user searches nearby or a
        // Connect reaches the step for a Mac reached that way before (`NearbyPolicy`). Its always-on network browse
        // (`start()`, the USB step) is never started: a Mac-to-Mac cable is already LAN.
        links = DirectLinks()
        pathDial = ViewerPathDial(links: links)
        var store: HostDirectoryStore?
        do {
            let made = HostDirectoryStore(url: try HostDirectoryStore.defaultURL())
            backend = try Self.makeBackend(store: made)
            store = made
        } catch {
            problem = "Your Macs couldn’t be read: \(error.localizedDescription)"
        }
        backend?.onChange = { [weak self] in self?.reload() }
        if let store, let backend {
            handoff = DirectoryHandoffCoordinator(store: store, backend: backend) { [weak self] in self?.reload() }
        }
        reload()
    }

    /// At launch: the app to dial through, and sync once this Viewer holds the directory (`directory.lock`).
    func start(app: any ViewerAppControls) {
        self.app = app
        guard let handoff else { return }
        Task { [weak self] in
            await handoff.start(app: app)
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

    /// The saved Macs as diagnostics: counts and the sync's state (`RedactedDiagnostics`).
    var diagnostics: RedactedDiagnostics.Directory { RedactedDiagnostics.Directory(backend: backend) }

    private func reload() {
        defer { onChange?() }
        if problem == Self.busyProblem, !directoryBusy { problem = nil }
        hosts = backend?.hosts ?? []
        links.savedHosts = hosts // Direct Wireless tags verify against the saved keys
        #if DARKO_CLOUDKIT
        if let cloud = backend as? CloudHostDirectory {
            syncStatus = Self.describe(cloud.status)
            return
        }
        #endif
        syncStatus = backend == nil ? nil : "Saved on this Mac"
    }

    // MARK: Backends

    /// This build's backend for `store`: CloudKit when entitled, else this Mac's file (also the fleet command line's).
    static func makeBackend(store: HostDirectoryStore) throws -> any HostDirectoryBackend {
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
    static func iCloudContainer() -> String? {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(
                  task, "com.apple.developer.icloud-container-identifiers" as CFString, nil),
              let containers = value as? [String] else { return nil }
        return containers.first
    }

    /// Not while the fleet command line holds the directory: a stopped engine's fetch would start syncing again.
    private func fetchNow() {
        guard let cloud = backend as? CloudHostDirectory, handoff?.ownsDirectory == true else { return }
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

    /// The fleet command line holds the directory (`DirectoryHandoffCoordinator.ownsDirectory`): the backend's copy is
    /// from before its edits, so nothing is written until the Viewer has the file back and has reloaded it.
    private var directoryBusy: Bool { handoff.map { !$0.ownsDirectory } ?? false }
    private static let busyProblem = "Your Macs are being updated from the command line. Try again in a moment."

    /// A change the user asked for may be written now; when not (`directoryBusy`), says so.
    private func mayEditDirectory() -> Bool {
        guard directoryBusy else { return true }
        problem = Self.busyProblem
        return false
    }

    /// A session's key was proved (its TLS handshake and HELLO): the Host goes into the directory under that key,
    /// with this address. An address the directory holds under another key is left as it is, as a `KeyConflict`.
    /// Bookkeeping, not an edit: skipped while the command line holds the directory, and it never brings back a Mac
    /// that was removed (the command line's `hosts remove` among them) (`restoringRemoved: false`).
    func sessionVerified(host: String, port: UInt16, fingerprint: String) {
        let fp = HostRecordV1.canonicalFingerprint(fingerprint)
        guard let backend, fp.count == 64, fp.allSatisfy(\.isHexDigit) else { return }
        guard !directoryBusy else {
            SessionLog.shared.write("directory",
                                    "skipped saving host_fp=\(fp.prefix(16)): the fleet command line holds it")
            return
        }
        let address = HostAddress(kind: Self.kind(of: host), host: host, port: port)
        if let other = backend.hosts.first(where: { $0.fp != fp && $0.addrs.contains { $0.pinKey == address.pinKey } }) {
            let conflict = KeyConflict(address: address, savedName: other.name, savedFingerprint: other.fp,
                                       presentedFingerprint: fp)
            keyConflicts.removeAll { $0.id == conflict.id }
            keyConflicts.append(conflict)
            return
        }
        keyConflicts.removeAll { $0.id == address.pinKey }
        rememberWorkingAddress(address, fingerprint: fp)
        // A Mac whose old key Forget Saved Key removed comes back under the key just proved, named and set up as it
        // was, with its other addresses (`ForgottenHosts`); `save` then finds the address already there.
        do {
            if let restored = try forgotten.restore(at: address, fingerprint: fp, in: backend,
                                                    restoringRemoved: false) {
                SessionLog.shared.write("forget_key", "restored host_fp=\(fp.prefix(16)) addrs=\(restored.addrs.count)")
            }
        } catch {
            problem = "Couldn’t save the Mac’s new key: \(error.localizedDescription)"
        }
        save(address: address, fingerprint: fp, name: nil, restoringRemoved: false)
    }

    // MARK: Forget Saved Key

    /// Saved Macs a Forget Saved Key removed, waiting for a session that proves their new key (`sessionVerified`).
    @ObservationIgnored private var forgotten = ForgottenHosts()

    /// Forget Saved Key, in the Viewer's key-changed alert for `host:port` and the key its dial pinned
    /// (`ViewerExtension.hostKeyForgotten`; the Viewer has forgotten that address's pin). Every saved Mac under that
    /// key leaves Your Macs (a tombstone, on every device), and so do each of its addresses' pins that still hold the
    /// key, its saved Mac password, the address that last worked and any "Key Changed" waiting on it. Its name,
    /// addresses and settings wait, in memory, for a session that proves a key at one of those addresses. Before, the
    /// row (or a typed Connect that matched it) seeded the old key back and met the same alert again.
    func hostKeyForgotten(host: String, port: UInt16, fingerprint: String) {
        cancelProbe()
        guard let backend, mayEditDirectory() else { return }
        let result: ForgottenHostKey
        do {
            result = try forgotten.forgetKey(fingerprint, host: host, port: port, in: backend)
        } catch {
            problem = "Couldn’t remove the Mac’s old key from Your Macs: \(error.localizedDescription)"
            return
        }
        var pins = 0
        if let knownHosts = app?.knownHosts {
            for address in result.pinsToForget(localPin: { knownHosts.fingerprint(host: $0.host, port: $0.port) }) {
                if (try? knownHosts.forget(host: address.host, port: address.port)) != nil { pins += 1 }
            }
        }
        let fp = result.fingerprint
        keyConflicts.removeAll { $0.savedFingerprint == fp }
        if shownKeyConflict?.savedFingerprint == fp { shownKeyConflict = nil }
        if pendingPinConflict?.record.fp == fp { pendingPinConflict = nil }
        if autoUnlockRecord?.fp == fp { autoUnlockRecord = nil }
        // Its saved Mac password belongs to a key nothing is dialed with any more.
        AutoUnlockSetting.turnOff(fingerprint: fp, vault: MacPasswordVault.shared)
        autoUnlockRevision += 1
        forgetWorkingAddress(fingerprint: fp)
        SessionLog.shared.write("forget_key", "host_fp=\(fp.prefix(16)) removed=\(result.removed.count) pins=\(pins)")
    }

    // MARK: The address that worked

    private static let workingAddressKey = "darko.viewer.workingAddress"

    /// The `pinKey` of the address a saved Mac (by key) last connected at from this Mac.
    func lastWorkingAddress(fingerprint: String) -> String? {
        UserDefaults.standard.dictionary(forKey: Self.workingAddressKey)?[HostRecordV1.canonicalFingerprint(fingerprint)]
            as? String
    }

    private func rememberWorkingAddress(_ address: HostAddress, fingerprint fp: String) {
        var known = UserDefaults.standard.dictionary(forKey: Self.workingAddressKey) ?? [:]
        guard known[fp] as? String != address.pinKey else { return }
        known[fp] = address.pinKey
        UserDefaults.standard.set(known, forKey: Self.workingAddressKey)
    }

    private func forgetWorkingAddress(fingerprint fp: String) {
        var known = UserDefaults.standard.dictionary(forKey: Self.workingAddressKey) ?? [:]
        guard known[fp] != nil else { return }
        known[fp] = nil
        UserDefaults.standard.set(known, forKey: Self.workingAddressKey)
    }

    /// Dial order (`HostDialOrder`): a LAN address verified on this Mac's link now (`OnLinkNetworks`: in one of its
    /// subnets, or IPv6 link-local) and the Mac's sightings on the local network now (`freshLAN`, Bonjour: a saved
    /// `.local` name counts only beside one) first, the one that last worked here first among them; then the address
    /// that last worked here (by `pinKey`), LAN, Tailscale, MagicDNS, any other kind, each kind in the record's own
    /// order; one per `pinKey`. A remembered Tailscale address no longer leads while the Host's LAN address is on this
    /// link, or the Mac is listed nearby (live R7: Tailscale 80 vs LAN 137 Mbit/s on the same Wi-Fi); the race still
    /// asks every address, Tailscale the fallback. (The iPhone and iPad app's `DirectoryDial` keeps the older order.)
    static func dialOrder(_ addresses: [HostAddress], lastWorking: String?,
                          networks: OnLinkNetworks = .current(), freshLAN: [HostAddress] = []) -> [HostAddress] {
        HostDialOrder.ordered(addresses, lastWorking: lastWorking, networks: networks, freshLAN: freshLAN)
    }

    /// The connect window's Nearby listings that may be `record`'s Mac (`HostDialOrder.lanSightings`): a Mac saved
    /// over Tailscale, or by a `.local` name, is asked on the LAN first once it is listed here. The race pins every
    /// address to the record's key, so a listing of another Mac only fails its handshake, and only the race's winner
    /// is ever dialed (`ConnectPlan`).
    func lanSightings(for record: HostRecordV1, networks: OnLinkNetworks) -> [HostAddress] {
        let listed = app?.nearbyHosts.map { LANSighting(name: $0.name, host: $0.host, port: $0.port) } ?? []
        return HostDialOrder.lanSightings(for: record, among: listed, networks: networks,
                                          otherRecords: backend?.hosts ?? [])
    }

    /// The session log's `dial` line: which address won (and over which interface, when on this link), how long
    /// from the click, and the order it was asked in.
    private static func logDial(winner: String, address: HostAddress?, networks: OnLinkNetworks,
                                order: [HostAddress], since start: ContinuousClock.Instant) {
        let elapsed = ContinuousClock.now - start
        let ms = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
        let interface = address.flatMap { networks.interface(for: $0.host) }
            ?? (address.flatMap { OnLinkNetworks.mDNSName($0.host) } != nil ? "mdns" : "routed")
        SessionLog.shared.write("dial", "winner=\(winner)"
            + (address.map { " kind=\($0.kind.rawValue) host=\($0.host)" } ?? "")
            + " interface=\(interface) click_to_winner_ms=\(String(format: "%.0f", ms))"
            + " order=\(order.map { "\($0.kind.rawValue):\($0.host)" }.joined(separator: ","))")
    }

    /// "Key Changed" confirmed: the address moves to the presented key (keeping the saved name); a record left with
    /// no address is removed everywhere.
    func acceptPresentedKey(_ conflict: KeyConflict) {
        guard let backend, mayEditDirectory() else { return }
        let now = Date()
        do {
            for var other in backend.hosts where other.fp != conflict.presentedFingerprint
                && other.addrs.contains(where: { $0.pinKey == conflict.id }) {
                other.addrs.removeAll { $0.pinKey == conflict.id }
                if other.addrs.isEmpty {
                    try backend.remove(fingerprint: other.fp, at: now)
                    // Its saved Mac password belongs to a key nothing is dialed with any more.
                    AutoUnlockSetting.turnOff(fingerprint: other.fp, vault: MacPasswordVault.shared)
                    autoUnlockRevision += 1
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
        guard mayEditDirectory() else { return }
        do {
            try backend?.remove(fingerprint: record.fp, at: Date())
        } catch {
            problem = "Couldn’t remove “\(record.name)”: \(error.localizedDescription)"
        }
        keyConflicts.removeAll { $0.savedFingerprint == record.fp }
        // This Mac's saved password goes with it (Auto-Unlock is this device's own, never synced).
        AutoUnlockSetting.turnOff(fingerprint: record.fp, vault: MacPasswordVault.shared)
        autoUnlockRevision += 1
    }

    // MARK: Auto-Unlock

    func autoUnlockOn(_ record: HostRecordV1) -> Bool {
        _ = autoUnlockRevision
        return AutoUnlockRules.isOn(record.fp, in: .standard)
    }

    func autoUnlockFinished() {
        autoUnlockRecord = nil
        autoUnlockRevision += 1
    }

    // MARK: Privacy Curtain

    /// "Curtain Screen While Connected" (per Mac, synced with the record): the Viewer asks for the Privacy Curtain
    /// right after each session's `EXT_HELLO` when the Host offers it. Off is stored as nil (the default).
    func setCurtainOnConnect(_ on: Bool, for record: HostRecordV1) {
        guard mayEditDirectory(), let backend, var current = backend.record(fingerprint: record.fp), !current.removed,
              (current.curtainOnConnect == true) != on else { return }
        current.curtainOnConnect = on ? true : nil
        current.editedAt = HostRecordV1.quantized(Date())
        do {
            try backend.save(current)
            problem = nil
        } catch {
            problem = "Couldn’t update “\(current.name)”: \(error.localizedDescription)"
        }
    }

    /// The saved Mac with this key (nil: none, or removed).
    func record(fingerprint: String) -> HostRecordV1? {
        let fp = HostRecordV1.canonicalFingerprint(fingerprint)
        return hosts.first { $0.fp == fp && !$0.removed }
    }

    /// `restoringRemoved` false: over a removed Mac, nothing (a connect's bookkeeping).
    private func save(address: HostAddress, fingerprint fp: String, name: String?, restoringRemoved: Bool = true) {
        guard let backend else { return }
        let existing = backend.record(fingerprint: fp)
        if existing?.removed == true, !restoringRemoved { return }
        if let existing, existing.addrs.contains(where: { $0.pinKey == address.pinKey }), name == nil { return }
        let addrs = (existing?.addrs ?? []).filter { $0.pinKey != address.pinKey } + [address]
        // The relay overrides and the curtain choice ride along (an address saved must not reset them).
        let record = HostRecordV1(fp: fp, name: name ?? existing?.name ?? Self.defaultName(for: address.host),
                                  addrs: addrs, prefs: existing?.prefs ?? .empty, editedAt: Date(),
                                  relay: existing?.relay, curtainOnConnect: existing?.curtainOnConnect)
        do {
            try backend.save(record, restoringRemoved: restoringRemoved)
            problem = nil
        } catch {
            problem = "Couldn’t save “\(record.name)”: \(error.localizedDescription)"
        }
    }

    // MARK: Connecting

    /// How long a saved Mac's addresses get to answer before the first is dialed anyway.
    nonisolated static let probeTimeout = 2.5
    /// Happy Eyeballs (Carbon #6): once an address answers, the addresses ahead of it in dial order still pending get
    /// at most this long (from that answer) before the one that answered is dialed.
    nonisolated static let happyEyeballsGrace = 0.2

    /// The Viewer's nearby links (Direct Wireless): Search Nearby, the badges, and the race's link step.
    @ObservationIgnored let links: DirectLinks
    /// The Zero-VPN relay's pre-warmed path or a Direct Wireless link, held for the dial it won
    /// (`DarkoViewerExtension.makeController`).
    @ObservationIgnored let pathDial: ViewerPathDial
    @ObservationIgnored private var probeTask: Task<Void, Never>?
    @ObservationIgnored private var probeGeneration = 0
    /// The saved Mac whose addresses are being asked (its row shows it), by record name.
    private(set) var probingRecord: String?
    /// Why the last typed Connect dialed nothing (`connectTyped`), until the next Connect.
    private(set) var connectProblem: String?

    /// Connect (the row's button, a double-click): every saved address of the Mac, raced against the Zero-VPN relay
    /// when it is on (`ConnectionPathSelector`), with a Direct Wireless step when the Mac was reached over it before
    /// or the user chose Search Nearby. One address, no relay and no Direct Wireless is dialed at once. Otherwise
    /// every address is asked at once, pinned to the record's key (a sign-in query: the TLS handshake proves the key,
    /// and nothing is sent to a host that presents another), and the first in dial order (`dialOrder`) that answers is
    /// dialed, pinned, as soon as every address ahead of it has failed or had its Happy Eyeballs grace. With Direct
    /// Wireless the LAN addresses are asked first, then the peer-to-peer link is looked for, then the rest
    /// (`selectionPlan`). Meanwhile an ICE session pre-warms over the relay; it wins only when nothing else answers.
    /// If nothing answers, the first address is dialed anyway and the Viewer's own redials and messages take it from
    /// there.
    func connect(_ record: HostRecordV1) {
        // Whatever this Connect dials (one address at once included), a probe still running for an earlier one dials
        // nothing (review: a single-address Mac's Connect returned before ending it, which then opened the first Mac).
        cancelProbe()
        let clickedAt = ContinuousClock.now
        let networks = OnLinkNetworks.current()
        // The race asks the saved addresses and the Mac's LAN sightings; a sighting is dialed only if its own pinned
        // handshake answered (`ConnectPlan.target`), every fallback is a saved address.
        guard let plan = ConnectPlan(saved: record.addrs, lastWorking: lastWorkingAddress(fingerprint: record.fp),
                                     networks: networks, sightings: lanSightings(for: record, networks: networks))
        else { return }
        let addresses = plan.race
        // This Connect chooses its own path (with its own relay pre-warm): a redial's pre-warm still in flight ends.
        pathDial.cancelPrewarm()
        let deviceName = ViewerSession.computerName
        let relay = pathDial.configuration(for: record, deviceName: deviceName)
        let nearby = !links.isConnected && (links.isRememberedP2P(fp: record.fp) || links.askedNearby)
        guard plan.needsRace(relay: relay != nil, link: nearby) else {
            Self.logDial(winner: "only", address: plan.fallback, networks: networks, order: addresses, since: clickedAt)
            return connect(record, via: plan.fallback)
        }
        let findLink: (@Sendable (ConnectionPathSelector.LinkStep) async -> LinkCandidate?)?
        if nearby {
            let links = self.links
            findLink = { step in
                await links.waitForCandidate(step.kind, record: record, nearbyName: nil, budget: step.budget)
            }
        } else {
            findLink = nil
        }
        probeGeneration += 1
        let generation = probeGeneration
        probingRecord = record.recordName
        let fp = record.fp
        probeTask = Task { [weak self] in
            let winner = await HostDirectoryModel.selectPath(addresses: addresses, fingerprint: fp,
                                                             deviceName: deviceName, relay: relay, findLink: findLink)
            guard let self, self.probeGeneration == generation else {
                winner.discard()
                return
            }
            self.probeTask = nil
            self.probingRecord = nil
            switch winner {
            case .direct(let address):
                Self.logDial(winner: "direct", address: address, networks: networks, order: addresses, since: clickedAt)
                self.connect(record, via: plan.target(.answered(address)))
            case .relay(let session):
                Self.logDial(winner: "relay", address: nil, networks: networks, order: addresses, since: clickedAt)
                // The dial is made at the first saved address (the pin is checked there as for any dial); its
                // controller runs over the relay path (`makeController(for:)`).
                let fallback = plan.target(.relay)
                self.pathDial.hold(session, record: record, address: fallback)
                self.connect(record, via: fallback)
            case .link(let candidate, let standby):
                Self.logDial(winner: "direct-wireless", address: nil, networks: networks, order: addresses,
                             since: clickedAt)
                // The same: its controller runs over the link, pinned to the record's key, with the relay that had
                // already connected kept warm until that handshake passes.
                let fallback = plan.target(.link)
                self.pathDial.hold(link: candidate, standby: standby, record: record, address: fallback)
                self.connect(record, via: fallback)
            case .unanswered:
                let fallback = plan.target(.unanswered)
                Self.logDial(winner: "unanswered", address: fallback, networks: networks, order: addresses,
                             since: clickedAt)
                self.connect(record, via: fallback)
            }
        }
    }

    /// The connect window's Connect for a typed address (`ViewerExtension.connectTyped`, Wave 10B-2). Any such Connect
    /// first ends a probe still running for an earlier one (a row's or a typed one's), whatever it dials, so a
    /// probe's answer for a Connect the user moved on from never dials (`cancelProbe`). Then `TypedHostMatch.resolve`:
    /// - a saved endpoint of one Mac (host and port): that Mac's LAN-first race (`ConnectPlan(typed:…)`), every
    ///   address asked at once pinned to its key, the typed one waited for within the Happy Eyeballs grace wherever it
    ///   stands; the first in dial order to answer with the key is dialed, pinned. Everything about it is pinned to
    ///   the Mac's key: nothing to race (it is the Mac's only address) dials it pinned at once, and when it presents
    ///   another key it is dialed pinned all the same, so the Viewer stops at the mismatch and says so — never trust
    ///   on first use (review fix);
    /// - only the name of one Mac: the same race, but nothing is dialed until the typed endpoint itself answers with
    ///   the Mac's key (`AddressProbeRule.Awaited.proof`); without that proof, or with another key there, what was
    ///   typed is dialed as before (review fix: no silent redirect from `studio.other.ts.net` to a Mac saved as
    ///   `studio.home.ts.net`);
    /// - a saved endpoint of two Macs with no key to pick: not dialed (`connectProblem` says why);
    /// - anything else: false, the Viewer dials what was typed.
    /// Direct addresses only (no relay pre-warm or Direct Wireless step: what was typed asked for neither). Taken over,
    /// the Viewer shows it connecting, with Cancel, until `request.finish()`; Cancel or a newer Connect makes that
    /// refuse, and nothing is dialed for this one.
    func connectTyped(_ request: ViewerTypedConnect) -> Bool {
        cancelProbe()
        guard let app else { return false }
        let typedKey = request.typedKey.isEmpty ? "" : QUICIdentity.normalize(request.typedKey)
        let resolution = TypedHostMatch.resolve(host: request.host, port: request.port, typedKey: typedKey,
                                                localPin: app.knownHosts.fingerprint(host: request.host,
                                                                                     port: request.port),
                                                among: hosts)
        let match: TypedHostMatch
        switch resolution {
        case .asTyped:
            return false
        case .ambiguousSavedEndpoint(let records):
            guard request.finish() else { return true }
            SessionLog.shared.write("typed_connect", "basis=ambiguous typed=\(request.host) macs=\(records.count)")
            connectProblem = "\(request.host) is saved for more than one of Your Macs ("
                + records.map { "“\($0.name)”" }.joined(separator: ", ")
                + "). Connect from its row, or enter its host key under Advanced."
            return true
        case .match(let found):
            match = found
        }
        let clickedAt = ContinuousClock.now
        let networks = OnLinkNetworks.current()
        let record = match.record
        let plan = ConnectPlan(typed: match, lastWorking: lastWorkingAddress(fingerprint: record.fp),
                               networks: networks, sightings: lanSightings(for: record, networks: networks))
        let addresses = plan.race
        SessionLog.shared.write("typed_connect", "basis=\(match.basis == .address ? "address" : "name")"
            + " typed=\(match.typed.host) host_fp=\(record.fp.prefix(16))")
        guard plan.needsRace(relay: false, link: false),
              let typedIndex = addresses.firstIndex(where: { $0.pinKey == match.typed.pinKey }) else {
            // Only what was typed: nothing to race. A saved endpoint is still the Mac's, dialed pinned to its key.
            guard case .pinned(let address) = match.withoutRace() else { return false }
            guard request.finish() else { return true }
            Self.logDial(winner: "only", address: address, networks: networks, order: addresses, since: clickedAt)
            connect(record, via: address)
            return true
        }
        pathDial.cancelPrewarm()
        probeGeneration += 1
        let generation = probeGeneration
        let deviceName = ViewerSession.computerName
        let pin = match.pin
        let awaited = match.awaited(at: typedIndex)
        probeTask = Task { [weak self] in
            let result = await HostDirectoryModel.probe(addresses, fingerprint: pin, deviceName: deviceName,
                                                        awaiting: awaited)
            guard let self, self.probeGeneration == generation else { return }
            self.probeTask = nil
            var answered: HostAddress?
            if case .answered(let index) = result { answered = addresses[index] }
            let outcome: ConnectPlan.Outcome = answered.map { .answered($0) } ?? .unanswered
            let vetoed = result == .vetoed
            switch match.target(outcome, typedPresentedAnotherKey: vetoed) {
            case .pinned(let address):
                // Cancelled, or a newer Connect: nothing is dialed for this one.
                guard request.finish() else { return }
                let winner = vetoed ? "typed-other-key-pinned" : answered == nil ? "unanswered" : "direct"
                Self.logDial(winner: winner, address: address, networks: networks, order: addresses, since: clickedAt)
                self.connect(record, via: address)
            case .asTyped:
                guard request.dialAsTyped() else { return }
                Self.logDial(winner: vetoed ? "typed-other-key" : "typed", address: match.typed,
                             networks: networks, order: addresses, since: clickedAt)
            }
        }
        return true
    }

    /// A row's Connect at the one address the user picked: it ends a probe still running for an earlier Connect too.
    func connectChosen(_ record: HostRecordV1, via address: HostAddress) {
        cancelProbe()
        connect(record, via: address)
    }

    /// Ends the probe still running for an earlier Connect, if any (its answer dials nothing; a relay session it won
    /// is closed), and clears what an earlier typed Connect had to say. Every user Connect starts with it: a row's
    /// (`connect(_:)`, `connectChosen`, `connectNearby`), a typed one (`connectTyped`), and the connect window's
    /// Connect or Cancel before the Viewer checks what was typed (`ViewerExtension.connectsSuperseded`).
    func cancelProbe() {
        probeTask?.cancel()
        probeTask = nil
        probeGeneration += 1
        probingRecord = nil
        connectProblem = nil
    }

    /// "Connect over Direct Wireless": the Mac is listed nearby now (its tag verified against its key), so the link
    /// is dialed at once, pinned to the record's key; nothing to race. Nil candidate (no longer listed, or refused
    /// after a failure): a normal Connect.
    func connectNearby(_ record: HostRecordV1) {
        cancelProbe()
        guard !links.isConnected, let first = Self.dialOrder(record.addrs,
                                                             lastWorking: lastWorkingAddress(fingerprint: record.fp)).first
        else { return }
        guard let candidate = links.nearbyCandidate(for: record) else { return connect(record) }
        pathDial.hold(link: candidate, standby: nil, record: record, address: first)
        connect(record, via: first)
    }

    /// "Search Nearby": browse peer-to-peer Wi-Fi for saved Macs with Direct Wireless on, until the next session.
    func searchNearby() {
        links.searchNearby()
    }

    /// The saved Mac is listed over Direct Wireless now (its tag verified against its key).
    func isNearby(_ record: HostRecordV1) -> Bool {
        links.directRows.contains { $0.match == .saved(fingerprint: record.fp) }
    }

    /// The race's steps: the whole parallel probe as one step; with a Direct Wireless link to look for, the LAN
    /// addresses' probe, then the link, then the other addresses' probe (the order of `ConnectionPathSelector.plan`:
    /// LAN, P2P Wi-Fi, Tailscale / MagicDNS). Each probe step is named by its group's first address
    /// (`groups[lead.pinKey]`), and its budget outlasts the probe's own deadline.
    nonisolated static func selectionPlan(addresses: [HostAddress], nearby: Bool)
        -> (steps: [ConnectionPathSelector.Step], groups: [String: [HostAddress]]) {
        let budget = Duration.milliseconds(Int((probeTimeout + 0.5) * 1000))
        guard nearby else {
            guard let lead = addresses.first else { return ([], [:]) }
            return ([.address(.init(address: lead, budget: budget))], [lead.pinKey: addresses])
        }
        var steps: [ConnectionPathSelector.Step] = []
        var groups: [String: [HostAddress]] = [:]
        let lan = addresses.filter { $0.kind == .lan }
        let rest = addresses.filter { $0.kind != .lan }
        if let lead = lan.first {
            steps.append(.address(.init(address: lead, budget: budget)))
            groups[lead.pinKey] = lan
        }
        steps.append(.link(.init(kind: .peerToPeer, budget: ConnectionPathSelector.nearbyBudget)))
        if let lead = rest.first {
            steps.append(.address(.init(address: lead, budget: budget)))
            groups[lead.pinKey] = rest
        }
        return (steps, groups)
    }

    /// The direct addresses (`firstAnswering`, one probe per step) and, with `findLink`, a Direct Wireless link,
    /// against the relay's ICE pre-warm. Without a relay or a link, the probe alone.
    nonisolated static func selectPath(
        addresses: [HostAddress], fingerprint: String, deviceName: String, relay: RelayDialConfiguration?,
        findLink: (@Sendable (ConnectionPathSelector.LinkStep) async -> LinkCandidate?)? = nil
    ) async -> DirectoryPathWinner {
        guard relay != nil || findLink != nil, !addresses.isEmpty else {
            let answered = await firstAnswering(addresses, fingerprint: fingerprint, deviceName: deviceName)
            return answered.map(DirectoryPathWinner.direct) ?? .unanswered
        }
        let plan = selectionPlan(addresses: addresses, nearby: findLink != nil)
        var racers = ConnectionPathSelector.viewerRacers(hostFingerprint: fingerprint, deviceName: deviceName,
                                                         relay: relay)
        let groups = plan.groups
        racers.dialDirect = { lead, _ in
            await HostDirectoryModel.firstAnswering(groups[lead.pinKey] ?? [lead], fingerprint: fingerprint,
                                                    deviceName: deviceName)
        }
        racers.findLink = findLink
        switch await ConnectionPathSelector.select(plan: plan.steps, racers: racers) {
        case .direct(_, let answered): return .direct(answered)
        case .link(let candidate, let standby): return .link(candidate, standby: standby)
        case .relay(let session): return .relay(session)
        case .failed: return .unanswered
        }
    }

    /// Every address asked at once, pinned to `fingerprint`; the one to dial by `AddressProbeRule` (nil: none
    /// answered by `probeTimeout`).
    nonisolated static func firstAnswering(_ addresses: [HostAddress], fingerprint: String,
                                           deviceName: String) async -> HostAddress? {
        let result = await probe(addresses, fingerprint: fingerprint, deviceName: deviceName, awaiting: nil)
        if case .answered(let index) = result { return addresses[index] }
        return nil
    }

    /// `firstAnswering`'s probe, by index. `awaiting` (a typed Connect's typed address, `AddressProbeRule.Awaited`):
    /// the decision waits for its answer — within the Happy Eyeballs grace for a saved endpoint, for its proof for a
    /// name — and its answer with another key ends the probe at once (`.vetoed`).
    nonisolated static func probe(_ addresses: [HostAddress], fingerprint: String, deviceName: String,
                                  awaiting: AddressProbeRule.Awaited?) async -> AddressProbeResult {
        guard !addresses.isEmpty else { return .noneAnswered }
        let fp = HostRecordV1.canonicalFingerprint(fingerprint)
        return await withCheckedContinuation { (done: CheckedContinuation<AddressProbeResult, Never>) in
            let race = AddressRace(count: addresses.count, grace: happyEyeballsGrace, awaiting: awaiting) {
                done.resume(returning: $0)
            }
            for (index, address) in addresses.enumerated() {
                SignInClient.send(SignInRequest(op: .query, device: deviceName), host: address.host,
                                  port: address.port, pinnedFingerprint: fp, identity: nil,
                                  timeout: probeTimeout) { outcome in
                    if index == awaiting?.index, outcome.hostKeyMismatch { return race.veto() }
                    // The handshake saw the record's key at this address.
                    let reached = !outcome.hostKeyMismatch
                        && outcome.hostFingerprint.map(HostRecordV1.canonicalFingerprint) == fp
                    race.answer(index, reached: reached)
                }
            }
            race.armDeadline(after: probeTimeout)
        }
    }

    /// Dials a directory host at one address, pinned to its key. An address with no pin here takes the directory's;
    /// one pinned here to another key waits for "Key Changed" to be confirmed.
    func connect(_ record: HostRecordV1, via address: HostAddress) {
        guard let app else { return }
        let local = app.knownHosts.fingerprint(host: address.host, port: address.port)
        switch HostDirectoryRules.checkPin(localFingerprint: local, directoryFingerprint: record.fp) {
        case .matches:
            dial(record, via: address)
        case .newHost:
            // Nothing pinned here: the directory's key is. Other spellings of the address holding keys that disagree
            // (an older Viewer's) are left for the user to settle; the dial still pins the directory's key.
            _ = try? app.knownHosts.seed(host: address.host, port: address.port, fingerprint: record.fp)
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

    /// MagicDNS (`*.ts.net`), Tailscale (100.64/10, its IPv6 range) or LAN (`HostAddress.Kind.inferred`).
    static func kind(of host: String) -> HostAddress.Kind { .inferred(forHost: host) }

    /// "studio.local" → "studio", "studio.tailnet.ts.net" → "studio"; an IP address stays as it is.
    static func defaultName(for host: String) -> String { HostRecordV1.defaultName(for: host) }
}

// MARK: - The path race

/// What a saved Mac's Connect found.
enum DirectoryPathWinner: Sendable {
    case direct(HostAddress)
    /// A Direct Wireless link (only listed so far: the pinned handshake over it is still to come). `standby`: the
    /// relay's ICE session when it had already connected, kept warm until that handshake passes.
    case link(LinkCandidate, standby: ICESession?)
    /// The relay's ICE session, connected (its path carries the session).
    case relay(ICESession)
    /// Nothing answered in time: the first address is dialed anyway.
    case unanswered

    /// A result nobody will dial (a newer Connect superseded it): its relay session ends with `bye`.
    func discard() {
        switch self {
        case .relay(let session): session.close()
        case .link(_, let standby): standby?.close()
        case .direct, .unanswered: break
        }
    }
}

/// What one Connect's probe found (`HostDirectoryModel.probe`).
enum AddressProbeResult: Equatable, Sendable {
    /// This address (by index, in dial order) answered with the record's key.
    case answered(Int)
    case noneAnswered
    /// The awaited (typed) address answered with another key (`AddressRace.veto`).
    case vetoed
}

/// One Connect's probe: answers as they come (any queue), decided once (`AddressProbeRule`, DarkoSync), with the Happy
/// Eyeballs grace armed at the first answer and a deadline.
private final class AddressRace: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [Bool?]
    private var graceOver = false
    private var graceArmed = false
    private var decided = false
    private let grace: Double
    private let awaiting: AddressProbeRule.Awaited?
    private let finish: @Sendable (AddressProbeResult) -> Void

    init(count: Int, grace: Double, awaiting: AddressProbeRule.Awaited? = nil,
         finish: @escaping @Sendable (AddressProbeResult) -> Void) {
        answers = Array(repeating: nil, count: count)
        self.grace = grace
        self.awaiting = awaiting
        self.finish = finish
    }

    /// The awaited address answered with another key: decided at once, nothing dialed from the race.
    func veto() {
        lock.lock()
        guard !decided else { return lock.unlock() }
        decided = true
        lock.unlock()
        finish(.vetoed)
    }

    func answer(_ index: Int, reached: Bool) {
        settle(atDeadline: false) {
            guard answers.indices.contains(index), answers[index] == nil else { return }
            answers[index] = reached
        }
    }

    func armDeadline(after seconds: Double) {
        schedule(after: seconds) { $0.settle(atDeadline: true) {} }
    }

    /// Applies `change` and decides, under the lock; `finish` runs outside it, at most once.
    private func settle(atDeadline: Bool, _ change: () -> Void) {
        lock.lock()
        guard !decided else { return lock.unlock() }
        change()
        let verdict = atDeadline ? AddressProbeRule.verdictAtDeadline(answers, awaiting: awaiting)
            : AddressProbeRule.verdict(answers, graceOver: graceOver, awaiting: awaiting)
        var armGrace = false
        var finished = false
        var chosen: Int?
        switch verdict {
        case .wait:
            if !graceArmed, answers.contains(where: { $0 == true }) {
                graceArmed = true
                armGrace = true
            }
        case .dial(let index):
            decided = true
            finished = true
            chosen = index
        case .noneAnswered:
            decided = true
            finished = true
        }
        lock.unlock()
        if armGrace {
            schedule(after: grace) { race in
                race.settle(atDeadline: false) { race.graceOver = true }
            }
        }
        if finished { finish(chosen.map(AddressProbeResult.answered) ?? .noneAnswered) }
    }

    private func schedule(after seconds: Double, _ work: @escaping @Sendable (AddressRace) -> Void) {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds) { [self] in work(self) }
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
                    if !model.hosts.isEmpty {
                        NearbySearchControl(links: model.links, onSearch: model.searchNearby)
                    }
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
                                         preferred: HostDirectoryModel.dialOrder(
                                             record.addrs,
                                             lastWorking: model.lastWorkingAddress(fingerprint: record.fp)).first,
                                         probing: model.probingRecord == record.recordName,
                                         autoUnlock: model.autoUnlockOn(record),
                                         nearby: model.isNearby(record),
                                         onConnectAll: { model.connect(record) },
                                         onConnect: { model.connectChosen(record, via: $0) },
                                         onConnectNearby: { model.connectNearby(record) },
                                         onShowConflict: { model.shownKeyConflict = $0 },
                                         onAutoUnlock: { model.autoUnlockRecord = record },
                                         onCurtainOnConnect: { model.setCurtainOnConnect($0, for: record) },
                                         onRemove: { removing = record })
                        }
                    }
                }
                if let problem = model.connectProblem ?? model.problem {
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
            .sheet(isPresented: isPresented(\.autoUnlockRecord)) {
                if let record = model.autoUnlockRecord {
                    AutoUnlockSheet(record: record) { model.autoUnlockFinished() }
                }
            }
            .confirmationDialog(removing.map { "Remove “\($0.name)” from Your Macs?" } ?? "",
                                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                                presenting: removing) { record in
                Button("Remove", role: .destructive) { model.remove(record) }
            } message: { _ in
                Text("""
                    It’s removed on every device that syncs Your Macs, and its saved password is deleted from this \
                    Mac. Its key stays remembered on this Mac.
                    """)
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

/// "Search Nearby" while not connected: a peer-to-peer Wi-Fi browse for saved Macs with Direct Wireless on, until
/// the next session (`DirectLinks.searchNearby`, `NearbyPolicy`). AWDL costs every session on the radio jitter, so it
/// never runs unasked except for a Connect to a Mac reached that way before.
private struct NearbySearchControl: View {
    let links: DirectLinks
    let onSearch: () -> Void

    var body: some View {
        if !links.isConnected {
            if links.askedNearby {
                HStack(spacing: 4) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Searching Nearby…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .help(Self.explanation)
            } else {
                Button("Search Nearby", systemImage: "antenna.radiowaves.left.and.right", action: onSearch)
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .help(Self.explanation)
            }
        }
    }

    static let explanation = """
        Finds your Macs over Direct Wireless (peer-to-peer Wi-Fi), with no network between the Macs. Turn on Direct \
        Wireless Connection in Darko Host’s menu on the Mac, and pair over your network first.
        """
}

/// One saved Mac: double-click or Connect tries every address (the first that answers); the context menu dials one.
private struct DirectoryRow: View {
    let record: HostRecordV1
    let conflict: KeyConflict?
    /// The address a Connect tries first.
    let preferred: HostAddress?
    /// Its addresses are being asked (or the relay tried).
    let probing: Bool
    /// Auto-Unlock is on for it on this Mac.
    let autoUnlock: Bool
    /// Listed over Direct Wireless now (its tag verified against its key).
    let nearby: Bool
    let onConnectAll: () -> Void
    let onConnect: (HostAddress) -> Void
    let onConnectNearby: () -> Void
    let onShowConflict: (KeyConflict) -> Void
    let onAutoUnlock: () -> Void
    /// Main actor, so a `Binding`'s setter can call it.
    let onCurtainOnConnect: @MainActor (Bool) -> Void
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
            if nearby {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .foregroundStyle(.secondary)
                    .help("Nearby over Direct Wireless")
                    .accessibilityLabel("Nearby over Direct Wireless")
            }
            if record.curtainOnConnect == true {
                Image(systemName: "eye.slash.fill")
                    .foregroundStyle(.secondary)
                    .help("This Mac’s screen is curtained while you’re connected")
                    .accessibilityLabel("Privacy Curtain on connect")
            }
            if autoUnlock {
                Image(systemName: "lock.open.fill")
                    .foregroundStyle(.secondary)
                    .help("Auto-Unlock is on for this Mac")
                    .accessibilityLabel("Auto-Unlock on")
            }
            if let conflict {
                Button {
                    onShowConflict(conflict)
                } label: {
                    Label("Key Changed", systemImage: "exclamationmark.shield.fill")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.orange)
            }
            if probing {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Finding a way to reach this Mac")
            }
            Button("Connect", action: connect)
                .disabled(record.addrs.isEmpty || probing)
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
            if nearby {
                Button("Connect over Direct Wireless", action: onConnectNearby)
            }
            Divider()
            Button(autoUnlock ? "Auto-Unlock (On)…" : "Auto-Unlock…", action: onAutoUnlock)
            Toggle("Curtain Screen While Connected", isOn: Binding(get: { record.curtainOnConnect == true },
                                                                   set: onCurtainOnConnect))
                .help("Darken this Mac’s own screens while you’re connected, when its Darko Host allows the Privacy Curtain.")
            Divider()
            Button("Remove from Your Macs…", role: .destructive, action: onRemove)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: "Connect", connect)
    }

    private var subtitle: String {
        let more = record.addrs.count > 1 ? " +\(record.addrs.count - 1)" : ""
        let address = (preferred ?? record.addrs.first).map { "\($0.host)\(more) · " } ?? ""
        return address + "key " + QUICIdentity.abbreviatedKeyString(record.fp)
    }

    private func connect() {
        guard !record.addrs.isEmpty, !probing else { return }
        onConnectAll()
    }
}
