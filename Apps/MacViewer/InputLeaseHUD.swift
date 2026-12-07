// Darko Viewer: the input lease's pause (Astra §9). While the lease holds input back (`DarkoViewerSession`
// `inputLeasePaused`: the lease aged out, or the Host moved to a new generation after a wake), a small pill at the top
// of the session's picture says so: "Connection paused" or "Resyncing with the Mac…". It never takes a click or the
// keyboard, and goes as soon as the Host acknowledges the resync.
//
// Wave 10C: drawn inside the session window by the Viewer (`ViewerAppControls.showSessionStatus`, a pill in its
// `CanvasView`), no longer a child panel of its own: it moves, resizes and goes full screen with the picture, makes no
// window at the moment input pauses, and goes with the session window. A pause before that window opens shows as it
// does.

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
