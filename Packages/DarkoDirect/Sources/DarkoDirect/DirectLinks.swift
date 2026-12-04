// darko-display (MIT). The Viewer's nearby links (M3 blueprint §2.4, §3.4): which Hosts it can reach over the USB
// cable or Direct Wireless, and the exact interface to pin each dial to.
//
// - USB: an always-on `_glassact._udp` browse with peer-to-peer off. Glass Act's Host registers on every interface,
//   so a cabled Mac is listed on the device's NCM interfaces (iOS `en2` and `anpi0`, both `.wiredEthernet`). Unlike
//   `NearbyHosts`, this keeps each result's `interfaces`: a dial with no interface pinned picks Wi-Fi or the cable
//   unpredictably.
// - Direct Wireless: a `_darko-p2p._udp` browse with peer-to-peer on, run only when `NearbyPolicy` allows it. A
//   result becomes a Direct row when all its interfaces are peer-to-peer and its tag verifies against a saved Host
//   (`P2PTag`), or its pairing window is open (`p=1`, showing `n`).
//
// The matching rules are pure (`DirectLinkMatching`, over `LinkListing` values) so tests cover every rule without a
// live browse; `DirectLinks` maps live `NWBrowser.Result`s onto them.
public import DarkoSync
public import Foundation
public import GlassActTransport
public import Network
public import Observation

// MARK: - Values

/// A nearby link to dial: `NWPacketTransport.dial(_:)`.
public struct LinkCandidate: Sendable, Equatable {
    /// `.usb` or `.peerToPeer`.
    public var kind: PacketPathInfo.Kind
    /// The Bonjour service (resolved on `interface` at dial time).
    public var endpoint: NWEndpoint
    /// The exact interface to pin the dial to (`en2`/`anpi0` for USB, `awdl0`/`llw0` for Direct Wireless).
    public var interface: NWInterface
    /// The Host's name, for the UI and logs.
    public var name: String
    /// When this listing on this interface first appeared (`LinkUpgradePolicy`'s settle time).
    public var listedSince: ContinuousClock.Instant

    public init(kind: PacketPathInfo.Kind, endpoint: NWEndpoint, interface: NWInterface, name: String,
                listedSince: ContinuousClock.Instant) {
        self.kind = kind
        self.endpoint = endpoint
        self.interface = interface
        self.name = name
        self.listedSince = listedSince
    }

    /// What `DirectLinks.refuse` keys on: the kind, the service and the interface.
    public var refusalKey: String {
        DirectLinkMatching.refusalKey(kind: kind, service: LinkCandidate.serviceName(endpoint), interface: interface.name)
    }

    static func serviceName(_ endpoint: NWEndpoint) -> String {
        if case .service(let name, _, _, _) = endpoint { return name }
        return endpoint.debugDescription
    }
}

/// An interface a browse result was listed on, as plain values.
public struct LinkInterface: Sendable, Hashable {
    public var name: String
    public var type: NWInterface.InterfaceType

    public init(name: String, type: NWInterface.InterfaceType) {
        self.name = name
        self.type = type
    }

    public init(_ interface: NWInterface) {
        self.init(name: interface.name, type: interface.type)
    }

    public var isWired: Bool { type == .wiredEthernet }
    public var isPeerToPeer: Bool { LinkScope.isPeerToPeer(interfaceName: name) }
}

/// One browse result, as plain values.
public struct LinkListing: Sendable, Equatable {
    /// The Bonjour instance name (Glass Act: the computer name; Direct Wireless: `"Darko <random6>"`).
    public var service: String
    public var txt: [String: String]
    public var interfaces: [LinkInterface]

    public init(service: String, txt: [String: String] = [:], interfaces: [LinkInterface]) {
        self.service = service
        self.txt = txt
        self.interfaces = interfaces
    }
}

/// A Direct Wireless row for the Connect screen.
public struct DirectRow: Sendable, Equatable, Identifiable {
    public enum Match: Sendable, Equatable {
        /// The tag verified against this saved Host.
        case saved(fingerprint: String)
        /// The Host's pairing window is open: a new Mac to pair with.
        case pairing
    }

    public var id: String { service }
    public var service: String
    /// The saved Host's name, or the pairing window's `n`.
    public var name: String
    public var match: Match

    public init(service: String, name: String, match: Match) {
        self.service = service
        self.name = name
        self.match = match
    }
}

// MARK: - Matching (pure)

public enum DirectLinkMatching {
    /// "alexs-mac-mini.local": host names compare without case, surrounding space or a trailing dot.
    public static func normalizedHost(_ host: String) -> String {
        var h = host.trimmingCharacters(in: .whitespaces).lowercased()
        while h.hasSuffix(".") { h.removeLast() }
        return h
    }

