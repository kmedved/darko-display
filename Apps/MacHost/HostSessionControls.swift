// darko-display (MIT). Darko Host: the session controls' glue between DarkoEngine's `DarkoHostSession`, which decides
// who may use them, and Glass Act: the agent's status and its Stop, the Mac's apps (`HostAppLauncher`), and composed
// text.

import DarkoCore
import DarkoHostEngine
import Foundation

@MainActor
final class HostSessionControls {
    /// The menu's and AGENT_SCOPE's word for a Stop from the Viewer.
    static let pauseReason = "paused from the viewer"

    private var launcher: HostAppLauncher?

    /// Main, once (`DarkoHostExtension.hostDidLaunch`). `peerHasControl`: the connected peer isn't View Only now (Glass
    /// Act's live verdict).
    func start(controller: HostController, darko: DarkoHostSession, peerHasControl: @escaping @MainActor () -> Bool,
               log: @escaping @MainActor (String) -> Void) {
        darko.onAgentControl = { [weak controller, pauseReason = Self.pauseReason] action in
            switch action {
            case .pause: controller?.pauseAgentFromViewer(reason: pauseReason)
            case .resume: controller?.resumeAgentFromViewer()
            }
        }
        // Every change of the agent policy, this Stop's included, and a key made View Only.
        let publish: @MainActor () -> Void = { [weak controller, weak darko] in
            guard let controller else { return }
            darko?.sendAgentStatus(DarkoAgentStatus(controller.agentAccess))
        }
        controller.addAgentAccessObserver(publish)
        publish()

        let launcher = HostAppLauncher(controls: controller, log: log)
        self.launcher = launcher
        darko.onAppListRequest = { [launcher] in await launcher.apps() }
        darko.onAppLaunch = { [launcher] launch, mayShare in
            await launcher.launch(launch, stillAllowed: peerHasControl, mayShare: mayShare)
        }
        darko.onHumanText = { [weak controller] text, pressReturn in
            controller?.postHumanText(text, pressReturn: pressReturn) ?? false
        }
    }
}

private extension DarkoAgentStatus {
    /// (`canStop` is the session's, by its peer.)
    init(_ access: AgentAccess) {
        let now = access.snapshot
        var flags: DarkoAgentFlags = []
        if now.agentActive { flags.insert(.active) }
        if now.paused { flags.insert(.paused) }
        if access.allowControl { flags.insert(.allowControl) }
        self.init(flags: flags, label: now.label, reason: now.pauseReason)
    }
}
