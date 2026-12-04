// Darko Viewer: the input lease's pause (Astra §9). While the lease holds input back (`DarkoViewerSession`
// `inputLeasePaused`: the lease aged out, or the Host moved to a new generation after a wake), a small pill at the top
// of the session window says so: "Connection paused" or "Resyncing with the Mac…". It never takes a click or the
// keyboard, and goes as soon as the Host acknowledges the resync.

import AppKit
import SwiftUI

@MainActor
final class InputLeaseHUD {
    private var panel: NSPanel?
    private var hosting: NSHostingView<InputLeasePill>?
    private weak var parent: NSWindow?
    private var shownText: String?

    func show(_ text: String) {
        guard let parent = NSApp.mainWindow ?? NSApp.keyWindow, !(parent is NSPanel) else { return }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        hosting?.rootView = InputLeasePill(text: text)
        if self.parent !== parent {
            self.parent?.removeChildWindow(panel)
            parent.addChildWindow(panel, ordered: .above)
            self.parent = parent
        }
        place(panel, over: parent)
        panel.orderFront(nil)
        if shownText != text {
            shownText = text
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: text,
                                            .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
    }

    func hide() {
        shownText = nil
        guard let panel else { return }
        parent?.removeChildWindow(panel)
        parent = nil
        panel.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
                            defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.fullScreenAuxiliary, .transient, .ignoresCycle]
        let hosting = NSHostingView(rootView: InputLeasePill(text: ""))
        panel.contentView = hosting
        self.hosting = hosting
        return panel
    }

    /// Centred at the top of the window's content, below any title bar.
    private func place(_ panel: NSPanel, over parent: NSWindow) {
        let size = hosting?.fittingSize ?? NSSize(width: 220, height: 40)
        let content = parent.convertToScreen(parent.contentLayoutRect)
        let origin = NSPoint(x: content.midX - size.width / 2, y: content.maxY - size.height - 12)
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
    }
}

struct InputLeasePill: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "pause.circle.fill")
            .font(.callout.weight(.medium))
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.orange.opacity(0.6)))
            .shadow(radius: 4, y: 1)
            .padding(6)
            .fixedSize()
    }
}
