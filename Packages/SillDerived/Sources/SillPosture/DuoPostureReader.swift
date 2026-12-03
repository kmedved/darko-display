// Derived from Sill (github.com/Saffsanity/sill) iOSClient/DuoPostureReader.swift at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display: kept lines 1–174 only (dropped the BarMetrics, PortraitMetrics and StreamClient extensions); wrapped in #if os(iOS) so the macOS build has none of it; made DuoEnvironment, its Source, the environment values, readsDuoPosture(), duoStatusBar, duoFold, duoLog, DuoPosture.Hinge.init(_:) and DuoPosture.read public with explicit Sendable conformances; the harness stand-in is -DarkoHinge, and DuoPosture.HarnessStandIn.environment is adapted from iOSClient/ContentView.swift's LayoutHarness.Spec.duoEnvironment.
// SPDX-License-Identifier: Apache-2.0

#if os(iOS)
public import SwiftUI

// Feeds DuoPosture (the pure rules, DuoPosture.swift) from iOS 27.1's foldable APIs, and hands the
// layouts what they need. Nothing here runs before iOS 27.1 (the deployment target is iOS 27.0, so
// each use is behind `#available(iOS 27.1, *)` and no view needs an availability of its own), and on
// a device without a hinge iOS 27.1 reports none: the environment then says `unknown`, and every
// layout is what it was. iOS only: the Mac has no hinge.
//
// - The hinge: `View.onHingeChange` at the app's root (`readsDuoPosture()`), into the environment as
//   `\.duoEnvironment`. Its change is what redraws the screens that read it.
// - The fold: each screen reads it from its own GeometryReader (`DuoPosture.read`), as
//   `GeometryProxy.reservedRegions(kind: .division, options: .includeInactive)` gives it: in that
//   reader's own space. The stream screen hands it to its layouts and overlays as `\.duoFold`.
//   Before the hinge's first report the fold alone says which display this is and whether it is
//   folded (DuoPosture.hinge(reported:regionActive:)), so the first layout is already the pose's.
// - The stream screen hides the status bar on the inner display in every pose
//   (DuoPosture.hidesStatusBar, `duoStatusBar`); every other screen keeps it.
//
// DEBUG: the harness's `-DarkoHinge closed|half|flat` stands in for all of it
// (DuoPosture.HarnessStandIn, `environment`): a hinge, and a fold given in the fake display's named
// space.

/// What the app's root knows of the hinge, for the screens below it.
public struct DuoEnvironment: Equatable, Sendable {
    public var hinge: DuoPosture.Hinge = .unknown
    /// Where the fold comes from: iOS's reserved regions, or the harness's stand-in (in the fake
    /// display's space, `DuoPosture.displaySpace`; nil for none, as on the cover).
    public var source: Source = .reservedRegions

    public enum Source: Equatable, Sendable {
        case reservedRegions
        case standIn(CGRect?)
    }

    public init(hinge: DuoPosture.Hinge = .unknown, source: Source = .reservedRegions) {
        self.hinge = hinge
        self.source = source
    }
}

private struct DuoEnvironmentKey: EnvironmentKey {
    static let defaultValue = DuoEnvironment()
}

private struct DuoFoldKey: EnvironmentKey {
    static let defaultValue: FoldInfo = .inferred
}

extension EnvironmentValues {
    /// The hinge, from the app's root (`readsDuoPosture`) or the harness.
    public var duoEnvironment: DuoEnvironment {
        get { self[DuoEnvironmentKey.self] }
        set { self[DuoEnvironmentKey.self] = newValue }
    }

    /// The fold across the stream screen, in its own space (the stream screen sets it for its layouts
    /// and overlays, which share that space).
    public var duoFold: FoldInfo {
        get { self[DuoFoldKey.self] }
        set { self[DuoFoldKey.self] = newValue }
    }
}

extension View {
    /// The app's root: the Duo's hinge into the environment. Nothing at all before iOS 27.1.
    public func readsDuoPosture() -> some View { modifier(DuoPostureReader()) }

    /// The stream screen's status bar (DuoPosture.hidesStatusBar): hidden on the inner display in
    /// every pose, so the picture keeps the 82 pt above the fold upright and the 84 pt strip's
    /// width sideways; shown everywhere else, as before. In a background, so that hiding and
    /// showing it never rebuilds the screen's views; off the Duo it adds nothing.
    public func duoStatusBar(_ posture: DuoPosture, size: CGSize) -> some View {
        background {
            if DuoPosture.hidesStatusBar(posture.pose(size)) {
                Color.clear.statusBarHidden(true)
            }
        }
    }

