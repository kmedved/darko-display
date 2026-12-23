// DarkoEngine — which sound the Host captures for a session, over Glass Act's capture state. Source selection rules
// modeled on Sill's audio source policy (no Sill code copied). Pure, so every rule is a unit test.

#if os(macOS)
import CoreGraphics
import DarkoCore
import DarkoAudioHost
import Foundation

/// Everything the source choice depends on.
struct AudioSourceInputs: Equatable, Sendable {
    /// The Viewer's `AUDIO_SET.enabled`.
    var enabled: Bool
    /// The Viewer's `AUDIO_SET.source`.
    var requestSource: AudioRequestSource = .followSharedContent
    /// The shared window in single-window mode, else 0 (the full display).
    var windowID: UInt32 = 0
    /// The shared window's app, when there is one.
    var appPID: pid_t?
    var appName: String?
    /// The physical display shared (nil while nothing is captured).
    var sharedDisplayID: CGDirectDisplayID?
    /// Glass Act's virtual display for the Viewer, if one exists: never build an audio filter on it (it goes away
    /// with the session, and ScreenCaptureKit then stops the stream with −3815).
    var virtualDisplayID: CGDirectDisplayID?
    var isScreenLocked = false
    /// A headless Glass Act agent (`PeerCertificate.isAgent`): agents never get sound.
    var isAgentPeer = false
    /// The Host is waiting for the person to pick a window (single-window mode's `choosingWindow`: `windowID` still
    /// 0). Following the shared content, nothing is shared yet, so there is no sound: never the whole Mac's, which
    /// the full-display rule would otherwise pick.
    var awaitingWindowSelection = false
}

/// What the Host should capture, and how to build its filter.
struct AudioSourceDecision: Equatable, Sendable {
    /// The source for `AudioPipeline.follow`, with the display to build its filter on (0: none that is physical);
    /// nil: no sound.
    var key: AudioKey?
    /// `AUDIO_STATE.status` while there is no sound (`.off` or `.locked`); `.starting` when there is a source.
    var status: AudioCaptureStatus
    /// Why there is no sound, in the log's words (`AudioPipeline.follow(.none, reason:)`); "" with a source.
    var reason = ""
    /// What the Viewer shows (`AUDIO_STATE.problem`) when the sound is off for a reason the person didn't choose.
    var problem = ""
    /// Apps left out of the whole Mac's sound: the Viewer apps, always (a Viewer on this Mac would hear itself).
    var excludedBundleIDs: Set<String> = []
    /// Displays never to build a filter on (the virtual display).
    var avoidingDisplayIDs: Set<CGDirectDisplayID> = []

    var hasSound: Bool { key != nil && key != AudioKey.none }
}

enum AudioSourcePolicy {
    /// The Viewer apps every whole-Mac capture leaves out, so a Viewer on this Mac never hears itself, however it
    /// dialed (loopback, LAN, Bonjour, Tailscale): darko-display's Viewer, a stock Glass Act Viewer, and the
    /// Viewer beside this Host (its bundle ID with `.host` replaced by `.viewer`, the projects' convention).
    static let knownViewerBundleIDs: Set<String> = ["com.kmedved.darko-display.viewer", "app.glassact.viewer"]

    /// The decision's `reason` while a shared window's app is unknown (rule 5): no sound, and the caller looks the
    /// window's owner up again.
    static let windowAppUnknownReason = "the shared window’s app is not known yet"

    /// The decision's `reason` while the Host waits for a window to be picked (rule 4): no sound until one is.
    static let awaitingWindowSelectionReason = "no window is picked yet"

    /// `knownViewerBundleIDs` and the Viewer beside the Host `hostBundleID`.
    static func viewerBundleIDs(hostBundleID: String? = Bundle.main.bundleIdentifier) -> Set<String> {
        var ids = knownViewerBundleIDs
        if let host = hostBundleID, host.hasSuffix(".host") {
            ids.insert(String(host.dropLast(".host".count)) + ".viewer")
        }
        return ids
    }

    /// The decision for `inputs`, by the first rule that applies:
    /// 1. audio not asked for: off;
    /// 2. an agent peer: off (agents never get sound);
    /// 3. the screen locked: locked (the source comes back at the unlock);
    /// 4. following the shared content while the Host waits for a window to be picked (`awaitingWindowSelection`):
    ///    off (`awaitingWindowSelectionReason`), never the whole Mac's sound;
    /// 5. following the shared content in single-window mode: that window's app's sound (ScreenCaptureKit filters
    ///    audio per app: "App audio: Safari (all windows)"), built on the shared display unless that is the virtual
    ///    one; while the window's app is unknown, none (`windowAppUnknownReason`): never the whole Mac, which would
    ///    play every other app's sound to a Viewer shown one window;
    /// 6. otherwise the whole Mac's sound, built on the shared display when it is physical (else on one the filter
    ///    picks, never the virtual display), without the Viewer apps (`viewerBundleIDs()`).
    static func decide(_ inputs: AudioSourceInputs) -> AudioSourceDecision {
        guard inputs.enabled else {
            return AudioSourceDecision(key: nil, status: .off, reason: "audio is off")
        }
        if inputs.isAgentPeer {
            return AudioSourceDecision(key: nil, status: .off, reason: "the peer is an agent",
                                       problem: "No sound for agents")
        }
        if inputs.isScreenLocked {
            return AudioSourceDecision(key: nil, status: .locked, reason: "the screen is locked",
                                       problem: "The Mac’s screen is locked")
        }
        if inputs.awaitingWindowSelection, inputs.requestSource == .followSharedContent {
            return AudioSourceDecision(key: nil, status: .off, reason: Self.awaitingWindowSelectionReason,
                                       problem: "Pick a window to hear its app")
        }
        let avoiding: Set<CGDirectDisplayID> = inputs.virtualDisplayID.map { [$0] } ?? []
        let physical = inputs.sharedDisplayID.flatMap { $0 == inputs.virtualDisplayID ? nil : $0 }
        let excluded = viewerBundleIDs()
        if inputs.requestSource == .followSharedContent, inputs.windowID != 0 {
            guard let pid = inputs.appPID, pid > 0 else {
                // Privacy: one window shared means that app's sound and nothing else. Never the whole Mac (every
                // other app's sound) while the window's app is unknown; the Host looks again until it is known.
                return AudioSourceDecision(key: nil, status: .off, reason: Self.windowAppUnknownReason,
                                           problem: "Waiting for the shared window’s app")
            }
            let name = inputs.appName.flatMap { $0.isEmpty ? nil : $0 } ?? "App"
            return AudioSourceDecision(key: .app(pid: pid, display: physical ?? 0, name: name), status: .starting,
                                       excludedBundleIDs: excluded, avoidingDisplayIDs: avoiding)
        }
        return AudioSourceDecision(key: .desktop(display: physical ?? 0), status: .starting,
                                   excludedBundleIDs: excluded, avoidingDisplayIDs: avoiding)
    }
}
#endif
