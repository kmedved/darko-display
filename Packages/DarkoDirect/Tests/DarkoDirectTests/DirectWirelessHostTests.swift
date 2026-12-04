// darko-display (MIT). The Host's Direct Wireless rules (M3 blueprint §3.1, §3.3): which peers count as AWDL, when
// the listener exists, the pending-path cap, the re-advertise delay, the pairing window's admission, the idle
// name-and-tag rotation and a failed listener's retries. The shell is driven with a fake advertiser (a real listener
// would turn AWDL on on the test machine), injected attach hooks and shortened timings.
@testable import DarkoDirect
import Foundation
import GlassActTransport
import Network
import Testing

struct DirectWirelessHostTests {
    static let fp = String(repeating: "ab", count: 32)
    let t0 = ContinuousClock.now

    // MARK: Peer-to-peer scope

    @Test func onlyAWDLAndLLWPeersAreAccepted() {
        func endpoint(_ host: String) -> NWEndpoint { .hostPort(host: NWEndpoint.Host(host), port: 5000) }
        #expect(LinkScope.isPeerToPeer(endpoint: endpoint("fe80::1%awdl0")))
        #expect(LinkScope.isPeerToPeer(endpoint: endpoint("fe80::1c2:3ff:fe04:506%llw0")))
        #expect(!LinkScope.isPeerToPeer(endpoint: endpoint("fe80::1%en0")))
        #expect(!LinkScope.isPeerToPeer(endpoint: endpoint("127.0.0.1")))
        #expect(!LinkScope.isPeerToPeer(endpoint: endpoint("192.168.1.7")))
        #expect(!LinkScope.isPeerToPeer(endpoint: endpoint("::1")))
        // The text fallback (an endpoint as Network.framework prints it).
        #expect(LinkScope.scope(text: "fe80::1%awdl0.5000") == "awdl0")
        #expect(LinkScope.scope(text: "[fe80::1%llw0]:5000") == "llw0")
        #expect(LinkScope.scope(text: "fe80::1%en0.5000") == "en0")
        #expect(LinkScope.scope(text: "127.0.0.1:5000") == nil)
        #expect(LinkScope.scope(text: "fe80::1%") == nil)
        #expect(LinkScope.isPeerToPeer(interfaceName: "awdl0") && LinkScope.isPeerToPeer(interfaceName: "llw0"))
        #expect(!LinkScope.isPeerToPeer(interfaceName: "en0") && !LinkScope.isPeerToPeer(interfaceName: "anpi0"))
    }

    // MARK: Lifecycle

    @Test func offByDefaultAndAdvertisesAfterTheDelay() {
        var core = DirectWirelessHostCore()
        #expect(!core.enabled && !core.wantsListener)
        #expect(core.tick(now: t0 + .seconds(60)).isEmpty, "off: never a listener")
        #expect(core.admit(isPeerToPeer: true, openPaths: 0, now: t0) == .reject(.notListening))

        #expect(core.setEnabled(true, now: t0).isEmpty, "the toggle advertises 1.5 s later, not at once")
        #expect(core.nextDeadline == t0 + .milliseconds(1500))
        #expect(core.tick(now: t0 + .milliseconds(1499)).isEmpty)
        #expect(core.tick(now: t0 + .milliseconds(1500)) == [.startListener(pairing: false)])
        #expect(core.listening)
        #expect(core.tick(now: t0 + .seconds(5)).isEmpty, "once")
    }

