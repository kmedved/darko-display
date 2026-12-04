// darko-display (MIT). Only status and interface-kind changes count; the live monitor reports a first path.
import DarkoRelay
import Foundation
import Testing

@Suite struct PathMonitorTests {
    @Test func onlyStatusOrInterfaceKindChangesAreReported() {
        var filter = PathChangeFilter()
        func report(_ status: NetworkSnapshot.Status, _ interfaces: Set<NetworkSnapshot.Interface>) -> Bool {
            filter.shouldReport(NetworkSnapshot(status: status, interfaces: interfaces))
        }
        #expect(report(.satisfied, [.wifi]), "the first path")
        #expect(!report(.satisfied, [.wifi]), "the same path again (an isExpensive / isConstrained flip looks like this)")
        #expect(report(.satisfied, [.wifi, .other]), "a tunnel came up")
        #expect(report(.satisfied, [.cellular]), "Wi-Fi → cellular")
        #expect(report(.unsatisfied, [.cellular]), "status")
        #expect(!report(.unsatisfied, [.cellular]))
        #expect(filter.last == NetworkSnapshot(status: .unsatisfied, interfaces: [.cellular]))
    }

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
