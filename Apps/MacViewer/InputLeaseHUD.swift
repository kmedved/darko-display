// Darko Viewer: "Connection paused" or "Resyncing with the Mac…" while the input lease holds input back
// (`DarkoViewerSession.inputLeasePaused`). The Viewer draws it inside the session window, so it moves with the picture
// and never takes a click or the keyboard.

import AppKit

@MainActor
final class InputLeaseHUD {
    private weak var app: (any ViewerAppControls)?
    private var shownText: String?

    /// The Viewer that draws the pill (`ViewerExtension.viewerDidLaunch`).
    func attach(_ app: any ViewerAppControls) {
        self.app = app
    }

    func show(_ text: String) {
        app?.showSessionStatus(text)
        guard shownText != text else { return }
        shownText = text
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text,
                                        .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    func hide() {
        shownText = nil
        app?.showSessionStatus(nil)
    }
}