    @Test func listenerIsDownDuringANonAWDLSession() {
        var core = DirectWirelessHostCore()
        _ = core.setEnabled(true, now: t0)
        _ = core.tick(now: t0 + .seconds(2))
        #expect(core.sessionBegan(kind: .udp, now: t0 + .seconds(3)) == [.stopListener])
        #expect(!core.listening && !core.wantsListener)
        #expect(core.tick(now: t0 + .seconds(60)).isEmpty)
        #expect(core.admit(isPeerToPeer: true, openPaths: 0, now: t0 + .seconds(60)) == .reject(.notListening))
        // Ends: re-advertise 1.5 s later, not at once.
        let end = t0 + .seconds(100)
        #expect(core.sessionEnded(now: end).isEmpty)
        #expect(core.tick(now: end + .milliseconds(1499)).isEmpty)
        #expect(core.tick(now: end + .milliseconds(1500)) == [.startListener(pairing: false)])

        // USB and ICE sessions take it down too; an AWDL session keeps it.
        for kind in [PacketPathInfo.Kind.usb, .ice] {
            var c = DirectWirelessHostCore()
            _ = c.setEnabled(true, now: t0)
            _ = c.tick(now: t0 + .seconds(2))
            #expect(c.sessionBegan(kind: kind, now: t0 + .seconds(3)) == [.stopListener])
        }
        var awdl = DirectWirelessHostCore()
        _ = awdl.setEnabled(true, now: t0)
        _ = awdl.tick(now: t0 + .seconds(2))
        #expect(awdl.sessionBegan(kind: .peerToPeer, now: t0 + .seconds(3)).isEmpty)
        #expect(awdl.listening)
        #expect(awdl.sessionEnded(now: t0 + .seconds(4)).isEmpty && awdl.listening && awdl.advertiseAt == nil)
        // A session that begins before the delayed advertisement cancels it.
        var early = DirectWirelessHostCore()
        _ = early.setEnabled(true, now: t0)
        #expect(early.sessionBegan(kind: .udp, now: t0 + .seconds(1)).isEmpty)
        #expect(early.tick(now: t0 + .seconds(2)).isEmpty && early.advertiseAt == nil)
    }

    @Test func turningOffEndsTheAWDLSessionToo() {
        var core = DirectWirelessHostCore()
        _ = core.setEnabled(true, now: t0)
        _ = core.tick(now: t0 + .seconds(2))
        _ = core.sessionBegan(kind: .peerToPeer, now: t0 + .seconds(3))
        #expect(core.setEnabled(false, now: t0 + .seconds(4)) == [.stopListener, .cancelLiveSession])
        // Off during a LAN session: nothing of ours to end.
        var lan = DirectWirelessHostCore()
        _ = lan.setEnabled(true, now: t0)
        _ = lan.tick(now: t0 + .seconds(2))
        _ = lan.sessionBegan(kind: .udp, now: t0 + .seconds(3))
        #expect(lan.setEnabled(false, now: t0 + .seconds(4)).isEmpty)
        // Back on re-advertises after the delay.
        #expect(core.setEnabled(true, now: t0 + .seconds(5)).isEmpty)
        #expect(core.tick(now: t0 + .milliseconds(6499)).isEmpty)
    }

    @Test func pendingAWDLPathsAreCappedAtTwo() {
        var core = DirectWirelessHostCore()
        _ = core.setEnabled(true, now: t0)
        _ = core.tick(now: t0 + .seconds(2))
        let now = t0 + .seconds(3)
        #expect(core.admit(isPeerToPeer: true, openPaths: 0, now: now) == .attachRemote)
        #expect(core.admit(isPeerToPeer: true, openPaths: 1, now: now) == .attachRemote)
        #expect(core.admit(isPeerToPeer: true, openPaths: 2, now: now) == .reject(.pendingCap))
        #expect(core.admit(isPeerToPeer: false, openPaths: 0, now: now) == .reject(.notPeerToPeer))
        // The live AWDL session's own path isn't pending.
        _ = core.sessionBegan(kind: .peerToPeer, now: now)
        #expect(core.admit(isPeerToPeer: true, openPaths: 2, now: now) == .attachRemote)
        #expect(core.admit(isPeerToPeer: true, openPaths: 3, now: now) == .reject(.pendingCap))
    }

