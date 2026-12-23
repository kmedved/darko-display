// darko-display (MIT). The privacy cover: while the scene isn't active nothing of the Macs is on screen, so the
// app-switcher snapshot (taken after `.inactive`) shows a shield. Drawn synchronously from the scene phase, with no
// animation.
import SwiftUI

struct PrivacyCover: View {
    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground)
            Rectangle().fill(.ultraThinMaterial)
            VStack(spacing: 12) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(.tint)
                Text("Darko")
                    .font(.title2.weight(.semibold))
            }
            .accessibilityHidden(true)
        }
        .ignoresSafeArea()
        // Swallows every touch while it is up.
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Darko is hidden")
        .accessibilityIdentifier("darko.privacyCover")
        .transaction { $0.animation = nil }
    }

    /// The rule: the cover is up whenever the scene isn't active, or the lock says so (background, inactive).
    static func isShown(scenePhase: ScenePhase, lockCoverShown: Bool) -> Bool {
        scenePhase != .active || lockCoverShown
    }
}
