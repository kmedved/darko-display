// Darko Host: the iPhone as this Mac's microphone. DarkoEngine's `DarkoHostSession` decides who may and when it ends; here
// its sound goes to Darko Microphone (DarkoAudio's `RemoteMicFeeder`, Drivers/DarkoMicrophone), the Mac's default input
// is lent to it and given back (`DefaultInputSwitchLedger`), and the Viewer hears when an app here listens.

import AppKit
import DarkoAudioHost
import DarkoCore
import DarkoHostEngine
import Foundation
import GlassActTransport

@MainActor
final class HostRemoteMic {
    /// A `DarkoRemoteMicMode` (default: Ask).
    static let modeKey = "darko.host.remoteMicMode"

    private let feeder = RemoteMicFeeder()
    private let installer = HostMicDriverInstaller()
    private let ledger: DefaultInputSwitchLedger
    private lazy var monitor = DarkoMicMonitor { [weak self] device in self?.deviceChanged(device) }
    private var device: DarkoMicDevice?
    private var inSession = false
    private weak var darko: DarkoHostSession?

    init(log: @escaping @MainActor (String) -> Void) {
        ledger = DefaultInputSwitchLedger(system: CoreAudioDefaultInputSystem(), virtualMicUID: DarkoMicDevice.uid,
                                          directory: AppPaths.dataDirectory, log: log)
    }

    /// First thing at launch: the default input a crash left lent goes back.
    func recoverAtLaunch() { ledger.recoverAtLaunch() }

    /// Main, once (`DarkoHostExtension.hostDidLaunch`).
    func start(darko: DarkoHostSession) {
        self.darko = darko
        darko.onRemoteMicStart = { [weak self] start in self?.begin(start) ?? (.failed, "") }
        darko.onRemoteMicAudio = { [feeder] session, seq, packets in
            feeder.push(sessionID: session, seq: seq, packets: packets)
        }
        darko.onRemoteMicStop = { [weak self] in self?.end() }
        monitor.start()
    }

    /// Quit and the signals: silence, and this Mac's own microphone again, before the process goes (synchronous; any
    /// number of times).
    func end() {
        inSession = false
        feeder.end()
        ledger.restore()
    }

    private func begin(_ start: DarkoRemoteMicStart) -> (status: DarkoRemoteMicStatus, note: String) {
        guard mode != .off else { return (.disabledOnHost, "") }
        guard let device else { return (.driverMissing, "") }
        do {
            try feeder.begin(sessionID: start.sessionID, framesPerPacket: Int(start.framesPerPacket),
                             cookie: Data(start.cookie), sink: device) { [weak self] status in
                Task { @MainActor in self?.darko?.remoteMicFailed(note: Self.refused(status)) }
            }
        } catch {
            return (.failed, Self.refused(OSStatus((error as NSError).code)))
        }
        switch ledger.switchToVirtualMic() {
        case .switched:
            inSession = true
            return (.active, "")
        case .busyOtherMic(let name):
            feeder.end()
            return (.busyOtherMic, name)
        case .driverMissing:
            feeder.end()
            return (.driverMissing, "")
        case .failed:
            feeder.end()
            return (.failed, "The Mac’s default microphone couldn’t be changed.")
        }
    }

    private static func refused(_ status: OSStatus) -> String {
        "Darko Microphone doesn’t take sound from this Darko Host (\(status)). Reinstall its driver on the Mac."
    }

    /// The driver came or went, or an app started or stopped recording from it.
    private func deviceChanged(_ now: DarkoMicDevice?) {
        device = now
        report()
    }

    private func report() {
        var flags: DarkoRemoteMicFlags = []
        if let device {
            flags.insert(.driverInstalled)
            if device.isListening { flags.insert(.listeningNow) }
        }
        let reason = mode == .off ? "Off on this Mac." : device == nil ? "Install Darko Microphone from Darko Host’s menu." : ""
        darko?.sendRemoteMicCaps(DarkoRemoteMicCaps(flags: flags, mode: mode, reason: reason))
    }

    private var mode: DarkoRemoteMicMode {
        get {
            (UserDefaults.standard.object(forKey: Self.modeKey) as? Int)
                .flatMap { DarkoRemoteMicMode(rawValue: UInt8(clamping: $0)) } ?? .ask
        }
        set {
            UserDefaults.standard.set(Int(newValue.rawValue), forKey: Self.modeKey)
            report()
        }
    }

    // MARK: Status menu

    func menuItems() -> [NSMenuItem] {
        let mode = mode, driver = installer.status
        let status: (title: String, detail: String, symbol: String) = if mode == .off {
            ("Remote Mic: Off", "Viewers can’t be this Mac’s microphone", "mic.slash")
        } else if device == nil {
            ("Remote Mic: Not Installed", driver == .notInstalled ? "Needs the Darko Microphone driver"
                : "The driver is installed but not loaded: restart this Mac", "mic.badge.xmark")
        } else if inSession {
            ("Remote Mic: On", "This Mac’s apps hear the viewer’s microphone", "mic.fill")
        } else if device?.isListening == true {
            ("Remote Mic: Ready", "An app here is recording from Darko Microphone", "mic")
        } else {
            ("Remote Mic: Ready", "A viewer can be this Mac’s microphone", "mic")
        }

        func choice(_ title: String, _ value: DarkoRemoteMicMode, _ toolTip: String) -> NSMenuItem {
            ActionMenuItem(title, toolTip: toolTip, isOn: mode == value) { [weak self] in self?.mode = value }
        }
        let submenu = NSMenu(title: "Remote Mic")
        submenu.items = [
            choice("Off", .off, "No viewer can be this Mac’s microphone."),
            choice("Ask", .ask, "The person at the viewer turns their microphone on. Never for view-only keys or agents."),
            choice("Always", .always, "The viewer’s microphone turns on by itself when an app here records from Darko "
                + "Microphone, if the viewer allows that too."),
            .separator(),
        ]
        if !installer.isWorking {
            let title = switch driver {
            case .notInstalled: "Install Darko Microphone Driver…"
            case .outdated: "Update Darko Microphone Driver…"
            case .installed: "Reinstall Darko Microphone Driver…"
            }
            submenu.addItem(ActionMenuItem(title) { [installer] in installer.install() })
            if driver != .notInstalled {
                submenu.addItem(ActionMenuItem("Uninstall Darko Microphone Driver…") { [installer] in installer.uninstall() })
            }
        }
        let parent = ActionMenuItem(status.title, symbol: status.symbol, subtitle: status.detail)
        parent.submenu = submenu
        return [parent]
    }
}