    @Test func pairingWindowAdmitsLocallyThenExpires() {
        var core = DirectWirelessHostCore()
        _ = core.setEnabled(true, now: t0)
        _ = core.tick(now: t0 + .seconds(2))
        #expect(core.admit(isPeerToPeer: true, openPaths: 0, now: t0 + .seconds(2)) == .attachRemote)

        let open = t0 + .seconds(10)
        #expect(core.openPairingWindow(now: open) == [.stopListener], "re-registers with p=1 and n")
        #expect(core.admit(isPeerToPeer: true, openPaths: 0, now: open) == .reject(.notListening))
        #expect(core.tick(now: open + .milliseconds(1500)) == [.startListener(pairing: true)])
        #expect(core.admit(isPeerToPeer: true, openPaths: 0, now: open + .seconds(2)) == .attachLocal)

        let expiry = open + .seconds(300)
        #expect(core.nextDeadline == expiry)
        #expect(core.tick(now: expiry) == [.stopListener])
        #expect(core.admit(isPeerToPeer: true, openPaths: 0, now: expiry) == .reject(.notListening))
        #expect(core.tick(now: expiry + .milliseconds(1500)) == [.startListener(pairing: false)])
        #expect(core.admit(isPeerToPeer: true, openPaths: 0, now: expiry + .seconds(2)) == .attachRemote)

        // Only while on.
        var off = DirectWirelessHostCore()
        #expect(off.openPairingWindow(now: t0).isEmpty && off.pairingUntil == nil)
    }

    @Test func advertisementNeverNamesTheMacOutsideThePairingWindow() throws {
        let nonce: [UInt8] = [0, 1, 2, 3, 4, 5, 6, 7]
        let closed = DirectWirelessHostCore.txtRecord(fingerprint: Self.fp, nonce: nonce, pairing: false,
                                                      computerName: "Alex’s MacBook Pro")
        #expect(closed == ["v": "1", "t": "AAECAwQFBgcuTr--WURJow"])
        let open = DirectWirelessHostCore.txtRecord(fingerprint: Self.fp, nonce: nonce, pairing: true,
                                                    computerName: String(repeating: "é", count: 40))
        #expect(open["p"] == "1" && open["v"] == "1" && open["t"] == closed["t"])
        let name = try #require(open["n"])
        #expect(name.utf8.count <= 63 && name.utf8.count == 62, "cut on a character boundary")
        var generator = SystemRandomNumberGenerator()
        let instance = DirectWirelessHostCore.instanceName(using: &generator)
        #expect(instance.hasPrefix("Darko ") && instance.count == 12)
        #expect(instance.dropFirst(6).allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber) })
    }

    // MARK: The shell, with a fake advertiser

    #if os(macOS)
    @MainActor final class FakeAdvertiser: DirectWirelessAdvertiser {
        enum Event: Equatable { case start, stop }

        var starts: [(name: String, txt: [String: String])] = []
        var stops = 0
        /// Successful starts and every stop, timed.
        var timeline: [(event: Event, at: ContinuousClock.Instant)] = []
        /// Every `start` call, thrown or not.
        var attempts = 0
        /// The next this many starts throw (a listener that can't be built).
        var throwingStarts = 0
        var accept: (@MainActor (NWConnection) -> Void)?
        var onFailed: (@Sendable (String) -> Void)?
        var isUp: Bool { accept != nil }

        func start(name: String, txt: [String: String], accept: @escaping @MainActor (NWConnection) -> Void,
                   onFailed: @escaping @Sendable (String) -> Void) throws {
            attempts += 1
            if throwingStarts > 0 {
                throwingStarts -= 1
                throw FakeAdvertiserError.cannotListen
            }
            starts.append((name, txt))
            timeline.append((.start, .now))
            self.accept = accept
            self.onFailed = onFailed
        }

        func stop() {
            stops += 1
            timeline.append((.stop, .now))
            accept = nil
            onFailed = nil
        }

        /// The up listener reports `.failed`, as `NWListenerAdvertiser` does.
        func fail(_ reason: String = "dns(-65563)") { onFailed?(reason) }
    }

    enum FakeAdvertiserError: Error { case cannotListen }

    @MainActor final class HookRecorder {
        var local: [any PacketTransport] = []
        var remote: [any PacketTransport] = []
        var liveCancels = 0
        var status: [String] = []
    }

    /// A `DirectWirelessHost` on a fake advertiser and a throwaway defaults suite (off until `setEnabled(true)`).
    @MainActor struct Rig {
        let advertiser: FakeAdvertiser
        let hooks: HookRecorder
        let host: DirectWirelessHost
        private let defaults: UserDefaults
        private let suite: String

