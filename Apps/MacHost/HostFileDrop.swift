import AppKit
import Carbon
import DarkoCore
import DarkoHostEngine

@MainActor
enum HostFileDrop {
    static func start(controller: HostController, darko: DarkoHostSession) {
        darko.recoverFileDropAtLaunch()
        darko.onFileAction = { [weak controller] content, action in
            guard let controller else { return .notOffered }
            if controller.isScreenLocked { return .locked }
            if controller.agentAccess.sessionIsAgent || controller.agentAccess.admit(agentInput: false) != nil {
                return .notAllowed
            }
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            let copied = switch content {
            case .png(let data): pasteboard.setData(data, forType: .png)
            case .file(let url): pasteboard.writeObjects([url as NSURL])
            case .path(let path): pasteboard.setString(path, forType: .string)
            }
            guard copied else { return .failed }
            if action == .paste {
                let command = UInt32(CGEventFlags.maskCommand.rawValue) | UInt32(NX_DEVICELCMDKEYMASK)
                let down = controller.postKey(code: kVK_ANSI_V, down: true, repeated: false, modifiers: command)
                let up = controller.postKey(code: kVK_ANSI_V, down: false, repeated: false, modifiers: command)
                if !down || !up { return .failed }
            }
            return .ok
        }
    }

    static func menuItem() -> NSMenuItem? {
        let folder = DarkoHostSession.receivedFilesFolder
        guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
        return ActionMenuItem("Show Received Files", symbol: "folder") {
            NSWorkspace.shared.open(folder)
        }
    }
}
