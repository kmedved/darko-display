// Derived from Sill (github.com/Saffsanity/sill) iOSClient/DuoPostureReader.swift and iOSClient/ContentView.swift (LayoutHarness.Spec.duoEnvironment) at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display.
// SPDX-License-Identifier: Apache-2.0

#if os(iOS)
public import SwiftUI

// Feeds DuoPosture from iOS 27.1's foldable APIs. Before iOS 27.1, and on a device without a hinge, the
// posture is `unknown`.
//
// - The hinge: `View.onHingeChange` at the app's root (`readsDuoPosture()`), into the environment as
//   `\.duoEnvironment`. Its change is what redraws the screens that read it.
// - The fold: each screen reads it from its own GeometryReader (`DuoPosture.read`), in that reader's own space.
//   Before the hinge's first report the fold alone says which display this is and whether it is
//   folded (DuoPosture.hinge(reported:regionActive:)), so the first layout is already the pose's.
//
// DEBUG: the harness's `-DarkoHinge closed|half|flat` stands in for all of it (`HarnessStandIn.environment`).

/// What the app's root knows of the hinge, for the screens below it.
public struct DuoEnvironment: Equatable, Sendable {
    public var hinge: DuoPosture.Hinge
    /// Where the fold comes from: iOS's reserved regions, or the harness's stand-in (in the fake
    /// display's space, `DuoPosture.displaySpace`; nil for none, as on the cover).
    public var source: Source

    public enum Source: Equatable, Sendable {
        case reservedRegions
        case standIn(CGRect?)
    }

    public init(hinge: DuoPosture.Hinge = .unknown, source: Source = .reservedRegions) {
        self.hinge = hinge
        self.source = source
    }
}

extension EnvironmentValues {
    /// The hinge, from the app's root (`readsDuoPosture`) or the harness.
    @Entry public var duoEnvironment = DuoEnvironment()
}

extension View {
    /// The app's root: the Duo's hinge into the environment. Nothing at all before iOS 27.1.
    public func readsDuoPosture() -> some View { modifier(DuoPostureReader()) }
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
    init(_ context: DeviceHingeContext) {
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
    /// The posture as the view `geo` measures sees it, the fold in that view's own space. `unknown` before
    /// iOS 27.1, on a device without a hinge, and in the harness without `-DarkoHinge`.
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
    /// What the screens read of the hinge under the harness. Without `-DarkoHinge` it is a stand-in of no
    /// hinge and no fold, so that the Duo simulator's own fold, which `DuoPosture.read` goes by before a hinge
    /// is reported, never reaches the screen. Set it as `\.duoEnvironment` on the fake display, which defines
    /// `.coordinateSpace(.named(DuoPosture.displaySpace))`.
    public var environment: DuoEnvironment {
        DuoEnvironment(hinge: hinge ?? .unknown, source: .standIn(fold))
    }
}
#endif