        init(advertiseDelay: Duration = .milliseconds(50),
             idleRotationInterval: Duration = DirectWirelessHostCore.idleRotationInterval,
             failureRetryBase: Duration = DirectWirelessHostCore.failureRetryBase,
             failureRetryMax: Duration = DirectWirelessHostCore.failureRetryMax) throws {
            let suite = "darko-direct-host-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            let advertiser = FakeAdvertiser()
            let hooks = HookRecorder()
            host = DirectWirelessHost(
                fingerprint: DirectWirelessHostTests.fp,
                hooks: .init(attachLocalPath: { hooks.local.append($0) },
                             attachRemotePath: { hooks.remote.append($0) },
                             cancelLiveSession: { hooks.liveCancels += 1 },
                             onStatus: { hooks.status.append($0) }),
                defaults: defaults, advertiseDelay: advertiseDelay, idleRotationInterval: idleRotationInterval,
                failureRetryBase: failureRetryBase, failureRetryMax: failureRetryMax, computerName: { "Test Mac" },
                advertiser: advertiser)
            self.suite = suite
            self.defaults = defaults
            self.advertiser = advertiser
            self.hooks = hooks
        }

        var isPersistedOn: Bool { defaults.bool(forKey: DirectWirelessHost.enabledDefaultsKey) }

        func tearDown() {
            host.stop()
            defaults.removePersistentDomain(forName: suite)
        }
    }

    /// Timestamps are taken a few microseconds after the core's `now`: the gaps below allow for that.
    static let slack: Duration = .milliseconds(20)

    @Test @MainActor func hostRoutesAdmissionsToTheRightHook() async throws {
        let rig = try Rig()
        defer { rig.tearDown() }
        let (host, advertiser, hooks) = (rig.host, rig.advertiser, rig.hooks)
        host.start()
        try await Task.sleep(for: .milliseconds(150))
        #expect(advertiser.starts.isEmpty, "off by default")
        #expect(!host.isEnabled)

        host.setEnabled(true)
        #expect(rig.isPersistedOn)
        #expect(advertiser.starts.isEmpty, "not at once")
        #expect(await eventually(2) { advertiser.isUp })
        let first = try #require(advertiser.starts.last)
        #expect(first.name.hasPrefix("Darko "))
        #expect(Set(first.txt.keys) == ["v", "t"])
        #expect(P2PTag.verify(first.txt["t"] ?? "", fingerprint: Self.fp))

        func feed(_ host: String) {
            advertiser.accept?(NWConnection(to: .hostPort(host: NWEndpoint.Host(host), port: 5000), using: .udp))
        }
        feed("fe80::1%awdl0")
        #expect(hooks.remote.count == 1 && hooks.local.isEmpty)
        #expect((hooks.remote.first as? NWPacketTransport)?.requestedKind == .peerToPeer)
        feed("fe80::1%en0")
        feed("127.0.0.1")
        #expect(hooks.remote.count == 1 && hooks.local.isEmpty, "the LAN belongs to the QUIC listener")
        feed("fe80::2%llw0")
        #expect(hooks.remote.count == 2)
        feed("fe80::3%awdl0")
        #expect(hooks.remote.count == 2, "two AWDL paths pending: the third is refused")
        hooks.remote.forEach { $0.cancel() }
        feed("fe80::4%awdl0")
        #expect(hooks.remote.count == 3, "cancelled paths no longer count")
        hooks.remote.forEach { $0.cancel() }

        // The pairing window: down, then up again with p=1 and n, admitting locally.
        host.openPairingWindow()
        #expect(host.isPairingWindowOpen && !advertiser.isUp)
        #expect(await eventually(2) { advertiser.isUp })
        let pairing = try #require(advertiser.starts.last)
        #expect(pairing.txt["p"] == "1" && pairing.txt["n"] == "Test Mac")
        #expect(pairing.name != first.name, "a fresh random name")
        feed("fe80::5%awdl0")
        #expect(hooks.local.count == 1 && hooks.remote.count == 3)
        hooks.local.forEach { $0.cancel() }

        // A LAN session takes the listener down; its end brings it back.
        host.sessionBegan(kind: .udp)
        #expect(!advertiser.isUp)
        host.sessionEnded()
        #expect(await eventually(2) { advertiser.isUp })

        // Off during an AWDL session ends that session too.
        host.sessionBegan(kind: .peerToPeer)
        #expect(advertiser.isUp)
        host.setEnabled(false)
        #expect(!advertiser.isUp && hooks.liveCancels == 1)
        try await Task.sleep(for: .milliseconds(150))
        #expect(!advertiser.isUp, "stays down")
    }

