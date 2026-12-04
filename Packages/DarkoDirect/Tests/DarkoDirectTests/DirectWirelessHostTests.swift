// darko-display (MIT). The Host's Direct Wireless rules (M3 blueprint §3.1, §3.3): which peers count as AWDL, when
// the listener exists, the pending-path cap, the re-advertise delay and the pairing window's admission. The shell is
// driven with a fake advertiser (a real listener would turn AWDL on on the test machine) and injected attach hooks.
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
        var starts: [(name: String, txt: [String: String])] = []
        var stops = 0
        var accept: (@MainActor (NWConnection) -> Void)?
        var isUp: Bool { accept != nil }

        func start(name: String, txt: [String: String], accept: @escaping @MainActor (NWConnection) -> Void) throws {
            starts.append((name, txt))
            self.accept = accept
        }

        func stop() {
            stops += 1
            accept = nil
        }
    }

    @MainActor final class HookRecorder {
        var local: [any PacketTransport] = []
        var remote: [any PacketTransport] = []
        var liveCancels = 0
    }

    @Test @MainActor func hostRoutesAdmissionsToTheRightHook() async throws {
        let suite = "darko-direct-host-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let advertiser = FakeAdvertiser()
        let hooks = HookRecorder()
        let host = DirectWirelessHost(
            fingerprint: Self.fp,
            hooks: .init(attachLocalPath: { hooks.local.append($0) }, attachRemotePath: { hooks.remote.append($0) },
                         cancelLiveSession: { hooks.liveCancels += 1 }),
            defaults: defaults, advertiseDelay: .milliseconds(50), computerName: { "Test Mac" },
            advertiser: advertiser)
        defer { host.stop() }
        host.start()
        try await Task.sleep(for: .milliseconds(150))
        #expect(advertiser.starts.isEmpty, "off by default")
        #expect(!host.isEnabled)

        host.setEnabled(true)
        #expect(defaults.bool(forKey: DirectWirelessHost.enabledDefaultsKey))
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
    #endif
}
