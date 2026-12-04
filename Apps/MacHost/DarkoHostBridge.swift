// Darko Host: Glass Act's per-session seam (`HostSessionExtension`, vendor/glassact Apps/Host/HostExtensionPoint.swift)
// forwarded to DarkoEngine's `DarkoHostSession`, which does the work: 3-mode fidelity on the engine queue, the Mac's
// sound on the darko stream, and the M2 extras (the input freshness lease, Auto-Unlock, All Screens, per-window Aa).
// Per-window Aa's resizer is the app's (`HostWindowAa`), so DarkoEngine never links SillDerived.

import CoreGraphics
import DarkoCore
import DarkoHostEngine
import Foundation
import GlassActCore
import GlassActTransport
import os

/// The session half of `DarkoHostExtension`. Glass Act reads it once at launch, before `hostDidLaunch`; the
/// `DarkoHostSession` it forwards to is made at `hostDidLaunch`, from the Host's engine queue, so every hook before
/// that is a no-op (none comes: listening hands over viewers on the main queue, after launch).
final class DarkoHostBridge: HostSessionExtension {
    private struct State {
        var darko: DarkoHostSession?
        /// The Host, for its bandwidth setting.
        weak var controls: (any HostControls)?
        /// The last capture target, for `DarkoHostSession`'s window-owner lookup.
        var target: HostCaptureTarget?
        /// Between `sessionBegan` and `sessionEnded`.
        var inSession = false
        /// That session's transport: the only one `configure` hands on.
        weak var transport: QUICTransport?
        /// Per-window Aa's resizer glue (main actor).
        weak var windowAa: HostWindowAa?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// The session, once launched. Any thread.
    var darko: DarkoHostSession? { state.withLock { $0.darko } }
    /// A viewer's session is up. Any thread (main writes it, the engine queue reads it too).
    var inSession: Bool { state.withLock { $0.inSession } }

    /// Makes the session on the Host's engine queue, with per-window Aa's resizer behind its `onWindowAaSet`. Main
    /// thread, once (`hostDidLaunch`).
    @MainActor
    func launch(controls: any HostControls, windowAa: HostWindowAa,
                onLog: @escaping @Sendable (String) -> Void) -> DarkoHostSession {
        if let darko { return darko }
        // The app owns the screen-lock monitor (`DarkoHostExtension`) and reports it.
        let options = DarkoHostSession.Options(watchesScreenLock: false)
        // A capture the Host's own scaling left below full size (a rung or scale a reconnect within the disconnect
        // grace inherits) is never reported exact.
        let session = DarkoHostSession(encodeQueue: controls.encodeQueue, options: options,
                                       windowOwner: { [state] windowID in Self.owner(of: windowID, state: state) },
                                       captureIsReduced: { [weak controls] in controls?.captureIsReduced ?? false })
        session.onLog = onLog
        state.withLock {
            $0.darko = session
            $0.controls = controls
            $0.windowAa = windowAa
        }
        windowAa.attach(darko: session, controls: controls)
        return session
    }

    /// The screen locked or unlocked (`ScreenLockMonitor`, the app's): the sound pauses, `LOCK_STATE` follows. Main.
    @MainActor
    func screenLockChanged(_ locked: Bool) {
        darko?.screenLockChanged(locked)
    }

    /// The Mac woke: every input token outstanding stops counting, and what this session holds is let go of. Any
    /// thread.
    func invalidateInputGeneration(reason: HostInputLeaseGate.InvalidationReason) {
        darko?.invalidateInputGeneration(reason: reason)
    }

    /// Options › Bandwidth may have changed. `HostController` sets the live engine's `rateLimit` to its new setting
    /// itself, which would drop Compressed's tile cap: `DarkoHostSession` puts back the stricter of the two. Any
    /// thread, once the Host's own engine update is queued (it lands after it on the engine queue).
    func bandwidthSettingChanged() {
        let (darko, controls) = state.withLock { ($0.darko, $0.controls) }
        guard let darko, let controls else { return }
        switch controls.baseRateLimit {
        case .auto: darko.baseRateLimitChanged(0)
        case .capped(let bytesPerSecond): darko.baseRateLimitChanged(bytesPerSecond)
        }
    }