    // MARK: Idle rotation

    @Test @MainActor func idleRotationRotatesInstanceNameAndTagAfterGap() async throws {
        // The rule, at the real timings: 15 min after it came up, down; 1.5 s later up again (fresh name and tag).
        #expect(DirectWirelessHostCore.idleRotationInterval == .seconds(900))
        var core = DirectWirelessHostCore()
        _ = core.setEnabled(true, now: t0)
        let up = t0 + .milliseconds(1500)
        #expect(core.tick(now: up) == [.startListener(pairing: false)])
        let due = up + .seconds(900)
        #expect(core.rotateAt == due && core.nextDeadline == due)
        #expect(core.tick(now: due - .milliseconds(1)).isEmpty && core.listening)
        #expect(core.tick(now: due) == [.stopListener], "down first: mDNS drops the old record")
        #expect(!core.listening && core.rotateAt == nil)
        #expect(core.admit(isPeerToPeer: true, openPaths: 0, now: due) == .reject(.notListening))
        #expect(core.nextDeadline == due + .milliseconds(1500))
        #expect(core.tick(now: due + .milliseconds(1499)).isEmpty, "the advertise delay, as for any re-advertisement")
        #expect(core.tick(now: due + .milliseconds(1500)) == [.startListener(pairing: false)])
        #expect(core.rotateAt == due + .milliseconds(1500) + .seconds(900), "and again 15 min later")
        // A Mac asleep past the deadline (the continuous clock counts sleep) rotates on its first tick.
        let late = due + .seconds(8 * 3600)
        #expect(core.tick(now: late) == [.stopListener])
        #expect(core.tick(now: late + .milliseconds(1500)) == [.startListener(pairing: false)])

        // The shell: a new random instance name and a new nonce each time, every tag still this Host's.
        let delay = Duration.milliseconds(100)
        let interval = Duration.milliseconds(300)
        let rig = try Rig(advertiseDelay: delay, idleRotationInterval: interval)
        defer { rig.tearDown() }
        let advertiser = rig.advertiser
        rig.host.start()
        rig.host.setEnabled(true)
        #expect(await eventually(10) { advertiser.starts.count >= 3 }, "rotates, and keeps rotating")
        let starts = Array(advertiser.starts.prefix(3))
        let names = starts.map(\.name)
        let tags = starts.map { $0.txt["t"] ?? "" }
        #expect(Set(names).count == 3, "a fresh random instance name each time")
        #expect(names.allSatisfy { $0.hasPrefix("Darko ") && $0.count == 12 })
        #expect(Set(tags).count == 3, "a fresh nonce each time")
        #expect(tags.allSatisfy { P2PTag.verify($0, fingerprint: Self.fp) }, "every tag still this Host's")
        #expect(starts.allSatisfy { Set($0.txt.keys) == ["v", "t"] }, "idle: never p or n")
        // Up for the interval, then down for the advertise delay, then up again.
        let timeline = Array(advertiser.timeline.prefix(4))
        #expect(timeline.map(\.event) == [.start, .stop, .start, .stop])
        #expect(timeline[1].at - timeline[0].at >= interval - Self.slack)
        #expect(timeline[2].at - timeline[1].at >= delay - Self.slack)
        #expect(timeline[3].at - timeline[2].at >= interval - Self.slack)
        #expect(rig.host.advertisedName == (advertiser.isUp ? advertiser.starts.last?.name : nil))
    }

