// darko-display (MIT).
import DarkoRelay
import DarkoTestSupport
import Network
import Testing

@Suite struct PathMonitorTests {
    @Test func localNetworkMeansWiFiOrEthernet() {
        #expect(NetworkSnapshot(status: .satisfied, interfaces: [.wifi]).hasLocalNetwork)
        #expect(NetworkSnapshot(status: .satisfied, interfaces: [.wiredEthernet, .other]).hasLocalNetwork)
        #expect(!NetworkSnapshot(status: .satisfied, interfaces: [.cellular, .other]).hasLocalNetwork)
    }

    @Test func liveMonitorReportsTheCurrentPath() async {
        let monitor = PathMonitor()
        let seen = Locked<NetworkSnapshot?>(nil)
        monitor.start { snapshot in seen.set(snapshot) }
        defer { monitor.cancel() }
        #expect(await eventually(5) { seen.get() != nil })
        #expect(monitor.current == seen.get())
    }
}
