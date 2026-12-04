// darko-display (MIT). The session's clipboard (`ViewerController.pasteboard`): upstream's `IPadPasteboard`, except
// that the Mac's copies are kept out of this device's clipboard while the picture shows only in Picture in Picture
// (PiP blueprint §2.3, `PiPPolicy.onlyInPiP`): the person is in another app, which may be reading it.
import GlassActSession
import UIKit

final class SessionPasteboard: ViewerPasteboard {
    private let inner = IPadPasteboard()
    /// Main thread: whether the Mac's copies are held back now.
    var holdsBack: @MainActor @Sendable () -> Bool = { false }

    var changeCount: Int { inner.changeCount }

    func shareableText() -> String? { inner.shareableText() }

    func setText(_ text: String) {
        let check = holdsBack
        let held = MainActor.assumeIsolated { check() }
        guard !held else { return }
        inner.setText(text)
    }
}