    @Test @MainActor func idleRotationSuppressedDuringActiveSessionAndPairingWindow() async throws {
        let up = t0 + .milliseconds(1500)
        let due = up + .seconds(900)
        // An AWDL session: its listener stays up with its name and tag however long it lasts; nothing is even
        // scheduled. Its end rotates an overdue one at once.
        var awdl = DirectWirelessHostCore()
        _ = awdl.setEnabled(true, now: t0)
        _ = awdl.tick(now: up)
        #expect(awdl.sessionBegan(kind: .peerToPeer, now: up + .seconds(60)).isEmpty)
        #expect(awdl.rotationDue == nil && awdl.nextDeadline == nil)
        #expect(awdl.tick(now: due).isEmpty && awdl.tick(now: due + .seconds(3600)).isEmpty && awdl.listening)
        let end = due + .seconds(3600)
        #expect(awdl.sessionEnded(now: end) == [.stopListener], "overdue: rotates as the session ends")
        #expect(awdl.tick(now: end + .milliseconds(1500)) == [.startListener(pairing: false)])
        #expect(awdl.rotateAt == end + .milliseconds(1500) + .seconds(900))
        // One that ends before the rotation is due leaves its time alone.
        var short = DirectWirelessHostCore()
        _ = short.setEnabled(true, now: t0)
        _ = short.tick(now: up)
        _ = short.sessionBegan(kind: .peerToPeer, now: up + .seconds(60))
        #expect(short.sessionEnded(now: up + .seconds(120)).isEmpty && short.nextDeadline == due)
        #expect(short.tick(now: due) == [.stopListener])
        // A LAN session: the listener is down, nothing to rotate; its end brings a fresh one with a fresh time.
        var lan = DirectWirelessHostCore()
        _ = lan.setEnabled(true, now: t0)
        _ = lan.tick(now: up)
        #expect(lan.sessionBegan(kind: .udp, now: up + .seconds(60)) == [.stopListener])
        #expect(lan.rotateAt == nil && lan.nextDeadline == nil)
        _ = lan.sessionEnded(now: end)
        #expect(lan.tick(now: end + .milliseconds(1500)) == [.startListener(pairing: false)])
        #expect(lan.rotateAt == end + .milliseconds(1500) + .seconds(900))

        // The pairing window, with a rotation shorter than the window so one comes due inside it: never rotated.
        // Its close re-registers anyway (fresh name and tag), and the idle rotation starts over.
        var pairing = DirectWirelessHostCore(idleRotationInterval: .seconds(60))
        _ = pairing.setEnabled(true, now: t0)
        _ = pairing.tick(now: up)
        let open = up + .seconds(30)
        #expect(pairing.openPairingWindow(now: open) == [.stopListener])
        #expect(pairing.tick(now: open + .milliseconds(1500)) == [.startListener(pairing: true)])
        let expiry = open + .seconds(300)
        #expect(pairing.nextDeadline == expiry, "the rotation due at +61.5 s waits for the window")
        #expect(pairing.tick(now: open + .seconds(120)).isEmpty && pairing.listening)
        #expect(pairing.admit(isPeerToPeer: true, openPaths: 0, now: expiry - .milliseconds(1)) == .attachLocal)
        #expect(pairing.tick(now: expiry) == [.stopListener])
        #expect(pairing.tick(now: expiry + .milliseconds(1500)) == [.startListener(pairing: false)])
        #expect(pairing.nextDeadline == expiry + .milliseconds(1500) + .seconds(60), "idle again: rotation resumes")

        // The shell, at a 300 ms rotation.
        let rig = try Rig(advertiseDelay: .milliseconds(50), idleRotationInterval: .milliseconds(300))
        defer { rig.tearDown() }
        let (host, advertiser) = (rig.host, rig.advertiser)
        host.start()
        host.setEnabled(true)
        #expect(await eventually(5) { advertiser.isUp })
        host.sessionBegan(kind: .peerToPeer)
        #expect(await eventually(5) { advertiser.isUp })
        let inSession = (starts: advertiser.starts.count, stops: advertiser.stops)
        try await Task.sleep(for: .milliseconds(700))
        #expect(advertiser.isUp && advertiser.starts.count == inSession.starts && advertiser.stops == inSession.stops,
                "two intervals into the AWDL session: untouched")
        let sessionName = advertiser.starts.last?.name
        host.sessionEnded()
        #expect(!advertiser.isUp, "overdue: down as the session ends")
        #expect(await eventually(5) { advertiser.isUp })
        #expect(advertiser.starts.last?.name != sessionName)

