// Derived from Sill (github.com/Saffsanity/sill) iOSClient/DuoPosture.swift and iOSClient/ContentView.swift (LayoutHarness.Spec) at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display.
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
public import Foundation

// The iPhone Duo's posture. Pure, so it is tested on the Mac too; DuoPostureReader.swift feeds it from
// iOS 27.1's hinge and fold.
//
// What the device reports, measured on the iOS 27.1 simulator: one window scene that moves between the
// displays as the hinge closes and opens; on the inner display (951×669 pt sideways, 669×951 upright) a
// `.division` region 40 pt wide down the middle of its longer side (the crease at 475.5, with 20 pt of
// margin each side), active exactly while the hinge is partly open (the book and laptop poses) and inactive
// open flat; on the cover (466×678, 678×466) none.

/// The posture as one screen sees it: the hinge, and the fold in that screen's own space.
public struct DuoPosture: Equatable, Sendable {
    /// The hinge as iOS 27.1 reports it (`DeviceHinge.Status`); `unknown` before iOS 27.1 and on a
    /// device without one.
    public enum Hinge: String, Equatable, Sendable {
        case unknown, closed, partiallyOpen, fullyOpen
    }

    /// The six poses; `unknown` when nothing is known.
    public enum Pose: Equatable, Sendable {
        case unknown, book, laptop, flatLandscape, flatPortrait, closedUpright, closedSide
    }

    public var hinge: Hinge
    /// The display's fold (its `.division` reserved region, margins included) in the screen's own
    /// space, in the way or not; nil on a display without one (the cover).
    public var fold: CGRect?

    public init(hinge: Hinge = .unknown, fold: CGRect? = nil) {
        self.hinge = hinge
        self.fold = fold
    }

    public static let unknown = DuoPosture()

    /// The band of a screen of `size` that nothing interactive sits on: the fold clipped to the screen, while
    /// the hinge is partly open (iOS reports the region active then and only then).
    public func band(in size: CGSize) -> CGRect? {
        guard hinge == .partiallyOpen, let fold else { return nil }
        let band = fold.intersection(CGRect(origin: .zero, size: size))
        return band.isEmpty ? nil : band
    }

    /// Which of the six poses a screen of `size` is in.
    public func pose(_ size: CGSize) -> Pose {
        let sideways = size.width > size.height
        switch hinge {
        case .unknown: return .unknown
        case .closed: return sideways ? .closedSide : .closedUpright
        case .partiallyOpen: return sideways ? .book : .laptop
        case .fullyOpen: return sideways ? .flatLandscape : .flatPortrait
        }
    }

    /// The hinge to go by: what `onHingeChange` reported, or, before its first call (a frame or two
    /// after launch on a device, longer in the simulator), what the display's fold says where it has
    /// one (only the inner display does): in the way, half-folded; not, open flat. Neither: unknown,
    /// as on every device without a hinge, where no display has a fold.
    public static func hinge(reported: Hinge, regionActive: Bool?) -> Hinge {
        guard reported == .unknown, let regionActive else { return reported }
        return regionActive ? .partiallyOpen : .fullyOpen
    }
}

// MARK: - The harness's stand-in (-DarkoLayout and -DarkoHinge)

extension DuoPosture {
    /// The named space a harness's fake display defines, in which its stand-in fold is given.
    public static let displaySpace = "darko.display"

    /// What a layout harness's launch arguments stand in for, since simctl has no hinge control and
    /// this is the only way to put a headless run in a pose (the app gates it behind `#if DEBUG`):
    ///
    /// * `-DarkoLayout WxH` — required; the fake screen's size in points. At the Duo's four sizes the
    ///   fake screen has that display's safe area (`insets`); every other size has none.
    /// * `-DarkoHinge closed|half|flat` (any case) — stands in for the Duo's hinge and its fold: `half`
    ///   the fold in the way, `flat` the same fold, open flat; `closed` none, as on the cover. Without
    ///   it the harness knows no hinge, on the Duo's simulator too.
    public struct HarnessStandIn: Sendable {
        /// The fake screen's size in points.
        public let size: CGSize
        /// The hinge stood in for, nil for none.
        public let hinge: Hinge?

        /// From the two arguments' values: nil unless `layout` is two positive numbers ("669x951",
        /// "951X669"). A hinge argument that is not `closed`, `half` or `flat` is no hinge.
        public init?(layout: String?, hinge: String?) {
            guard let parts = layout?.lowercased().split(separator: "x", omittingEmptySubsequences: false),
                  parts.count == 2,
                  let width = Double(parts[0]), let height = Double(parts[1]),
                  width > 0, height > 0, width.isFinite, height.isFinite else { return nil }
            size = CGSize(width: width, height: height)
            self.hinge = switch hinge?.lowercased() {
            case "closed": .closed
            case "half": .partiallyOpen
            case "flat": .fullyOpen
            default: nil
            }
        }

        /// This process's stand-in, if it was launched with one.
        public static var launched: HarnessStandIn? {
            HarnessStandIn(layout: UserDefaults.standard.string(forKey: "DarkoLayout"),
                           hinge: UserDefaults.standard.string(forKey: "DarkoHinge"))
        }

        /// The fold the stand-in reports, in the fake display's own space (`displaySpace`): the
        /// inner display's 40 pt band across the middle of its longer side, half-folded or open flat;
        /// none closed (the cover) or without a hinge.
        public var fold: CGRect? {
            guard let hinge, hinge != .closed else { return nil }
            return size.width > size.height ? CGRect(x: size.width / 2 - 20, y: 0, width: 40, height: size.height)
                                            : CGRect(x: 0, y: size.height / 2 - 20, width: size.width, height: 40)
        }

        /// The safe area each of the Duo's displays gives the app, measured on the iOS 27.1 simulator.
        /// The inner display's status bar (84 pt at the side sideways, 82 at the top upright) is hidden
        /// while the hinge is open; the cover keeps its camera's 84 pt strip. Nil at any other size.
        public var insets: (top: CGFloat, leading: CGFloat, bottom: CGFloat, trailing: CGFloat)? {
            let open = hinge == .partiallyOpen || hinge == .fullyOpen
            switch (size.width, size.height) {
            case (951, 669): return (0, 0, 34, open ? 0 : 84)
            case (669, 951): return (open ? 0 : 82, 0, 34, 0)
            case (466, 678): return (0, 0, 34, 84)
            case (678, 466): return (0, 84, 34, 0)
            default: return nil
            }
        }
    }
}
