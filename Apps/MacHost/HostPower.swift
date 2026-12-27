import GlassActTransport
import GlassActWire
import IOKit.pwr_mgt
import os

@MainActor
enum HostPower {
    private static let log = Logger(subsystem: "app.darko-display.host", category: "power")

    static func run(_ command: MacCommand, device: AuthorizedViewers.Entry, controls: any HostControls,
                    reply: @escaping @Sendable (MacCommandStatus) -> Void) {
        let name = [device.name, device.label, device.device].first { !$0.isEmpty } ?? "Unnamed device"
        log.notice("\(String(describing: command), privacy: .public) \(name, privacy: .public)")
        switch command {
        case .lock:
            controls.lockScreenNow { reply($0 ? .ok : .failed) }
        case .sleep:
            let port = IOPMFindPowerManagement(kIOMainPortDefault)
            guard port != IO_OBJECT_NULL else { return reply(.failed) }
            reply(.ok)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                IOPMSleepSystem(port)
                IOServiceClose(port)
            }
        }
    }
}