        host.openPairingWindow()
        #expect(await eventually(5) { advertiser.isUp && advertiser.starts.last?.txt["p"] == "1" })
        let inWindow = (starts: advertiser.starts.count, stops: advertiser.stops)
        try await Task.sleep(for: .milliseconds(700))
        #expect(advertiser.isUp && advertiser.starts.count == inWindow.starts && advertiser.stops == inWindow.stops,
                "two intervals into the pairing window: untouched")
        #expect(host.isPairingWindowOpen)
        host.closePairingWindow()
        #expect(await eventually(5) { advertiser.isUp && advertiser.starts.last?.txt["p"] == nil })
        let closed = advertiser.starts.count
        #expect(await eventually(5) { advertiser.starts.count > closed }, "idle again: rotation resumes")
    }

    // MARK: Listener failure

    @Test @MainActor func advertiserFailureClearsListeningAndRetriesWithBackoff() async throws {
        var core = DirectWirelessHostCore()
        #expect((1...7).map { core.retryDelay(afterFailures: $0) } == [5, 10, 20, 40, 60, 60, 60].map(Duration.seconds))
        #expect(core.retryDelay(afterFailures: 1_000_000) == .seconds(60))
        _ = core.setEnabled(true, now: t0)
        var now = t0 + .milliseconds(1500)
        _ = core.tick(now: now)
        // Each failure: down at once, up again after 5, 10, 20, 40, 60, 60 s.
        for wait in [5, 10, 20, 40, 60, 60].map(Duration.seconds) {
            now += .seconds(30)
            #expect(core.advertiserFailed(at: now) == [.stopListener])
            #expect(!core.listening && core.rotateAt == nil && core.advertiseAt == now + wait)
            #expect(core.admit(isPeerToPeer: true, openPaths: 0, now: now) == .reject(.notListening))
            #expect(core.advertiserFailed(at: now).isEmpty, "a second report of the same failure changes nothing")
            #expect(core.tick(now: now + wait - .milliseconds(1)).isEmpty)
            now += wait
            #expect(core.tick(now: now) == [.startListener(pairing: false)])
        }
        #expect(core.failures == 6)
        // A listener that lasts until its rotation was healthy: the backoff starts over.
        #expect(core.tick(now: now + .seconds(900)) == [.stopListener] && core.failures == 0)
        now += .seconds(900) + .milliseconds(1500)
        #expect(core.tick(now: now) == [.startListener(pairing: false)])

        // Off while a retry is pending: no more retries. On again starts over (1.5 s; a failure then waits 5 s).
        now += .seconds(30)
        _ = core.advertiserFailed(at: now)
        _ = core.advertiserFailed(at: now)
        #expect(core.setEnabled(false, now: now + .seconds(1)).isEmpty, "already down")
        #expect(core.advertiseAt == nil && core.nextDeadline == nil && core.failures == 0)
        #expect(core.tick(now: now + .seconds(600)).isEmpty)
        now += .seconds(600)
        _ = core.setEnabled(true, now: now)
        now += .milliseconds(1500)
        #expect(core.tick(now: now) == [.startListener(pairing: false)])
        _ = core.advertiserFailed(at: now)
        #expect(core.advertiseAt == now + .seconds(5), "the backoff started over")

        // A non-AWDL session while a retry is pending: no retries during it; its end advertises after the delay.
        #expect(core.sessionBegan(kind: .usb, now: now + .seconds(1)).isEmpty, "already down")
        #expect(core.advertiseAt == nil && core.nextDeadline == nil && core.failures == 0)
        #expect(core.tick(now: now + .seconds(120)).isEmpty)
        now += .seconds(120)
        _ = core.sessionEnded(now: now)
        now += .milliseconds(1500)
        #expect(core.tick(now: now) == [.startListener(pairing: false)])

        // An AWDL session wants the listener: a failure during it is retried, and the session is left alone.
        now += .seconds(60)
        _ = core.sessionBegan(kind: .peerToPeer, now: now)
        #expect(core.advertiserFailed(at: now) == [.stopListener], "no .cancelLiveSession")
        #expect(core.advertiseAt == now + .seconds(5))
        #expect(core.tick(now: now + .seconds(5)) == [.startListener(pairing: false)])

        // A retry never comes sooner than the advertise delay.
        var quick = DirectWirelessHostCore(failureRetryBase: .milliseconds(100))
        _ = quick.setEnabled(true, now: t0)
        _ = quick.tick(now: t0 + .milliseconds(1500))
        _ = quick.advertiserFailed(at: t0 + .seconds(2))
        #expect(quick.advertiseAt == t0 + .seconds(2) + .milliseconds(1500))

        // The shell: retries at 100 ms, doubling to 200 ms.
        let rig = try Rig(advertiseDelay: .milliseconds(50), failureRetryBase: .milliseconds(100),
                          failureRetryMax: .milliseconds(200))
        defer { rig.tearDown() }
        let (host, advertiser) = (rig.host, rig.advertiser)
        host.start()
        host.setEnabled(true)
        #expect(await eventually(5) { advertiser.isUp })
        let firstName = host.advertisedName
        let stale = try #require(advertiser.onFailed)
        advertiser.fail()
        #expect(await eventually(5) { !host.core.listening }, "listening is cleared at once")
        #expect(!advertiser.isUp && host.advertisedName == nil && host.advertisedTXT.isEmpty && host.core.failures == 1)
        #expect(host.isEnabled, "the setting stays on")
        #expect(rig.hooks.status.contains { $0.contains("listener failed: dns(-65563); retrying in") })
        #expect(await eventually(5) { advertiser.isUp }, "retried")
        #expect(host.core.listening && host.advertisedName != nil && host.advertisedName != firstName)
        let retry = Array(advertiser.timeline.suffix(2))
        #expect(retry.map(\.event) == [.stop, .start])
        #expect(retry[1].at - retry[0].at >= .milliseconds(100) - Self.slack)

        // A late report from the listener it replaced changes nothing.
        let settled = (starts: advertiser.starts.count, stops: advertiser.stops)
        stale("late")
        try await Task.sleep(for: .milliseconds(150))
        #expect(advertiser.isUp && host.core.listening)
        #expect(advertiser.starts.count == settled.starts && advertiser.stops == settled.stops)

        // A listener that can't even be built is a failure too: retried on the same (capped) backoff, then up.
        advertiser.throwingStarts = 2
        let attempts = advertiser.attempts
        advertiser.fail()
        #expect(await eventually(5) { advertiser.isUp && advertiser.attempts == attempts + 3 })
        #expect(host.core.listening && host.core.failures == 4, "1, then this one and the two thrown starts")

        // Turned off while a retry is pending: it stays down.
        advertiser.fail()
        #expect(await eventually(5) { !host.core.listening })
        host.setEnabled(false)
        let offAttempts = advertiser.attempts
        try await Task.sleep(for: .milliseconds(400))
        #expect(!advertiser.isUp && advertiser.attempts == offAttempts && host.core.advertiseAt == nil)

        // A LAN session while a retry is pending: no retries during it; its end brings the listener back.
        host.setEnabled(true)
        #expect(await eventually(5) { advertiser.isUp })
        advertiser.fail()
        #expect(await eventually(5) { !host.core.listening })
        host.sessionBegan(kind: .udp)
        let lanAttempts = advertiser.attempts
        try await Task.sleep(for: .milliseconds(400))
        #expect(!advertiser.isUp && advertiser.attempts == lanAttempts)
        host.sessionEnded()
        #expect(await eventually(5) { advertiser.isUp })
    }
    #endif
}
