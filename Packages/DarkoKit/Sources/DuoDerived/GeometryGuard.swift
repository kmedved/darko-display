// Adapted from Duo Desktop app/DuoDesktop/GeometryGuard.swift at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes: the allowed modes depend on the Source (and Strict Lossless) instead of Duo's fixed
// {Scale, Native}; requests come from `DarkoCore.GeometryPolicy`; the guard also routes HELLO_OK vs RESIZE and drops
// duplicates (the iPad's dedupe). No GlassActSession import: the app adds `extension ViewerController: GeometrySink {}`.
import CoreGraphics
import DarkoCore

/// Where geometry requests go: `ViewerController`, or a recorder in tests.
@MainActor
public protocol GeometrySink: AnyObject {
    /// Handshake geometry (rides HELLO_OK).
    func setRequestedGeometry(mode: UInt8, widthPoints: Int, heightPoints: Int, scale: Int)
    /// Mid-session RESIZE.
    func requestResize(mode: UInt8, widthPoints: Int, heightPoints: Int, scale: Int)
}

/// The ONLY place the app sends a geometry request. Client Resolution (1: switches the physical display's mode) is
/// never sent; Virtual Display (4) only for Fit to Screen; Scale (2) and Native (3) only for a physical display,
/// and Scale never in Strict Lossless.
@MainActor
public final class GeometryGuard {
    public enum Outcome: Equatable, Sendable {
        /// Sent as handshake geometry.
        case sentHandshake(GeometryRequest)
        /// Sent as a RESIZE.
        case sentResize(GeometryRequest)
        /// The same request as the last one: nothing sent.
        case unchanged
        /// `GeometryPolicy` said send nothing (the cover freeze, a single window, an unmeasured pane).
        case nothingToSend
        /// Not allowed for this Source (nothing sent).
        case refused
        /// Native can't be a RESIZE: it takes effect on the next connection.
        case needsReconnect(GeometryRequest)
    }

    public weak var sink: (any GeometrySink)?
    public private(set) var lastSent: GeometryRequest?
    /// The handshake has gone (HELLO_OK); later requests are RESIZEs.
    public private(set) var sessionRunning = false

    public init(sink: (any GeometrySink)? = nil) { self.sink = sink }

    /// The geometry modes allowed for a Source.
    public nonisolated static func allowedModes(for source: SourceSelection, strictLossless: Bool) -> Set<UInt8> {
        switch source {
        case .display(.fitted):
            return [GeometryRequest.Mode.virtualDisplay]
        case .display(.physical):
            return strictLossless ? [GeometryRequest.Mode.native]
                : [GeometryRequest.Mode.scale, GeometryRequest.Mode.native]
        case .window:
            return []
        }
    }

    /// Whether `mode` may ever leave this app for `source`.
    public nonisolated static func isAllowed(_ mode: UInt8, source: SourceSelection, strictLossless: Bool) -> Bool {
        allowedModes(for: source, strictLossless: strictLossless).contains(mode)
            && GeometryPolicy.allowedModes(strictLossless: strictLossless).contains(mode)
    }

    /// A new connection: the next request is handshake geometry again.
    public func beginSession() {
        sessionRunning = false
        lastSent = nil
    }

    /// The handshake is done (the session is running): requests from now on are RESIZEs.
    public func sessionStarted() { sessionRunning = true }

    /// Computes the request with `GeometryPolicy` and sends it if allowed and new.
    @discardableResult
    public func update(source: SourceSelection, view: ViewMode, pane: CGSize, layout: ClientLayout,
                       strictLossless: Bool) -> Outcome {
        let normalized = SourceViewRules.normalized(source: source, view: view)
        let request = GeometryPolicy.request(source: normalized, view: view, pane: pane, layout: layout,
                                             strictLossless: strictLossless)
        return submit(request, source: normalized, strictLossless: strictLossless)
    }

    /// Sends `request` if allowed for `source` and different from the last one sent.
    @discardableResult
    public func submit(_ request: GeometryRequest?, source: SourceSelection, strictLossless: Bool) -> Outcome {
        guard let request else { return .nothingToSend }
        guard Self.isAllowed(request.mode, source: source, strictLossless: strictLossless) else { return .refused }
        if request == lastSent { return .unchanged }
        guard let sink else { return .nothingToSend }
        if !sessionRunning {
            sink.setRequestedGeometry(mode: request.mode, widthPoints: request.w, heightPoints: request.h,
                                      scale: request.scale)
            lastSent = request
            return .sentHandshake(request)
        }
        guard request.canResizeLive else { return .needsReconnect(request) }
        sink.requestResize(mode: request.mode, widthPoints: request.w, heightPoints: request.h, scale: request.scale)
        lastSent = request
        return .sentResize(request)
    }
}
