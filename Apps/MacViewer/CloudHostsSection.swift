// Darko Viewer: the saved Macs in the connect window. A Host is saved once a session proves its key, and dialed pinned
// to that key; a key that differs from this Mac's pin, or from the directory's, is "Key Changed" and changes only once
// confirmed here. Synced through the user's private CloudKit database in team-signed builds (`DARKO_CLOUDKIT`), else
// kept on this Mac.

import AppKit
import DarkoCore
import DarkoDirect
import DarkoRelay
import DarkoSync
import DuoDerived
import Foundation
import GlassActCore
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
    /// The Connect's, for the dial once the key is confirmed.
    var authority: DialAuthority
    var id: String { address.pinKey }
}

/// The saved Macs as the connect window shows them, and the connects to them.
@Observable
final class HostDirectoryModel: SavedMacs {
    /// Where the directory lives: "Synced with iCloud", "Saved on this Mac", or why sync is off.
    private(set) var syncStatus: String?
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

    @ObservationIgnored let workingAddresses = WorkingAddresses(key: "darko.viewer.workingAddress")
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
        do {
            let store = HostDirectoryStore(url: try HostDirectoryStore.defaultURL())
            let backend = try Self.makeBackend(store: store)
            super.init(backend: backend, newAddress: .last)
            handoff = DirectoryHandoffCoordinator(store: store, backend: backend) { [weak self] in self?.reload() }
        } catch {
            super.init(backend: nil, newAddress: .last,
                       problem: "Your Macs couldn’t be read: \(error.localizedDescription)")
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

    override func reload() {
        defer { onChange?() }
        super.reload()
        if problem == Self.busyProblem, !directoryBusy { problem = nil }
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

    override func mayEdit() -> Bool {
        guard directoryBusy else { return true }
        problem = Self.busyProblem
        return false
    }

    override func keyRetired(_ fingerprint: String) {
        keyConflicts.removeAll { $0.savedFingerprint == fingerprint }
        AutoUnlockSetting.turnOff(fingerprint: fingerprint, vault: MacPasswordVault.shared)
        autoUnlockRevision += 1
    }

    /// A session's key was proved (its TLS handshake and HELLO): the Host goes into the directory under that key,
    /// with this address, or is noted as a `KeyConflict`. Bookkeeping, not an edit: skipped while the command line
    /// holds the directory, and it never brings back a Mac that was removed (`hosts remove` among them).
    func sessionVerified(host: String, port: UInt16, fingerprint: String) {
        let fp = HostRecordV1.canonicalFingerprint(fingerprint)
        guard backend != nil, fp.count == 64, fp.allSatisfy(\.isHexDigit) else { return }
        guard !directoryBusy else {
            SessionLog.shared.write("directory",
                                    "skipped saving host_fp=\(fp.prefix(16)): the fleet command line holds it")
            return
        }
        let address = HostAddress(kind: .inferred(forHost: host), host: host, port: port)
        let (others, restored) = recordVerified(fingerprint: fp, name: HostRecordV1.defaultName(for: host),
                                                address: address, restoringRemoved: false)
        keyConflicts.removeAll { $0.id == address.pinKey }
        if let other = others.first {
            keyConflicts.append(KeyConflict(address: address, savedName: other.name, savedFingerprint: other.fp,
                                            presentedFingerprint: fp))
            return
        }
        workingAddresses.remember(address, fingerprint: fp)
        if let restored {
            SessionLog.shared.write("forget_key", "restored host_fp=\(fp.prefix(16)) addrs=\(restored.addrs.count)")
        }
    }

    /// Forget Saved Key, in the Viewer's key-changed alert for `host:port` and the key its dial pinned
    /// (`ViewerExtension.hostKeyForgotten`; the Viewer has forgotten that address's pin). The saved Mac leaves Your
    /// Macs (`forgetKey`) with each of its addresses' pins that still hold the key, and everything kept here by that
    /// key: a pin left behind would seed the old key back.
    func hostKeyForgotten(host: String, port: UInt16, fingerprint: String) {
        cancelProbe()
        guard let result = forgetKey(fingerprint, host: host, port: port) else { return }
        var pins = 0
        if let knownHosts = app?.knownHosts {
            for address in result.pinsToForget(localPin: { knownHosts.fingerprint(host: $0.host, port: $0.port) }) {
                if (try? knownHosts.forget(host: address.host, port: address.port)) != nil { pins += 1 }
            }
        }
        let fp = result.fingerprint
        if shownKeyConflict?.savedFingerprint == fp { shownKeyConflict = nil }
        if pendingPinConflict?.record.fp == fp { pendingPinConflict = nil }
        if autoUnlockRecord?.fp == fp { autoUnlockRecord = nil }
        workingAddresses.forget(fp)
        SessionLog.shared.write("forget_key", "host_fp=\(fp.prefix(16)) removed=\(result.removed.count) pins=\(pins)")
    }

    // MARK: Dial order

    /// Dial order on this Mac's networks now (`HostDialOrder`).
    static func dialOrder(_ addresses: [HostAddress], lastWorking: String?) -> [HostAddress] {
        HostDialOrder.ordered(addresses, lastWorking: lastWorking, networks: .current())
    }

    /// The connect window's Nearby listings that may be `record`'s Mac (`HostDialOrder.lanSightings`): a Mac saved
    /// over Tailscale, or by a `.local` name, is asked on the LAN first once it is listed here. The race pins every
    /// address to the record's key, so a listing of another Mac only fails its handshake, and only the race's winner
    /// is ever dialed (`ConnectPlan`).
    func lanSightings(for record: HostRecordV1, networks: OnLinkNetworks) -> [HostAddress] {
        let listed = app?.nearbyHosts.map { LANSighting(name: $0.name, host: $0.host, port: $0.port) } ?? []
        return HostDialOrder.lanSightings(for: record, among: listed, networks: networks,
                                          otherRecords: hosts)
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

    /// "Key Changed" confirmed: the address moves to the presented key, under the saved name.
    func acceptPresentedKey(_ conflict: KeyConflict) {
        guard mayEdit() else { return }
        moveAddress(conflict.address, toKey: conflict.presentedFingerprint, name: conflict.savedName)
        keyConflicts.removeAll { $0.id == conflict.id }
    }

    func keepSavedKey(_ conflict: KeyConflict) {
        keyConflicts.removeAll { $0.id == conflict.id }
    }

    func keyConflict(for record: HostRecordV1) -> KeyConflict? {
        keyConflicts.first { $0.savedFingerprint == record.fp }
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

    // MARK: Connecting

    /// The Viewer's nearby links (Direct Wireless): Search Nearby, the badges, and the race's Direct Wireless search.
    @ObservationIgnored let links: DirectLinks
    /// The path a race won, held for the dial it won (`DarkoViewerExtension.makeController`).
    @ObservationIgnored let pathDial: ViewerPathDial
    /// The one race running: a Connect's (`probingRecord`), or the Viewer's redial's (`raceForRedial`).
    @ObservationIgnored private var raceTask: Task<Void, Never>?
    @ObservationIgnored private var raceGeneration = 0
    /// The saved Mac whose addresses are being asked (its row shows it), by record name.
    private(set) var probingRecord: String?
    /// Why the last typed Connect dialed nothing (`connectTyped`), until the next Connect.
    private(set) var connectProblem: String?
    /// The last dial made from here, and what its redials may try. Any other dial's stay on its own endpoint.
    @ObservationIgnored private var dialed: (address: HostAddress, fingerprint: String, authority: DialAuthority)?
    /// A redial's race found the Mac another way than the dial still under way.
    @ObservationIgnored var onRedialPathFound: (() -> Void)?
    /// The Mac's user is still deciding whether to allow this one.
    var isAwaitingApproval: Bool { app?.isAwaitingApproval == true }

    /// Connect (the row's button, a double-click): races the Mac's saved addresses and its LAN sightings, Direct
    /// Wireless when the Mac was reached over it before or the user chose Search Nearby, and the Zero-VPN relay when it
    /// is on (`ConnectionPathSelector`), then dials the winner, pinned. One address and neither of those: dialed at
    /// once. If nothing answers, the first address is dialed anyway and the Viewer's own redials and messages take it
    /// from there.
    func connect(_ record: HostRecordV1) {
        cancelProbe()
        let clickedAt = ContinuousClock.now
        let networks = OnLinkNetworks.current()
        // A sighting is dialed only if its own pinned handshake answered; the fallback is a saved address.
        guard let plan = ConnectPlan(saved: record.addrs, lastWorking: workingAddresses[record.fp],
                                     networks: networks, sightings: lanSightings(for: record, networks: networks))
        else {
            if isNearby(record) { connectNearby(record) } // paired only over Direct Wireless
            return
        }
        func log(_ winner: String, _ address: HostAddress?) {
            Self.logDial(winner: winner, address: address, networks: networks, order: plan.race, since: clickedAt)
        }
        let (relay, findNearby) = pathsBesidesAddresses(to: record)
        guard plan.needsRace(relay: relay != nil, link: findNearby != nil) else {
            log("only", plan.fallback)
            return connect(record, via: plan.fallback, authority: .everyPath)
        }
        probingRecord = record.recordName
        startRace(plan.race, fingerprint: record.fp, relay: relay, findNearby: findNearby) { model, winner in
            switch winner {
            case .direct(let address):
                log("direct", address)
                return model.connect(record, via: address, authority: .everyPath)
            case .unanswered:
                log("unanswered", plan.fallback)
                return model.connect(record, via: plan.fallback, authority: .everyPath)
            case .relay: log("relay", nil)
            case .link: log("direct-wireless", nil)
            }
            // The Viewer dials an address, so a relay or a link is dialed as the first saved one.
            model.pathDial.hold(winner, fingerprint: record.fp, host: plan.fallback.host, port: plan.fallback.port)
            model.connect(record, via: plan.fallback, authority: .everyPath)
        }
    }

    /// The connect window's Connect for a typed address (`ViewerExtension.connectTyped`), by `TypedHostMatch.resolve`:
    /// one that is plainly a saved Mac runs that Mac's race, pinned to its key; one saved for two Macs isn't dialed
    /// (`connectProblem` says why); for anything else this is false and the Viewer dials what was typed. Direct
    /// addresses only: what was typed asked for no relay or Direct Wireless. Taken over, the Viewer shows it
    /// connecting, with Cancel, until `request.finish()`; Cancel or a newer Connect makes that refuse, and nothing is
    /// dialed.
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
        let plan = ConnectPlan(typed: match, lastWorking: workingAddresses[record.fp],
                               networks: networks, sightings: lanSightings(for: record, networks: networks))
        func log(_ winner: String, _ address: HostAddress) {
            Self.logDial(winner: winner, address: address, networks: networks, order: plan.race, since: clickedAt)
        }
        SessionLog.shared.write("typed_connect", "basis=\(match.basis == .address ? "address" : "name")"
            + " typed=\(match.typed.host) host_fp=\(record.fp.prefix(16))")
        guard plan.needsRace(relay: false, link: false),
              let typedIndex = plan.race.firstIndex(where: { $0.pinKey == match.typed.pinKey }) else {
            // Only what was typed: nothing to race. A saved endpoint is still the Mac's, dialed pinned to its key.
            guard case .pinned(let address) = match.target(.unanswered, typedPresentedAnotherKey: false) else {
                return false
            }
            guard request.finish() else { return true }
            log("only", address)
            connect(record, via: address, authority: match.authority)
            return true
        }
        startRace(plan.race, fingerprint: match.pin, awaiting: match.awaited(at: typedIndex)) { model, winner in
            var outcome = ConnectPlan.Outcome.unanswered
            if case .direct(let address) = winner { outcome = .answered(address) }
            var otherKey = false
            if case .unanswered(let address?) = winner { otherKey = address.pinKey == match.typed.pinKey }
            switch match.target(outcome, typedPresentedAnotherKey: otherKey) {
            case .pinned(let address):
                guard request.finish() else { return }
                log(otherKey ? "typed-other-key-pinned" : outcome == .unanswered ? "unanswered" : "direct", address)
                model.connect(record, via: address, authority: match.authority)
            case .asTyped:
                guard request.dialAsTyped() else { return }
                log(otherKey ? "typed-other-key" : "typed", match.typed)
            }
        }
        return true
    }

    /// A session or dial pinned to a saved Mac's key was lost, and the Viewer is about to redial `target`. That
    /// address may be out of reach now (this Mac changed networks), so the Mac's paths are raced again meanwhile: the
    /// dial moves to the address that wins, and a relay or a link is held for the redial. Only ways the person's Connect
    /// allowed (`DialAuthority`), and none while the Mac's user decides whether to allow this one. `warmRelay`: the relay
    /// kept beside a failed link.
    func raceForRedial(of target: ViewerDialTarget, warmRelay: ICESession?) {
        let targetAddress = HostAddress(kind: .lan, host: target.host, port: target.port)
        guard raceTask == nil, !pathDial.isHolding, let app, !isAwaitingApproval,
              let dialed, dialed.address.pinKey == targetAddress.pinKey, dialed.authority != .endpoint,
              let record = record(fingerprint: target.fingerprint), record.fp == dialed.fingerprint else {
            warmRelay?.close()
            return
        }
        let networks = OnLinkNetworks.current()
        let plan = ConnectPlan(saved: record.addrs, lastWorking: workingAddresses[record.fp],
                               networks: networks, sightings: lanSightings(for: record, networks: networks))
        let addresses = (plan?.race ?? []).filter { address in
            guard dialed.authority.allows(address) else { return false }
            // An address pinned here to another key waits for a Connect, where "Key Changed" is confirmed first.
            let local = app.knownHosts.fingerprint(host: address.host, port: address.port)
            if case .keyChanged = HostDirectoryRules.checkPin(localFingerprint: local,
                                                              directoryFingerprint: record.fp) { return false }
            return true
        }
        let (relay, findNearby) = dialed.authority == .everyPath ? pathsBesidesAddresses(to: record) : (nil, nil)
        func isTarget(_ address: HostAddress) -> Bool { address.pinKey == targetAddress.pinKey }
        guard relay != nil || findNearby != nil || !addresses.allSatisfy(isTarget) else {
            warmRelay?.close()
            return
        }
        startRace(addresses, fingerprint: record.fp, relay: relay, findNearby: findNearby, warmRelay: warmRelay,
                  dialedAfter: .seconds(ReconnectPolicy.delaySeconds)) { model, winner in
            // Asked of the Mac's user meanwhile: only the address that asked them answers.
            guard !model.isAwaitingApproval, model.dialed?.address == dialed.address else { return winner.discard() }
            switch winner {
            case .direct(let address):
                guard !isTarget(address), // the redial gets there by itself
                      app.moveDial(host: address.host, port: address.port) else { return }
                model.dialed?.address = address
            case .relay, .link:
                model.pathDial.hold(winner, fingerprint: record.fp, host: target.host, port: target.port)
            case .unanswered:
                return
            }
            model.onRedialPathFound?()
        }
    }

    /// The ways to a saved Mac besides its addresses: the Zero-VPN relay when it is on, and Direct Wireless when the
    /// Mac was reached over it before or the user chose Search Nearby.
    private func pathsBesidesAddresses(to record: HostRecordV1)
        -> (relay: RelayDialConfiguration?, findNearby: (@Sendable () async -> LinkCandidate?)?) {
        let relay = pathDial.relay(to: record)
        guard !links.isConnected, links.isRememberedP2P(fp: record.fp) || links.askedNearby else { return (relay, nil) }
        let links = links
        return (relay, { await links.nearbyCandidate(for: record, within: ConnectionPathSelector.nearbyBudget) })
    }

    /// Runs the race. `finished` never runs for one that was ended (`cancelProbe`).
    private func startRace(_ addresses: [HostAddress], fingerprint: String, awaiting: AddressProbeRule.Awaited? = nil,
                           relay: RelayDialConfiguration? = nil,
                           findNearby: (@Sendable () async -> LinkCandidate?)? = nil, warmRelay: ICESession? = nil,
                           dialedAfter delay: Duration = .zero,
                           finished: @escaping (HostDirectoryModel, ViewerPathDial.Path) -> Void) {
        raceGeneration += 1
        let generation = raceGeneration
        let identity = pathDial.identity
        raceTask = Task { [weak self] in
            let winner = await ConnectionPathSelector.select(
                addresses: addresses, fingerprint: fingerprint, identity: identity,
                deviceName: ViewerSession.computerName, awaiting: awaiting, findNearby: findNearby, relay: relay,
                warmRelay: warmRelay, dialedAfter: delay)
            guard let self, self.raceGeneration == generation else { return winner.discard() }
            self.raceTask = nil
            self.probingRecord = nil
            finished(self, winner)
        }
    }

    /// A row's Connect at the one address the user picked: it ends a race still running for an earlier Connect too.
    func connectChosen(_ record: HostRecordV1, via address: HostAddress) {
        cancelProbe()
        connect(record, via: address, authority: .endpoint)
    }

    /// The connect window's Connect or Cancel: what follows is no dial from here until `dial` makes one.
    func connectsSuperseded() {
        cancelProbe()
        dialed = nil
    }

    /// Ends the race still running, drops a path one holds (their relays send `bye`), and clears what an earlier typed
    /// Connect had to say. Every user Connect starts with it, whatever it dials, and so do the connect window's Connect
    /// or Cancel before the Viewer checks what was typed (`connectsSuperseded`), a session that reached its Host, and
    /// one that ended for good.
    func cancelProbe() {
        cancelRace()
        pathDial.discardPending()
        connectProblem = nil
    }

    func cancelRace() {
        raceTask?.cancel()
        raceTask = nil
        raceGeneration += 1
        probingRecord = nil
    }

    /// "Connect over Direct Wireless": the Mac is listed nearby now (its tag verified against its key), so the link
    /// is dialed at once, pinned to that key. No longer listed, or refused after a failure: a normal Connect.
    func connectNearby(_ record: HostRecordV1) {
        cancelProbe()
        guard !links.isConnected else { return }
        guard let link = links.nearbyCandidate(for: record) else {
            // (`connect` comes back here for a Mac with no address, still listed while its link is refused)
            if !record.addrs.isEmpty { connect(record) }
            return
        }
        let saved = Self.dialOrder(record.addrs, lastWorking: workingAddresses[record.fp]).first
        // The Viewer dials an address. A Mac paired only over Direct Wireless has none: its name stands in for one,
        // and is never pinned.
        let address = saved ?? HostAddress(kind: .lan, host: link.name, port: HostAddress.defaultPort)
        pathDial.hold(.link(link, standby: nil), fingerprint: record.fp, host: address.host, port: address.port)
        if saved == nil {
            dial(record, via: address, authority: .everyPath)
        } else {
            connect(record, via: address, authority: .everyPath)
        }
    }

    /// "Search Nearby": browse peer-to-peer Wi-Fi for saved Macs with Direct Wireless on, until the next session.
    func searchNearby() {
        links.searchNearby()
    }

    /// The saved Mac is listed over Direct Wireless now (its tag verified against its key).
    func isNearby(_ record: HostRecordV1) -> Bool {
        links.directRows.contains { $0.match == .saved(fingerprint: record.fp) }
    }

    /// Dials a directory host at one address, pinned to its key. An address with no pin here takes the directory's;
    /// one pinned here to another key waits for "Key Changed" to be confirmed.
    private func connect(_ record: HostRecordV1, via address: HostAddress, authority: DialAuthority) {
        guard let app else { return }
        let local = app.knownHosts.fingerprint(host: address.host, port: address.port)
        switch HostDirectoryRules.checkPin(localFingerprint: local, directoryFingerprint: record.fp) {
        case .matches:
            dial(record, via: address, authority: authority)
        case .newHost:
            // Nothing pinned here: the directory's key is. Other spellings of the address holding keys that disagree
            // (an older Viewer's) are left for the user to settle; the dial still pins the directory's key.
            _ = try? app.knownHosts.seed(host: address.host, port: address.port, fingerprint: record.fp)
            dial(record, via: address, authority: authority)
        case .keyChanged(let localFP, _):
            pendingPinConflict = PinConflict(record: record, address: address, localFingerprint: localFP,
                                             authority: authority)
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
        dial(conflict.record, via: conflict.address, authority: conflict.authority)
    }

    private func dial(_ record: HostRecordV1, via address: HostAddress, authority: DialAuthority) {
        dialed = (address, record.fp, authority)
        app?.connect(host: address.host, port: address.port, fingerprint: record.fp, name: record.name)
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
                                             lastWorking: model.workingAddresses[record.fp]).first,
                                         probing: model.probingRecord == record.recordName,
                                         autoUnlock: model.autoUnlockOn(record),
                                         nearby: model.isNearby(record),
                                         onConnectAll: { model.connect(record) },
                                         onConnect: { model.connectChosen(record, via: $0) },
                                         onConnectNearby: { model.connectNearby(record) },
                                         onShowConflict: { model.shownKeyConflict = $0 },
                                         onAutoUnlock: { model.autoUnlockRecord = record },
                                         onCurtainOnConnect: { model.setCurtainOnConnect(for: record.fp, $0) },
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

/// One saved Mac: double-click or Connect tries every way to it; the context menu dials one.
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
                .disabled(!canConnect)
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

    private var canConnect: Bool { !probing && (nearby || !record.addrs.isEmpty) }

    private func connect() {
        if canConnect { onConnectAll() }
    }
}