    /// The stream screen's fold for everything under it, and, in DEBUG, one console line each time
    /// the posture changes ("duo: stream screen: book, the fold x 455.5–495.5 in the way, 951×669").
    public func duoFold(_ posture: DuoPosture, size: CGSize, screen: String) -> some View {
        modifier(DuoFoldSetter(fold: posture.info(in: size), line: posture.describe(size), screen: screen,
                               known: posture.hinge != .unknown))
    }

    /// The same console line for a screen that keeps its fold to itself (the connect screen).
    public func duoLog(_ posture: DuoPosture, size: CGSize, screen: String) -> some View {
        modifier(DuoLogger(line: posture.describe(size), screen: screen, known: posture.hinge != .unknown))
    }
}

private struct DuoPostureReader: ViewModifier {
    @State private var hinge: DuoPosture.Hinge = .unknown

    func body(content: Content) -> some View {
        if #available(iOS 27.1, *) {
            content
                .environment(\.duoEnvironment, DuoEnvironment(hinge: hinge))
                .onHingeChange { _, new in
                    let now = DuoPosture.Hinge(new)
                    guard now != hinge else { return }      // it repeats itself while it settles
                    #if DEBUG
                    print("duo: hinge \(now.rawValue)" + (new.hinge.map { String(format: " %.1f°", $0.angle.degrees) } ?? ""))
                    #endif
                    hinge = now
                }
        } else {
            content
        }
    }
}

@available(iOS 27.1, *)
extension DuoPosture.Hinge {
    /// The hinge as `onHingeChange` reports it: `unknown` on a device without one.
    public init(_ context: DeviceHingeContext) {
        guard let hinge = context.hinge else { self = .unknown; return }
        // A struct of statics, not an enum: anything else it may say later counts as partly open.
        if hinge.status == .closed {
            self = .closed
        } else if hinge.status == .fullyOpen {
            self = .fullyOpen
        } else {
            self = .partiallyOpen
        }
    }
}

extension DuoPosture {
    /// The posture as the view `geo` measures sees it: the hinge from the environment (before its
    /// first report, from the fold: `hinge(reported:regionActive:)`), the fold in that view's own
    /// space (the reserved region's frame, as iOS 27.1 gives it to a GeometryProxy; or the harness's
    /// stand-in, moved into that space). `unknown` before iOS 27.1, on a device without a hinge, and
    /// in the harness without `-DarkoHinge`.
    public static func read(_ geo: GeometryProxy, _ environment: DuoEnvironment) -> DuoPosture {
        switch environment.source {
        case .standIn(let fold):
            guard environment.hinge != .unknown else { return .unknown }
            let origin = geo.frame(in: .named(displaySpace)).origin
            return DuoPosture(hinge: environment.hinge, fold: fold?.offsetBy(dx: -origin.x, dy: -origin.y))
        case .reservedRegions:
            if #available(iOS 27.1, *) {
                let region = geo.reservedRegions(kind: .division, options: .includeInactive).first
                let hinge = hinge(reported: environment.hinge, regionActive: region?.isActive)
                guard hinge != .unknown else { return .unknown }
                return DuoPosture(hinge: hinge, fold: region?.frame)
            }
            return .unknown
        }
    }
}

extension DuoPosture.HarnessStandIn {
    /// What the screens read of the hinge under the harness: the stand-in, or nothing (never the
    /// device's: without `-DarkoHinge`, a stand-in of no hinge and no fold, so that the Duo
    /// simulator's own fold, which DuoPosture.read goes by before a hinge is reported, never reaches
    /// the screen). Set it as `\.duoEnvironment` on the fake display, which defines
    /// `.coordinateSpace(.named(DuoPosture.displaySpace))`.
    public var environment: DuoEnvironment {
        guard let hinge else { return DuoEnvironment(hinge: .unknown, source: .standIn(nil)) }
        return DuoEnvironment(hinge: hinge, source: .standIn(fold))
    }
}

private struct DuoFoldSetter: ViewModifier {
    let fold: FoldInfo
    let line: String
    let screen: String
    let known: Bool

    func body(content: Content) -> some View {
        content
            .environment(\.duoFold, fold)
            .modifier(DuoLogger(line: line, screen: screen, known: known))
    }
}

private struct DuoLogger: ViewModifier {
    let line: String
    let screen: String
    let known: Bool

    func body(content: Content) -> some View {
        #if DEBUG
        content.onChange(of: line, initial: true) { _, now in
            if known { print("duo: \(screen): \(now)") }
        }
        #else
        content
        #endif
    }
}
#endif
