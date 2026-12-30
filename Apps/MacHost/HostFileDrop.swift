import AppKit
import Carbon
import DarkoCore
import DarkoHostEngine
import GlassActCore

@MainActor
enum HostFileDrop {
    static func start(controller: HostController, darko: DarkoHostSession) {
        darko.recoverFileDropAtLaunch()
        darko.copiedChangeCount = { NSPasteboard.general.changeCount }
        darko.copiedItem = {
            let pasteboard = NSPasteboard.general
            return DarkoCopiedItem(changeCount: pasteboard.changeCount, content: copied(on: pasteboard))
        }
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

    /// Get from Mac: read only when the Viewer asks. Never what a password manager marks private.
    private static func copied(on pasteboard: NSPasteboard) -> DarkoCopiedItem.Content {
        if PasteAccess.current == .alwaysDeny { return .denied }
        guard ClipboardSync.mayShare(types: pasteboard.types?.map(\.rawValue) ?? []) else { return .nothing }
        let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            as? [NSURL] ?? []
        if files.count > 1 { return .several }
        // Finder's own picture of a copied file is on the clipboard too: the file wins.
        if let file = files.first { return .file(file.filePathURL ?? file as URL) }
        return (pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff)).map { .image($0) } ?? .nothing
    }

    static func menuItem() -> NSMenuItem? {
        let folder = DarkoHostSession.receivedFilesFolder
        guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
        return ActionMenuItem("Show Received Files", symbol: "folder") {
            NSWorkspace.shared.open(folder)
        }
    }
}