    // MARK: HostSessionExtension

    /// Engine queue. Only for the live session's transport: an engine rebuild already queued when the session
    /// ended (or one from before a newer session) would otherwise adopt the dead transport as a new session.
    func configure(engine: HostEngine, transport: QUICTransport, controls: any HostControls) {
        let live = state.withLock { $0.inSession && $0.transport === transport }
        guard live else { return }
        // The lease's releases (a generation invalidated, a blackout) go past `onFilterInput`, as the Viewer's own
        // release would, and only for what this session holds.
        darko?.configure(engine: engine, transport: transport, baseRateLimit: controls.baseRateLimit,
                         injectSyntheticRelease: { [weak controls] kind, x, y, a, b in
                             controls?.injectSyntheticRelease(kind: kind, x: x, y: y, a: a, b: b)
                         },
                         requestScaleChange: { [weak controls] pct in controls?.setCaptureScale(pct) })
    }

    func wrapEncoder(_ encoder: any VideoRegionEncoder) -> any VideoRegionEncoder {
        darko?.wrapEncoder(encoder) ?? encoder
    }

    @MainActor
    func sessionBegan(transport: QUICTransport) {
        // At the transport's `.ready`: `DarkoPeer(transport:)` reads its peer certificate (agents, and a peer with
        // none, get no sound) and the address it dialed from (loopback: a Viewer on this Mac).
        let windowAa = state.withLock { s -> HostWindowAa? in
            s.inSession = true
            s.transport = transport
            return s.windowAa
        }
        darko?.sessionBegan(transport: transport)
        // Accessibility may have been granted since launch: the caps go with this session's `EXT_HELLO`.
        windowAa?.refreshCaps()
    }

    @MainActor
    func sessionEnded() {
        state.withLock {
            $0.inSession = false
            $0.transport = nil
        }
        darko?.sessionEnded()
    }

    @MainActor
    func allowsAutoScale() -> Bool {
        darko?.allowsAutoScale() ?? true
    }

    /// The sound follows the new target (and a window or display switch starts a new input generation); per-window
    /// Aa puts back every window but the shared one, and its stage goes when Glass Act's own virtual display comes.
    @MainActor
    func captureTargetChanged(_ target: HostCaptureTarget) {
        let (inSession, windowAa) = state.withLock { s -> (Bool, HostWindowAa?) in
            s.target = target
            return (s.inSession, s.windowAa)
        }
        darko?.captureTargetChanged(windowID: target.windowID, sharedDisplayID: target.sharedDisplayID,
                                    virtualDisplayID: target.virtualDisplayID,
                                    awaitingWindowSelection: Self.awaitingWindowSelection(target, inSession: inSession))
        windowAa?.captureTargetChanged(target)
    }

    /// In a session, no window shared and nothing captured: the Host waits for the person to pick a window
    /// (single-window mode's picker). `HostCaptureTarget` has no flag of its own for it; a full-display session always
    /// captures its display (`sharedDisplayID`). No sound of the shared content until one is picked.
    static func awaitingWindowSelection(_ target: HostCaptureTarget, inSession: Bool) -> Bool {
        inSession && target.windowID == 0 && target.sharedDisplayID == nil
    }

    // MARK: Window owner

    /// The shared window's app: the Host's own record of the window the Viewer picked, else the window server's.
    private static func owner(of windowID: UInt32,
                              state: OSAllocatedUnfairLock<State>) -> (pid: pid_t, name: String)? {
        guard windowID != 0 else { return nil }
        if let target = state.withLock({ $0.target }), target.windowID == windowID, let pid = target.windowOwnerPID {
            return (pid, target.windowOwnerName ?? "")
        }
        guard let list = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(windowID)) as? [[String: Any]],
              let info = list.first,
              let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value else { return nil }
        return (pid, info[kCGWindowOwnerName as String] as? String ?? "")
    }
}