    /// The wired interface to pin a USB dial to: the first `.wiredEthernet` one named `en*` (iOS `en2` → the Mac's
    /// plain NCM `enN`), else `anpi*` (→ the Mac's restricted `anriN`). Interfaces that aren't wired never count.
    public static func usbInterface(in interfaces: [LinkInterface],
                                    skipping: (LinkInterface) -> Bool = { _ in false }) -> Int? {
        for prefix in ["en", "anpi"] {
            if let i = interfaces.firstIndex(where: { $0.isWired && $0.name.hasPrefix(prefix) && !skipping($0) }) {
                return i
            }
        }
        return nil
    }

    /// The listing and interface a USB dial to a Host uses. A listing matches by its TXT `host` against one of the
    /// Host's LAN host names; failing any such match, by its service name against `names` (the record's name, the
    /// Nearby row the user chose). `refused` skips an interface whose handshake failed lately.
    public static func usbMatch(_ listings: [LinkListing], lanHosts: [String], names: [String],
                                refused: (LinkListing, LinkInterface) -> Bool = { _, _ in false })
        -> (listing: Int, interface: Int)? {
        let hosts = Set(lanHosts.map(normalizedHost).filter { !$0.isEmpty })
        let wanted = Set(names.filter { !$0.isEmpty })
        let byHost: (LinkListing) -> Bool = { listing in
            guard let host = listing.txt["host"].map(normalizedHost), !host.isEmpty else { return false }
            return hosts.contains(host)
        }
        for rule in [byHost, { wanted.contains($0.service) }] {
            for (i, listing) in listings.enumerated() where rule(listing) {
                if let j = usbInterface(in: listing.interfaces, skipping: { refused(listing, $0) }) { return (i, j) }
            }
        }
        return nil
    }

    /// A Direct Wireless listing must include at least one peer-to-peer interface (`awdl*`/`llw*`). On shared Wi-Fi
    /// (including client-isolated hotel Wi-Fi), `NWBrowser` routinely reports `[en0, awdl0]` in one result; the dial
    /// still pins strictly to the peer-to-peer interface and the Host admits only `%awdl*`/`%llw*` packets.
    public static func isPeerToPeerListing(_ listing: LinkListing) -> Bool {
        listing.interfaces.contains(where: \.isPeerToPeer)
    }

    /// The interface to pin a Direct Wireless dial to (keeps it off en0).
    public static func peerToPeerInterface(in interfaces: [LinkInterface]) -> Int? {
        interfaces.firstIndex(where: \.isPeerToPeer)
    }

    /// The Direct row a listing makes, if any: at least one peer-to-peer interface (`awdl*`/`llw*`), `v=1`, and a
    /// tag that verifies against a saved Host (its name) or an open pairing window (`p=1`, its `n`). Anything else is
    /// hidden.
    public static func directRow(for listing: LinkListing, saved: [HostRecordV1]) -> DirectRow? {
        guard isPeerToPeerListing(listing), listing.txt["v"] == "1" else { return nil }
        let records = saved.filter { !$0.removed }
        if let tag = listing.txt["t"], let fp = P2PTag.match(tag, among: records.map(\.fp)),
           let record = records.first(where: { $0.fp == fp }) {
            return DirectRow(service: listing.service, name: record.name, match: .saved(fingerprint: fp))
        }
        guard listing.txt["p"] == "1" else { return nil }
        let name = listing.txt["n"].flatMap { $0.isEmpty ? nil : $0 } ?? listing.service
        return DirectRow(service: listing.service, name: name, match: .pairing)
    }

