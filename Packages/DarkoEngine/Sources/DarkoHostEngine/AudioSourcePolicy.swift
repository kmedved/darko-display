// DarkoEngine — which sound the Host captures for a session (engine blueprint §5, "How the separate audio SCStream
// behaves"), over Glass Act's capture state. Source selection rules modeled on Sill's audio source policy (no Sill
// code copied). Pure, so every rule is a unit test.

#if os(macOS)
public import CoreGraphics
public import DarkoCore
public import DarkoAudioHost
public import Foundation

/// Everything the source choice depends on.
public struct AudioSourceInputs: Equatable, Sendable {
    /// The Viewer's `AUDIO_SET.enabled`.
    public var enabled: Bool
    /// The Viewer's `AUDIO_SET.source`.
    public var requestSource: AudioRequestSource
    /// The shared window in single-window mode, else 0 (the full display).
    public var windowID: UInt32
    /// The shared window's app, when there is one.
    public var appPID: pid_t?
    public var appName: String?
    /// The physical display shared (nil while nothing is captured).
    public var sharedDisplayID: CGDirectDisplayID?
    /// Glass Act's virtual display for the Viewer, if one exists: never build an audio filter on it (it goes away
    /// with the session, and ScreenCaptureKit then stops the stream with −3815).
    public var virtualDisplayID: CGDirectDisplayID?
    public var isScreenLocked: Bool
    /// A headless Glass Act agent (`PeerCertificate.isAgent`): agents never get sound.
    public var isAgentPeer: Bool
    /// The Viewer dialed from this Mac's loopback address (127.0.0.1 / ::1). The Viewer apps are left out of the
    /// whole Mac's sound whatever the address (a Viewer on this Mac may dial its LAN, Bonjour or Tailscale address);
    /// this only matters under `LoopbackRule.disable`.
    public var isLoopbackPeer: Bool
    /// The Host is waiting for the person to pick a window (single-window mode's `choosingWindow`: `windowID` still
    /// 0). Following the shared content, nothing is shared yet, so there is no sound: never the whole Mac's, which
    /// the full-display rule would otherwise pick (Carbon A.6).
    public var awaitingWindowSelection: Bool

    public init(enabled: Bool, requestSource: AudioRequestSource = .followSharedContent, windowID: UInt32 = 0,
                appPID: pid_t? = nil, appName: String? = nil, sharedDisplayID: CGDirectDisplayID? = nil,
                virtualDisplayID: CGDirectDisplayID? = nil, isScreenLocked: Bool = false, isAgentPeer: Bool = false,
                isLoopbackPeer: Bool = false, awaitingWindowSelection: Bool = false) {
        self.enabled = enabled
        self.requestSource = requestSource
        self.windowID = windowID
        self.appPID = appPID
        self.appName = appName
        self.sharedDisplayID = sharedDisplayID
        self.virtualDisplayID = virtualDisplayID
        self.isScreenLocked = isScreenLocked
        self.isAgentPeer = isAgentPeer
        self.isLoopbackPeer = isLoopbackPeer
        self.awaitingWindowSelection = awaitingWindowSelection
    }
}

/// What the Host should capture, and how to build its filter.
public struct AudioSourceDecision: Equatable, Sendable {
    /// The source for `AudioPipeline.follow`; nil: no sound.
    public var key: AudioKey?
    /// `AUDIO_STATE.status` while there is no sound (`.off` or `.locked`); `.starting` when there is a source.
    public var status: AudioCaptureStatus
    /// Why there is no sound, in the log's words (`AudioPipeline.follow(.none, reason:)`); "" with a source.
    public var reason: String
    /// What the Viewer shows (`AUDIO_STATE.problem`) when the sound is off for a reason the person didn't choose.
    public var problem: String
    /// Apps left out of the whole Mac's sound: the Viewer apps, always (a Viewer on this Mac would hear itself).
    public var excludedBundleIDs: Set<String>
    /// Displays never to build a filter on (the virtual display).
    public var avoidingDisplayIDs: Set<CGDirectDisplayID>
    /// The display to build the desktop filter on, when it is a physical one.
    public var preferredDisplayID: CGDirectDisplayID?

    public init(key: AudioKey?, status: AudioCaptureStatus, reason: String = "", problem: String = "",
                excludedBundleIDs: Set<String> = [], avoidingDisplayIDs: Set<CGDirectDisplayID> = [],
                preferredDisplayID: CGDirectDisplayID? = nil) {
        self.key = key
        self.status = status
        self.reason = reason
        self.problem = problem
        self.excludedBundleIDs = excludedBundleIDs
        self.avoidingDisplayIDs = avoidingDisplayIDs
        self.preferredDisplayID = preferredDisplayID
    }

    public var hasSound: Bool { key != nil && key != AudioKey.none }
}

public enum AudioSourcePolicy {
    /// What to do about a Viewer that dialed this Mac's loopback address (blueprint §6, "Loopback feedback").
    public enum LoopbackRule: Equatable, Sendable {
        /// Capture the whole Mac without the Viewer apps (`viewerBundleIDs`), as for any peer.
        case excludeViewer
        /// No sound at all.
        case disable
    }

