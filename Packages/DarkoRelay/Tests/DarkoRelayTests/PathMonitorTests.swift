// darko-display (MIT).
import DarkoRelay
import DarkoTestSupport
import Network
import Testing

@Suite struct PathMonitorTests {
    @Test func localNetworkMeansWiFiOrEthernet() {
        let wifi = NetworkSnapshot.Interface(.wifi, name: "en0")
        let ethernet = NetworkSnapshot.Interface(.wiredEthernet, name: "en1")
        let tunnel = NetworkSnapshot.Interface(.other, name: "utun0")
        let cellular = NetworkSnapshot.Interface(.cellular, name: "pdp_ip0")
        #expect(NetworkSnapshot(status: .satisfied, availableInterfaces: [wifi]).hasLocalNetwork)
        #expect(NetworkSnapshot(status: .satisfied, availableInterfaces: [ethernet, tunnel]).hasLocalNetwork)
        #expect(!NetworkSnapshot(status: .satisfied, availableInterfaces: [cellular, tunnel]).hasLocalNetwork)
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
