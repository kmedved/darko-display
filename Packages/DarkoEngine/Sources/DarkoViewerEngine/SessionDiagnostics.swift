// DarkoEngine: the Viewer session as `RedactedDiagnostics`, for both Viewers' Copy Diagnostics (for AI)… and the Mac's
// `viewer-status.json`.

public import GlassActSession
public import GlassActTransport
public import DarkoCore

extension DarkoViewerSession {
    /// The session's picture, timing and input lease now. Reads only. `controller` nil: not connected. `route`: how
    /// the app classes the live session's path.
    public func diagnostics(controller: ViewerController?,
                            route: (PacketPathInfo) -> RedactedDiagnostics.RouteClass) -> RedactedDiagnostics.Session {
        let counters = inputLeaseCounters
        let lease = RedactedDiagnostics.InputLease(
            droppedAwaitingFirstLease: counters.droppedAwaitingFirstLease,
            droppedLeaseExpired: counters.droppedLeaseExpired,
            droppedGenerationChanged: counters.droppedGenerationChanged,
            droppedByAppGate: counters.droppedByAppGate,
            leasesDroppedWaiting: counters.leasesDroppedWaiting,
            lastRecoveryMs: inputLeaseRecovery?.durationUS.map { Int($0 / 1000) })
        guard let controller else { return .init(connected: false, routeClass: .none, inputLease: lease) }
        var session = RedactedDiagnostics.Session(
            connected: true, routeClass: route(controller.pathInfo), fidelityMode: .init(fidelityMode),
            rttMs: controller.transportRTTMedianUS.map { Double($0) / 1000 },
            processingMs: controller.glassToGlassMedianMS(), inputLease: lease)
        session.apply(fidelityState)
        if isBestEffortStrictLossless { session.fidelityStatus = .bestEffort }
        return session
    }
}