    /// The Viewer apps every whole-Mac capture leaves out, so a Viewer on this Mac never hears itself, however it
    /// dialed (loopback, LAN, Bonjour, Tailscale): darko-display's Viewer, a stock Glass Act Viewer, and the
    /// Viewer beside this Host (its bundle ID with `.host` replaced by `.viewer`, the projects' convention).
    public static let knownViewerBundleIDs: Set<String> = ["com.kmedved.darko-display.viewer", "app.glassact.viewer"]

    /// The decision's `reason` while a shared window's app is unknown (rule 6): no sound, and the caller looks the
    /// window's owner up again.
    public static let windowAppUnknownReason = "the shared window’s app is not known yet"

    /// The decision's `reason` while the Host waits for a window to be picked (rule 5): no sound until one is.
    public static let awaitingWindowSelectionReason = "no window is picked yet"

    /// `knownViewerBundleIDs` and the Viewer beside the Host `hostBundleID`.
    public static func defaultViewerBundleIDs(hostBundleID: String? = Bundle.main.bundleIdentifier) -> Set<String> {
        var ids = knownViewerBundleIDs
        if let host = hostBundleID, host.hasSuffix(".host") {
            ids.insert(String(host.dropLast(".host".count)) + ".viewer")
        }
        return ids
    }

    /// The decision for `inputs`, by the first rule that applies:
    /// 1. audio not asked for: off;
    /// 2. an agent peer: off (agents never get sound);
    /// 3. the screen locked: locked (Sill parity; the source comes back at the unlock);
    /// 4. a loopback Viewer under `.disable`: off;
    /// 5. following the shared content while the Host waits for a window to be picked (`awaitingWindowSelection`):
    ///    off (`awaitingWindowSelectionReason`), never the whole Mac's sound;
    /// 6. `testTone` (a synthetic Host): the test tone;
    /// 7. following the shared content in single-window mode: that window's app's sound (ScreenCaptureKit filters
    ///    audio per app: "App audio: Safari (all windows)"), built on the shared display unless that is the virtual
    ///    one; while the window's app is unknown, none (`windowAppUnknownReason`): never the whole Mac, which would
    ///    play every other app's sound to a Viewer shown one window;
    /// 8. otherwise the whole Mac's sound, built on the shared display when it is physical (else on one the filter
    ///    picks, never the virtual display), without the Viewer apps.
    ///
    /// The Viewer apps left out are `viewerBundleIDs` and `knownViewerBundleIDs`, whatever the caller passes: a
    /// Viewer on this Mac may dial a non-loopback address, and must never hear itself.
    public static func decide(_ inputs: AudioSourceInputs, testTone: Bool = false,
                              loopback: LoopbackRule = .excludeViewer,
                              viewerBundleIDs: Set<String> = defaultViewerBundleIDs()) -> AudioSourceDecision {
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
        if inputs.isLoopbackPeer, loopback == .disable {
            return AudioSourceDecision(key: nil, status: .off, reason: "the Viewer is on this Mac",
                                       problem: "Sound is off for a Viewer on the same Mac")
        }
        if inputs.awaitingWindowSelection, inputs.requestSource == .followSharedContent {
            return AudioSourceDecision(key: nil, status: .off, reason: Self.awaitingWindowSelectionReason,
                                       problem: "Pick a window to hear its app")
        }
        let avoiding: Set<CGDirectDisplayID> = inputs.virtualDisplayID.map { [$0] } ?? []
        let physical = inputs.sharedDisplayID.flatMap { $0 == inputs.virtualDisplayID ? nil : $0 }
        let excluded = viewerBundleIDs.union(knownViewerBundleIDs)
        if testTone {
            return AudioSourceDecision(key: .test, status: .starting, excludedBundleIDs: excluded,
                                       avoidingDisplayIDs: avoiding, preferredDisplayID: physical)
        }
        if inputs.requestSource == .followSharedContent, inputs.windowID != 0 {
            guard let pid = inputs.appPID, pid > 0 else {
                // Privacy: one window shared means that app's sound and nothing else. Never the whole Mac (every
                // other app's sound) while the window's app is unknown; the Host looks again until it is known.
                return AudioSourceDecision(key: nil, status: .off, reason: Self.windowAppUnknownReason,
                                           problem: "Waiting for the shared window’s app")
            }
            let name = inputs.appName.flatMap { $0.isEmpty ? nil : $0 } ?? "App"
            return AudioSourceDecision(key: .app(pid: pid, display: physical ?? 0, name: name), status: .starting,
                                       excludedBundleIDs: excluded, avoidingDisplayIDs: avoiding,
                                       preferredDisplayID: physical)
        }
        return AudioSourceDecision(key: .desktop(display: physical ?? 0), status: .starting,
                                   excludedBundleIDs: excluded, avoidingDisplayIDs: avoiding,
                                   preferredDisplayID: physical)
    }

    /// Whether a peer address (`QUICTransport.remoteAddress`) is this Mac.
    public static func isLoopback(address: String) -> Bool {
        var a = address.lowercased()
        if a.hasPrefix("[") { a.removeFirst() }
        if let close = a.firstIndex(of: "]") { a = String(a[..<close]) }
        if let zone = a.firstIndex(of: "%") { a = String(a[..<zone]) }
        if a == "localhost" || a == "::1" || a == "0:0:0:0:0:0:0:1" { return true }
        if a.hasPrefix("::ffff:") { a = String(a.dropFirst("::ffff:".count)) }
        return a.hasPrefix("127.")
    }
}
#endif