    /// Every Direct row: saved Hosts first, then by name.
    public static func directRows(_ listings: [LinkListing], saved: [HostRecordV1]) -> [DirectRow] {
        listings.compactMap { directRow(for: $0, saved: saved) }.sorted { a, b in
            let aSaved = a.match != .pairing, bSaved = b.match != .pairing
            if aSaved != bSaved { return aSaved }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    /// The listing and interface for a Direct Wireless dial to the Host with `fingerprint`.
    public static func peerToPeerMatch(_ listings: [LinkListing], fingerprint: String,
                                       refused: (LinkListing, LinkInterface) -> Bool = { _, _ in false })
        -> (listing: Int, interface: Int)? {
        for (i, listing) in listings.enumerated() where isPeerToPeerListing(listing) && listing.txt["v"] == "1" {
            guard let tag = listing.txt["t"], P2PTag.verify(tag, fingerprint: fingerprint),
                  let j = listing.interfaces.firstIndex(where: { $0.isPeerToPeer && !refused(listing, $0) })
            else { continue }
            return (i, j)
        }
        return nil
    }

    /// The remembered Direct Wireless Hosts with `fingerprint` first (canonical, no duplicates, at most `cap`).
    public static func remember(_ fingerprint: String, in list: [String], cap: Int = DirectLinks.rememberedCap)
        -> [String] {
        let fp = HostRecordV1.canonicalFingerprint(fingerprint)
        return Array(([fp] + list.filter { $0 != fp }).prefix(cap))
    }

    public static func refusalKey(kind: PacketPathInfo.Kind, service: String, interface: String) -> String {
        "\(kind.rawValue)|\(service)|\(interface)"
    }
}

// MARK: - Live browse

@MainActor @Observable
public final class DirectLinks {
    public nonisolated static let networkServiceType = "_glassact._udp"
    public nonisolated static let peerToPeerServiceType = "_darko-p2p._udp"
    /// `UserDefaults` [String]: fingerprints of Hosts once reached over Direct Wireless, newest first.
    public nonisolated static let rememberedDefaultsKey = "DarkoDirect.p2pHosts"
    public nonisolated static let rememberedCap = 16
    public nonisolated static let defaultRefusal: Duration = .seconds(60)

    /// What the network browse lists now.
    public private(set) var networkListings: [LinkListing] = []
    /// What the peer-to-peer browse lists now (empty while it isn't running).
    public private(set) var peerToPeerListings: [LinkListing] = []
    /// Direct Wireless rows for the Connect screen.
    public private(set) var directRows: [DirectRow] = []
    public private(set) var isBrowsingPeerToPeer = false
    public private(set) var showSearchButton = false
    public private(set) var askedNearby = false
    public private(set) var isConnected = false
    /// Fingerprints reached over Direct Wireless (`rememberP2P`).
    public private(set) var rememberedP2P: [String]
    /// Saved Hosts, for tag matching (the app keeps it equal to `CloudHostDirectory.hosts`).
    public var savedHosts: [HostRecordV1] = [] {
        didSet { recomputeRows() }
    }

    @ObservationIgnored private var networkEntries: [Entry] = []
    @ObservationIgnored private var peerToPeerEntries: [Entry] = []
    @ObservationIgnored private var firstSeen: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var refusedUntil: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private(set) var networkBrowser: NWBrowser?
    @ObservationIgnored private(set) var peerToPeerBrowser: NWBrowser?
    @ObservationIgnored private var searchingSince: ContinuousClock.Instant?
    @ObservationIgnored private var awdlSteps = 0
    @ObservationIgnored private(set) var policyWake: Task<Void, Never>?
    @ObservationIgnored private let defaults: UserDefaults

    /// One live result: its plain listing plus what a dial needs.
    private struct Entry {
        var listing: LinkListing
        var endpoint: NWEndpoint
        var interfaces: [NWInterface]
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        rememberedP2P = defaults.stringArray(forKey: Self.rememberedDefaultsKey) ?? []
    }

    /// Released without `stop()`: a started `NWBrowser` keeps browsing (and holding its sockets) until it is
    /// cancelled, and its handlers only hold this object weakly, so nothing else would ever cancel it. Nonisolated
    /// (no isolated `deinit` before macOS 15.4), which is fine: the three handles are `Sendable`, nothing else
    /// references this object any more, and `cancel()` may be called from any thread.
    deinit {
        networkBrowser?.cancel()
        peerToPeerBrowser?.cancel()
        policyWake?.cancel()
    }

    // MARK: Lifecycle

    /// Starts the network browse (always on while the app wants links) and the search clock.
    public func start() {
        guard networkBrowser == nil else { return }
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.networkServiceType, domain: "local."),
                                using: NWParameters()) // includePeerToPeer stays false
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let entries = results.compactMap(Self.entry(from:))
            MainActor.assumeIsolated { self?.updateNetwork(entries) } // started on .main
        }
        browser.start(queue: .main)
        networkBrowser = browser
        if !isConnected, searchingSince == nil { searchingSince = .now }
        evaluateNearby()
    }

    public func stop() {
        networkBrowser?.cancel()
        networkBrowser = nil
        stopPeerToPeer()
        policyWake?.cancel()
        searchingSince = nil
        networkEntries = []
        networkListings = []
        firstSeen = [:]
    }

    /// The Viewer's session went up or down: nothing browses peer-to-peer while connected, and a disconnect starts
    /// a fresh search.
    public func setConnected(_ connected: Bool) {
        guard connected != isConnected else { return }
        isConnected = connected
        if connected {
            askedNearby = false
            searchingSince = nil
        } else {
            searchingSince = .now
        }
        evaluateNearby()
    }

    /// "Search Nearby".
    public func searchNearby() {
        guard !askedNearby else { return }
        askedNearby = true
        evaluateNearby()
    }

    // MARK: Candidates

    /// The USB link to a Host: its listing on a wired interface (`en*` before `anpi*`), matched by TXT `host`
    /// against the record's LAN hosts, else by service name (`record.name`, or the Nearby row's `nearbyName`).
    public func usbCandidate(for record: HostRecordV1?, nearbyName: String?) -> LinkCandidate? {
        let lanHosts = record?.addrs.filter { $0.kind == .lan }.map(\.host) ?? []
        let names = [record?.name, nearbyName].compactMap(\.self)
        let now = ContinuousClock.now
        guard let (i, j) = DirectLinkMatching.usbMatch(
            networkEntries.map(\.listing), lanHosts: lanHosts, names: names,
            refused: { [self] listing, interface in isRefused(.usb, listing.service, interface.name, now: now) })
        else { return nil }
        return candidate(.usb, entries: networkEntries, i, j, name: record?.name ?? nearbyName)
    }

    /// The Direct Wireless link to a saved Host whose tag verifies.
    public func nearbyCandidate(for record: HostRecordV1) -> LinkCandidate? {
        let now = ContinuousClock.now
        guard let (i, j) = DirectLinkMatching.peerToPeerMatch(
            peerToPeerEntries.map(\.listing), fingerprint: record.fp,
            refused: { [self] listing, interface in isRefused(.peerToPeer, listing.service, interface.name, now: now) })
        else { return nil }
        return candidate(.peerToPeer, entries: peerToPeerEntries, i, j, name: record.name)
    }

    /// The Direct Wireless link behind a row (a pairing-window row has no record yet).
    public func candidate(for row: DirectRow) -> LinkCandidate? {
        guard let i = peerToPeerEntries.firstIndex(where: { $0.listing.service == row.service }),
              let j = DirectLinkMatching.peerToPeerInterface(in: peerToPeerEntries[i].listing.interfaces)
        else { return nil }
        return candidate(.peerToPeer, entries: peerToPeerEntries, i, j, name: row.name)
    }

    /// The path selector's link step: waits up to `budget` for a candidate of `kind` (a Direct Wireless step runs
    /// the peer-to-peer browse meanwhile, as a remembered Host's step).
    public func waitForCandidate(_ kind: PacketPathInfo.Kind, record: HostRecordV1?, nearbyName: String?,
                                 budget: Duration) async -> LinkCandidate? {
        let deadline = ContinuousClock.now + budget
        let peerToPeer = kind == .peerToPeer
        if peerToPeer {
            guard record != nil else { return nil }
            awdlSteps += 1
            evaluateNearby()
        }
        defer {
            if peerToPeer {
                awdlSteps -= 1
                evaluateNearby()
            }
        }
        while true {
            let found: LinkCandidate? = switch kind {
            case .usb: usbCandidate(for: record, nearbyName: nearbyName)
            case .peerToPeer: record.flatMap(nearbyCandidate(for:))
            case .udp, .ice: nil
            }
            if let found { return found }
            let now = ContinuousClock.now
            guard now < deadline, !Task.isCancelled else { return nil }
            try? await Task.sleep(until: min(now + .milliseconds(50), deadline), clock: .continuous)
        }
    }

    // MARK: Refusal and memory

    /// A candidate whose QUIC handshake failed is skipped for `duration`, so a redial doesn't loop on it.
    public func refuse(_ candidate: LinkCandidate, for duration: Duration = DirectLinks.defaultRefusal) {
        refusedUntil[candidate.refusalKey] = .now + duration
    }

    public func isRefused(_ candidate: LinkCandidate) -> Bool {
        guard let until = refusedUntil[candidate.refusalKey] else { return false }
        return ContinuousClock.now < until
    }

    /// A `.peerToPeer` session reached ready with this Host: the selector includes the AWDL step for it from now on.
    public func rememberP2P(fp: String) {
        rememberedP2P = DirectLinkMatching.remember(fp, in: rememberedP2P)
        defaults.set(rememberedP2P, forKey: Self.rememberedDefaultsKey)
    }

    public func isRememberedP2P(fp: String) -> Bool {
        rememberedP2P.contains(HostRecordV1.canonicalFingerprint(fp))
    }

    // MARK: - Browse plumbing

    private func candidate(_ kind: PacketPathInfo.Kind, entries: [Entry], _ i: Int, _ j: Int,
                           name: String?) -> LinkCandidate {
        let entry = entries[i]
        let key = Self.seenKey(kind, entry.listing.service, entry.listing.interfaces[j].name)
        return LinkCandidate(kind: kind, endpoint: entry.endpoint, interface: entry.interfaces[j],
                             name: name ?? entry.listing.service, listedSince: firstSeen[key] ?? .now)
    }

    private func isRefused(_ kind: PacketPathInfo.Kind, _ service: String, _ interface: String,
                           now: ContinuousClock.Instant) -> Bool {
        let key = DirectLinkMatching.refusalKey(kind: kind, service: service, interface: interface)
        guard let until = refusedUntil[key] else { return false }
        if now < until { return true }
        refusedUntil[key] = nil
        return false
    }

    private func updateNetwork(_ entries: [Entry]) {
        networkEntries = entries
        let listings = entries.map(\.listing)
        if listings != networkListings { networkListings = listings }
        noteSeen()
        evaluateNearby()
    }

    private func updatePeerToPeer(_ entries: [Entry]) {
        peerToPeerEntries = entries
        let listings = entries.map(\.listing)
        if listings != peerToPeerListings { peerToPeerListings = listings }
        noteSeen()
        recomputeRows()
    }

    /// First-seen times per (kind, service, interface); a listing that went away starts over.
    private func noteSeen() {
        let now = ContinuousClock.now
        var keys = Set<String>()
        for (kind, entries) in [(PacketPathInfo.Kind.usb, networkEntries), (.peerToPeer, peerToPeerEntries)] {
            for entry in entries {
                for interface in entry.listing.interfaces {
                    keys.insert(Self.seenKey(kind, entry.listing.service, interface.name))
                }
            }
        }
        firstSeen = firstSeen.filter { keys.contains($0.key) }
        for key in keys where firstSeen[key] == nil { firstSeen[key] = now }
    }

    private func recomputeRows() {
        let rows = DirectLinkMatching.directRows(peerToPeerListings, saved: savedHosts)
        if rows != directRows { directRows = rows }
        evaluateNearby()
    }

    private func evaluateNearby() {
        let now = ContinuousClock.now
        let listed = networkListings.count + directRows.count
        let decision = NearbyPolicy.decide(connected: isConnected, askedNearby: askedNearby, remembered: awdlSteps > 0,
                                           listed: listed, now: now, searchingSince: searchingSince)
        if decision.browseP2P { startPeerToPeer() } else { stopPeerToPeer() }
        if decision.showSearchButton != showSearchButton { showSearchButton = decision.showSearchButton }
        policyWake?.cancel()
        policyWake = nil
        if let at = NearbyPolicy.nextChange(connected: isConnected, askedNearby: askedNearby, listed: listed, now: now,
                                            searchingSince: searchingSince) {
            policyWake = Task { [weak self] in
                try? await Task.sleep(until: at, clock: .continuous)
                guard !Task.isCancelled else { return }
                self?.evaluateNearby()
            }
        }
    }

    private func startPeerToPeer() {
        guard peerToPeerBrowser == nil else { return }
        let parameters = NWParameters()
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.peerToPeerServiceType, domain: nil),
                                using: parameters)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let entries = results.compactMap(Self.entry(from:))
            MainActor.assumeIsolated { self?.updatePeerToPeer(entries) } // started on .main
        }
        browser.start(queue: .main)
        peerToPeerBrowser = browser
        isBrowsingPeerToPeer = true
    }

    private func stopPeerToPeer() {
        guard let browser = peerToPeerBrowser else { return }
        browser.cancel()
        peerToPeerBrowser = nil
        isBrowsingPeerToPeer = false
        peerToPeerEntries = []
        if !peerToPeerListings.isEmpty { peerToPeerListings = [] }
        noteSeen()
        let rows = DirectLinkMatching.directRows([], saved: savedHosts)
        if rows != directRows { directRows = rows }
    }

    private static func seenKey(_ kind: PacketPathInfo.Kind, _ service: String, _ interface: String) -> String {
        DirectLinkMatching.refusalKey(kind: kind, service: service, interface: interface)
    }

    private nonisolated static func entry(from result: NWBrowser.Result) -> Entry? {
        guard case let .service(name, _, _, _) = result.endpoint else { return nil }
        var txt: [String: String] = [:]
        if case let .bonjour(record) = result.metadata { txt = record.dictionary }
        let interfaces = result.interfaces
        return Entry(listing: LinkListing(service: name, txt: txt, interfaces: interfaces.map(LinkInterface.init)),
                     endpoint: result.endpoint, interfaces: interfaces)
    }
}
