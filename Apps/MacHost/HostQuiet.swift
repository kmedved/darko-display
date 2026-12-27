// Darko Host: the session gates the request; the ledger gives the Mac its speakers back.

import AppKit
import DarkoAudioHost
import DarkoCore
import DarkoHostEngine
import GlassActTransport

@MainActor
final class HostQuiet {
    private let system: CoreAudioOutputMuteSystem
    private let ledger: OutputMuteLedger
    private weak var darko: DarkoHostSession?
    private weak var controller: HostController?
    private var inactive: DarkoQuietStatus? = .off
    private var restoredHere = false

    init(log: @escaping @MainActor (String) -> Void) {
        let system = CoreAudioOutputMuteSystem()
        self.system = system
        ledger = OutputMuteLedger(system: system, directory: AppPaths.dataDirectory, log: log)
    }

    func recoverAtLaunch() { ledger.recoverAtLaunch() }

    func start(controller: HostController, darko: DarkoHostSession) {
        self.controller = controller
        self.darko = darko
        darko.onQuietUpdate = { [weak self] status in
            self?.inactive = status
            self?.update()
        }
        darko.onQuietEnd = { [weak self] in self?.end() }
        system.observeChanges(recordedUIDs: { [weak ledger] in ledger?.recordedUIDs ?? [] }) { [weak self] in
            self?.update()
        }
    }

    func end() {
        inactive = .off
        restoredHere = false
        ledger.endSession()
    }

    func menuItem() -> NSMenuItem? {
        guard ledger.hasMutedOutput else { return nil }
        let fingerprint = controller?.connectedViewerFingerprint
        let viewer = controller?.authorizedViewers.all.first { $0.fingerprint == fingerprint }?.displayName
            ?? "the viewer"
        return ActionMenuItem("Speakers muted while \(viewer) listens", symbol: "speaker.slash",
                              toolTip: "Turn the Mac’s speakers back on") { [weak self] in
            self?.restoredHere = true
            self?.update()
        }
    }

    private func update() {
        let state: DarkoQuietState
        if let status = inactive ?? (restoredHere ? .overridden : nil) {
            state = DarkoQuietState(status: ledger.restore() ? status : .failed)
        } else {
            state = switch ledger.apply() {
            case .muted(let name): DarkoQuietState(status: .muted, deviceName: name)
            case .unsupported(let name): DarkoQuietState(status: .unsupported, deviceName: name)
            case .headphones(let name): DarkoQuietState(status: .headphones, deviceName: name)
            case .overridden(let name): DarkoQuietState(status: .overridden, deviceName: name)
            case .failed(let name): DarkoQuietState(status: .failed, deviceName: name)
            }
        }
        darko?.sendQuietState(state)
    }
}
